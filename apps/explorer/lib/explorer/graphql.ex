# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.GraphQL do
  @moduledoc """
  The GraphQL context.
  """

  import Ecto.Query,
    only: [
      from: 2,
      limit: 2,
      offset: 2,
      order_by: 2,
      order_by: 3,
      union: 2,
      where: 3
    ]

  alias Explorer.{Chain, Helper, Repo}

  alias Explorer.Chain.{
    Hash,
    InternalTransaction,
    Log,
    PendingOperationsHelper,
    Token,
    TokenTransfer,
    Transaction
  }

  alias Explorer.Utility.{DeferredImportQueue, InternalTransactionsAddressPlaceholder}

  @api_true [api?: true]

  @doc """
  Returns a query to fetch a page of transactions with a matching `to_address_hash`,
  `from_address_hash`, or `created_contract_address_hash` field for a given address hash.
  Outgoing transactions of smart contracts are excluded.

  Orders transactions by `block_number` and `index` according to `order`.

  Each address field is searched separately, so that its index provides the order and
  at most `offset + limit` rows are read from it. Only the transactions of the requested
  page are then loaded in full.
  """
  @spec address_to_transactions_query(Hash.Address.t(), :desc | :asc, non_neg_integer(), non_neg_integer()) ::
          Ecto.Query.t()
  def address_to_transactions_query(address_hash, order, limit, offset) do
    direction = if Transaction.only_incoming_transactions?(address_hash), do: :to
    sorting = address_transactions_sorting(order)
    max_rows = offset + limit

    keys_query =
      from(transaction in Transaction,
        select: map(transaction, [:hash, :block_number, :index, :inserted_at]),
        order_by: ^sorting,
        limit: ^max_rows
      )

    # `union` removes transactions which match several address fields
    page_query =
      keys_query
      |> Transaction.matching_address_queries_list(direction, address_hash, sorting)
      |> Enum.map(&Chain.wrapped_union_subquery/1)
      |> Enum.reduce(fn query, acc -> union(acc, ^query) end)
      |> Chain.wrapped_union_subquery()
      |> order_by(^sorting)
      |> limit(^limit)
      |> offset(^offset)

    from(transaction in Transaction,
      join: page in subquery(page_query),
      on: page.hash == transaction.hash,
      order_by: ^sorting
    )
  end

  # Matches the columns of the address indexes. `inserted_at` and `hash` make the order
  # of pending transactions, which have no block number and index, stable between pages.
  defp address_transactions_sorting(:desc), do: [desc: :block_number, desc: :index, desc: :inserted_at, asc: :hash]
  defp address_transactions_sorting(:asc), do: [asc: :block_number, asc: :index, asc: :inserted_at, desc: :hash]

  @doc """
  Returns an internal transaction for a given transaction hash and index.
  """
  @spec get_internal_transaction(map()) :: {:ok, InternalTransaction.t()} | {:error, String.t()}
  def get_internal_transaction(%{transaction_hash: transaction_hash, index: index}) do
    InternalTransaction
    |> InternalTransaction.join_transaction_query()
    |> where([it], as(:transaction).hash == ^transaction_hash)
    |> where([it], it.index == ^index)
    |> InternalTransaction.where_nonpending_operation()
    |> Repo.replica().one()
    |> InternalTransaction.preload_transaction(Repo.replica())
    |> InternalTransaction.preload_addresses([], Repo.replica())
    |> case do
      nil -> {:error, "Internal transaction not found."}
      internal_transaction -> {:ok, internal_transaction}
    end
  end

  @doc """
  Returns a query to fetch internal transactions for a given transaction.

  Orders internal transactions by ascending index.
  """
  @spec transaction_to_internal_transactions_query(Transaction.t()) :: Ecto.Query.t()
  def transaction_to_internal_transactions_query(%Transaction{
        hash: %Hash{byte_count: unquote(Hash.Full.byte_count())} = hash
      }) do
    InternalTransaction
    |> InternalTransaction.join_transaction_query()
    |> where([it], as(:transaction).hash == ^hash)
    |> order_by([it], it.index)
    |> InternalTransaction.where_nonpending_operation()
    |> InternalTransaction.where_is_different_from_parent_transaction()
  end

  @doc """
  Fetches a page of internal transactions from or to the given address, the latest first.

  Only the database is read. Internal transactions which are not stored there (see
  `Explorer.Chain.InternalTransaction.present_in_db?/2`) are not fetched from the node:
  an error is returned if the page, or the rows skipped before it, lack any of them.

  Both address fields are searched separately, as in `address_to_transactions_query/4`.
  """
  @spec address_to_internal_transactions(Hash.Address.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, [InternalTransaction.t()]} | {:error, String.t()}
  def address_to_internal_transactions(address_hash, limit, offset) do
    internal_transactions =
      address_hash
      |> address_to_internal_transactions_query(limit, offset)
      |> Repo.replica().all()

    # A page which is not full reaches the oldest internal transaction of the address
    from_block = if length(internal_transactions) == limit, do: List.last(internal_transactions).block_number, else: 0

    if InternalTransactionsAddressPlaceholder.exists_for_address?(address_hash, from_block, @api_true) do
      {:error, "Some internal transactions of this address are not stored in the database. Use REST API instead."}
    else
      {:ok,
       internal_transactions
       |> InternalTransaction.preload_error(@api_true)
       |> InternalTransaction.preload_transaction(Repo.replica())
       |> InternalTransaction.preload_addresses(@api_true)}
    end
  end

  @doc """
  Returns a query to fetch a page of stored internal transactions from or to the given address.

  Orders internal transactions by descending block number, transaction index and index.
  """
  @spec address_to_internal_transactions_query(Hash.Address.t(), non_neg_integer(), non_neg_integer()) ::
          Ecto.Query.t()
  def address_to_internal_transactions_query(address_hash, limit, offset) do
    sorting = [desc: :block_number, desc: :transaction_index, desc: :index]
    max_rows = offset + limit

    # `union` removes internal transactions from the address to itself
    page_query =
      [:to, :from]
      |> Enum.map(fn direction ->
        from(internal_transaction in InternalTransaction,
          select: map(internal_transaction, [:block_number, :transaction_index, :index]),
          order_by: ^sorting,
          limit: ^max_rows
        )
        |> InternalTransaction.where_address_fields_match(address_hash, direction, @api_true)
        |> where_address_internal_transaction_not_in_delete_queue()
        |> where_address_internal_transaction_not_pending()
        # The same as `InternalTransaction.where_is_different_from_parent_transaction/1`, but without query parameters:
        # the address indexes are partial, and generic plans use them only if the condition is constant
        |> where([it], fragment("((? = 'call' AND ? > 0) OR ? != 'call')", it.type, it.index, it.type))
        |> Chain.wrapped_union_subquery()
      end)
      |> Enum.reduce(fn query, acc -> union(acc, ^query) end)
      |> Chain.wrapped_union_subquery()
      |> order_by(^sorting)
      |> limit(^limit)
      |> offset(^offset)

    from(internal_transaction in InternalTransaction,
      join: page in subquery(page_query),
      on:
        page.block_number == internal_transaction.block_number and
          page.transaction_index == internal_transaction.transaction_index and
          page.index == internal_transaction.index,
      order_by: ^sorting
    )
  end

  # After a reorg, internal transactions of the replaced block stay in the database until the queue is processed
  defp where_address_internal_transaction_not_in_delete_queue(query) do
    where(
      query,
      [it],
      fragment(
        "(SELECT 1 FROM internal_transactions_delete_queue WHERE block_number = ? LIMIT 1) IS NULL",
        it.block_number
      )
    )
  end

  # Does the same as `InternalTransaction.where_nonpending_operation/1`, but looks the transaction up for each row
  # instead of joining `transactions`: with the join, PostgreSQL may walk through the whole table in block order
  # instead of using the order of the address index.
  defp where_address_internal_transaction_not_pending(query) do
    case PendingOperationsHelper.pending_operations_type() do
      "blocks" ->
        InternalTransaction.where_nonpending_operation(query)

      "transactions" ->
        where(
          query,
          [it],
          fragment(
            """
            (SELECT 1 FROM pending_transaction_operations WHERE transaction_hash = (
              SELECT hash FROM transactions WHERE block_number = ? AND index = ? AND block_consensus = true LIMIT 1
            ) LIMIT 1) IS NULL
            """,
            it.block_number,
            it.transaction_index
          )
        )
    end
  end

  @doc """
  Fetches a page of logs emitted by the given address, the latest first.

  An error is returned while some logs are not processed yet (see `Explorer.Utility.DeferredImportQueue`)
  and may belong to the page or to the rows skipped before it.
  """
  @spec address_to_logs(Hash.Address.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, [Log.t()]} | {:error, String.t()}
  def address_to_logs(address_hash, limit, offset) do
    highest_pending_block_number = DeferredImportQueue.highest_block_number(:logs, nil, @api_true)

    logs =
      address_hash
      |> address_to_logs_query(limit, offset)
      |> Repo.replica().all()

    from_block = if length(logs) == limit, do: List.last(logs).block_number, else: 0

    if highest_pending_block_number && highest_pending_block_number >= from_block do
      {:error, DeferredImportQueue.pending_message(:logs)}
    else
      {:ok, prepare_logs(logs)}
    end
  end

  @doc """
  Returns an error if the logs of the given block are not processed yet, see `Explorer.Utility.DeferredImportQueue`.

  It has to be called before the logs are read: the logs processed in between are then reported as not processed,
  while the opposite order would miss them silently. A pending transaction has no block and no logs.
  """
  @spec check_logs_processed(integer() | nil) :: :ok | {:error, String.t()}
  def check_logs_processed(nil), do: :ok

  def check_logs_processed(block_number) do
    if DeferredImportQueue.block_numbers_pending?(:logs, [block_number], @api_true) do
      {:error, DeferredImportQueue.pending_message(:logs)}
    else
      :ok
    end
  end

  @doc """
  Returns a query to fetch a page of logs emitted by the given address.

  Orders logs by descending block number and index. The result has to be passed to `prepare_logs/1`.
  """
  @spec address_to_logs_query(Hash.Address.t(), non_neg_integer(), non_neg_integer()) :: Ecto.Query.t()
  def address_to_logs_query(address_hash, limit, offset) do
    Log
    |> Log.address_match_query(address_hash, @api_true)
    # The block is looked up for each log: with a join, PostgreSQL may walk through `blocks` from the latest one
    # down to the latest log of the address
    |> where(
      [log],
      fragment("(SELECT 1 FROM blocks WHERE number = ? AND consensus = true LIMIT 1) IS NOT NULL", log.block_number)
    )
    |> order_by([log], desc: log.block_number, desc: log.index)
    |> limit(^limit)
    |> offset(^offset)
  end

  @doc """
  Returns a query to fetch logs of the given transaction.

  Orders logs by ascending index. The result has to be passed to `prepare_logs/1`. The logs may be not processed yet,
  so `check_logs_processed/1` has to be called before the query is run.

  Logs are matched by the position of the consensus transaction (see `Explorer.Chain.Log.join_transaction_query/1`),
  so logs left from a block that lost consensus don't belong to the current inclusion of the transaction.
  """
  @spec transaction_to_logs_query(Transaction.t()) :: Ecto.Query.t()
  def transaction_to_logs_query(%Transaction{hash: hash}) do
    Log.join_transaction_query()
    |> where([transaction: transaction], transaction.hash == ^hash)
    |> order_by([log], asc: log.index)
  end

  @doc """
  Fills the fields of logs which are not stored in the optimized format: `data`, `first_topic`,
  `address_hash`, `block_hash` and `transaction_hash`.
  """
  @spec prepare_logs([Log.t()]) :: [Log.t()]
  def prepare_logs(logs) do
    logs
    |> Log.preload_block(Repo.replica())
    |> Log.preload_transaction([], Repo.replica())
    |> Log.prepare_optimized_fields(@api_true)
  end

  @doc """
  Returns a log for a given block number, index and transaction hash.

  Several logs of a block may share an index on some chains. On Celo, a log may have no transaction.
  An error is returned while the logs of the block are not processed yet, see `check_logs_processed/1`.
  """
  @spec get_log(%{block_number: integer(), index: integer(), transaction_hash: Hash.Full.t() | nil}) ::
          {:ok, Log.t()} | {:error, String.t()}
  def get_log(%{block_number: block_number, index: index, transaction_hash: transaction_hash}) do
    with :ok <- check_logs_processed(block_number) do
      Log
      |> where([log], log.block_number == ^block_number and log.index == ^index)
      |> Repo.replica().all()
      |> prepare_logs()
      |> Enum.find(&(&1.transaction_hash == transaction_hash))
      |> case do
        nil -> {:error, "Log not found."}
        log -> {:ok, log}
      end
    end
  end

  @doc """
  Returns a query to fetch token transfers of the given transaction.

  Orders token transfers by ascending log index.
  """
  @spec transaction_to_token_transfers_query(Transaction.t(), Keyword.t()) :: Ecto.Query.t()
  def transaction_to_token_transfers_query(transaction, options \\ [])

  def transaction_to_token_transfers_query(%Transaction{block_hash: nil}, _options),
    do: from(tt in TokenTransfer, where: false, order_by: [asc: tt.log_index])

  def transaction_to_token_transfers_query(
        %Transaction{hash: hash, block_hash: block_hash, block_number: block_number},
        options
      ) do
    from(
      tt in TokenTransfer,
      where: tt.transaction_hash == ^hash and tt.block_hash == ^block_hash and tt.block_number == ^block_number,
      order_by: [asc: tt.log_index]
    )
    |> Helper.maybe_hide_scam_addresses_for_token_transfers(options)
  end

  @doc """
  Returns a token transfer for a given transaction hash and log index.
  """
  @spec get_token_transfer(map()) :: {:ok, TokenTransfer.t()} | {:error, String.t()}
  def get_token_transfer(%{transaction_hash: _, log_index: _} = clauses) do
    if token_transfer = Repo.replica().get_by(TokenTransfer, clauses) do
      {:ok, token_transfer}
    else
      {:error, "Token transfer not found."}
    end
  end

  @doc """
  Returns a token for a given contract address hash.
  """
  @spec get_token(map()) :: {:ok, Token.t()} | {:error, String.t()}
  def get_token(%{contract_address_hash: _} = clauses) do
    if token = Repo.replica().get_by(Token, clauses) do
      {:ok, token}
    else
      {:error, "Token not found."}
    end
  end

  @doc """
  Returns a transaction for a given hash.
  """
  @spec get_transaction_by_hash(Hash.t()) :: {:ok, Transaction.t()} | {:error, String.t()}
  def get_transaction_by_hash(hash) do
    hash
    |> Chain.hash_to_transaction(@api_true)
    |> case do
      {:ok, _} = result -> result
      {:error, :not_found} -> {:error, "Transaction not found."}
    end
  end

  @doc """
  Returns a query to fetch token transfers for a token contract address hash.

  Orders token transfers by descending block number. Transfers without a transaction
  are excluded.
  """
  @spec list_token_transfers_query(Hash.t(), Keyword.t()) :: Ecto.Query.t()
  def list_token_transfers_query(
        %Hash{byte_count: unquote(Hash.Address.byte_count())} = token_contract_address_hash,
        options \\ []
      ) do
    from(
      tt in TokenTransfer,
      where: tt.token_contract_address_hash == ^token_contract_address_hash,
      where: not is_nil(tt.transaction_hash),
      order_by: [desc: tt.block_number, desc: tt.log_index]
    )
    |> Helper.maybe_hide_scam_addresses_for_token_transfers(options)
  end
end
