# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.Activity do
  @moduledoc """
  Builds the activity feed of an address, newest first. The feed consists of:

    * transactions sent by the address (`:transaction`);
    * user operations (ERC-4337) sent by the address (`:user_operation`);
    * successful calls of `execTransaction` to the address, if it is a Safe
      account (`:safe_transaction`);
    * successful transactions with a positive native coin value received by the
      address (`:coin_transfer`);
    * token transfers from or to the address (`:token_transfer`);
    * successful internal transactions of successful transactions with a
      positive native coin value from or to the address (`:internal_transaction`),
      except delegate calls and call codes: they move no coins, the tracers only
      copy the value of the parent call into them.

  Failed sent transactions and user operations are returned, as the address has
  signed them, and they cost a fee. Failed calls of `execTransaction` are not:
  anyone can send them, and nothing proves that the owners of the Safe account
  signed them.

  Token transfers of a transaction sent by the address and of a Safe transaction
  are not returned separately: `nested_token_transfers/3` returns them to be shown
  inside the transaction. Internal transactions of a sent transaction are not
  returned either, while the ones of a Safe transaction are: nothing else tells
  how much native coin the Safe account has sent. A Safe transaction executed not
  by a direct call to the Safe account, but via a module, a relay contract or
  another Safe account, is not recognized: only its transfers are returned.

  The same goes for the token transfers of a user operation, which are the ones
  of the address with a log index within the logs of the user operation. The
  other token transfers of the address in the bundle and all its internal
  transactions there are returned separately: a bundle has user operations of
  other accounts too. A user operation in a bundle sent by the address itself is
  not returned, as the transaction covers it. The user operations are read before
  the other items with a timeout of their own: if it is hit, the feed is not
  returned, as a feed without some user operations would show their token
  transfers outside of them.

  Items are ordered by `(block_number, transaction_index)` descending. Within one
  transaction, the transaction itself goes first, then its user operations by
  `(bundle_index, index)` descending, then its token transfers by `log_index`
  descending, then its internal transactions by `index` descending.
  An ERC-1155 batch transfer is returned as one item per token, in the batch
  order.

  Some queries drop most of the rows they scan: received coin transfers and
  internal transactions filter by a positive value, and a Safe account gets many
  internal transactions without one; token transfers drop the ones of the
  address's own and Safe transactions and, when they are hidden, of scam tokens,
  which an address can get by tens of thousands. Such a query scans at most
  `@default_scan_limit` newest rows of the address after the paging key,
  `@default_token_transfers_scan_limit` for the cheaper token transfer rows, and
  when they don't fill the page, the page is cut at the oldest row it scanned:
  the query knows nothing about the rows past it. The next round continues from
  there, and when `@scan_rounds` rounds run out before the page is full, the
  feed returns the paging params to continue from.

  The token transfer queries scan whole blocks, even past the scan limit, and
  order the rows by the transaction index before the log index. The log index
  alone doesn't tell the order of the transactions on every chain: it may restart
  in each transaction, and on Celo the token transfers made of native coin
  transfers have negative log indexes, which decrease from one transaction to
  the next.
  """

  import Ecto.Query

  alias Explorer.{Chain, PagingOptions}
  alias Explorer.Chain.{Address, Data, Hash, InternalTransaction, TokenTransfer, Transaction, UserOperation}
  alias Explorer.Chain.SmartContract.Proxy.MasterCopy
  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.Repo.StatementTimeout

  @default_statement_timeout :timer.seconds(5)
  @default_scan_limit 1000
  @default_token_transfers_scan_limit 5000
  @scan_rounds 3

  # the selector of `execTransaction`, the same in all the supported versions of Safe
  @safe_exec_transaction_method_id <<0x6A761202::32>>

  # the calls that execute the code of the callee in the context of the caller: they move no coins
  @no_transfer_call_types [:delegatecall, :callcode]

  @type item_type ::
          :transaction | :user_operation | :safe_transaction | :coin_transfer | :token_transfer | :internal_transaction

  @type item ::
          {:transaction | :safe_transaction | :coin_transfer, Transaction.t()}
          | {:user_operation, UserOperation.t()}
          | {:token_transfer, TokenTransfer.t()}
          | {:internal_transaction, InternalTransaction.t()}

  @type paging_params :: %{
          required(:block_number) => non_neg_integer(),
          required(:transaction_index) => non_neg_integer(),
          optional(:bundle_index) => non_neg_integer(),
          optional(:user_operation_index) => non_neg_integer(),
          # negative for the native coin transfers of Celo
          optional(:log_index) => integer(),
          optional(:index_in_batch) => non_neg_integer(),
          optional(:index) => non_neg_integer()
        }

  @doc """
  Checks whether the activity feed is available for the address: it is built
  only for EOAs, including the ones with an EIP-7702 delegation, Safe accounts and
  the smart contracts that have sent user operations (ERC-4337). Popular smart
  contracts get a lot of transactions and internal transactions without a native
  coin value, and the feed queries would scan all of them.

  Returns `{:error, :statement_timeout}` when the check of the user operations
  sender hits the timeout.
  """
  @spec available?(Address.t(), [Chain.api?()]) :: {:ok, boolean()} | {:error, :statement_timeout}
  def available?(address, options \\ []) do
    if not Address.smart_contract?(address) or Address.eoa_with_code?(address) or MasterCopy.safe_proxy?(address),
      do: {:ok, true},
      else: UserOperation.sender?(address.hash, options)
  end

  @doc """
  Reads the user operations `address_to_activity/2` needs for the page, with the
  same `options`: the newest ones, or, with a paging key, all of its block and
  `page_size` of the older blocks. The user operations of the paging key's block
  are read whole, as the previous page may have shown some of them with their
  token transfers, and this page would return the rest of their token transfers
  again.

  Returns `{:error, :statement_timeout}` when the query hits its timeout, which
  happens for the senders with tens of thousands of user operations: a feed
  without some of them would show their token transfers outside of them.

  Returns no user operations when the microservice is disabled.
  """
  @spec user_operations(Hash.Address.t(), [Chain.paging_options() | Chain.api?()]) ::
          {:ok, [UserOperation.t()]} | {:error, :statement_timeout}
  def user_operations(address_hash, options) do
    if UserOperation.enabled?(),
      do: read_user_operations(address_hash, paging_options(options), Keyword.take(options, [:api?])),
      else: {:ok, []}
  end

  # One read is enough for all the rounds: a round needs no more items than the
  # user operations left.
  defp read_user_operations(address_hash, %PagingOptions{key: nil, page_size: page_size}, options),
    do: UserOperation.sender_to_user_operations(address_hash, [limit: page_size] ++ options)

  # All the user operations of the paging key's block are read, as the previous page
  # may have ended on one of them, and its token transfers are still to be dropped.
  defp read_user_operations(
         address_hash,
         %PagingOptions{key: %{block_number: block_number}, page_size: page_size},
         options
       ) do
    with {:ok, user_operations} <-
           UserOperation.sender_to_user_operations(address_hash, [block_number: block_number] ++ options),
         {:ok, older_user_operations} <-
           UserOperation.sender_to_user_operations(
             address_hash,
             [before_block_number: block_number, limit: page_size] ++ options
           ) do
      {:ok, user_operations ++ older_user_operations}
    end
  end

  @doc """
  Returns up to `paging_options.page_size` activity items of the address and
  the paging params to continue from when the scan limit (see the module doc)
  left the page short, `nil` otherwise. A short page, even an empty one, with
  `nil` is the end of the feed.

  The paging key is a map with `:block_number`, `:transaction_index`,
  `:bundle_index`, `:user_operation_index`, `:log_index`, `:index_in_batch` and
  `:index` keys built from `paging_params/1` of the last item of the previous page
  or from the returned paging params; the keys absent there are `nil`.

  Safe transactions are returned only with the `:safe_account?` option, which
  tells that the address is a Safe account. The `:user_operations` option is the
  user operations returned by `user_operations/2`, which is called when the
  option is absent, and its error is returned then.

  Token transfers come with `:transaction` preloaded. Internal transactions
  come with `:transaction_hash`, `:block` and address hashes resolved, but
  without `:transaction`.

  The queries run in one transaction with the PostgreSQL `statement_timeout`
  set for it (the `:statement_timeout` option in milliseconds, 5 seconds by
  default), so the database aborts a query that scans too many rows instead of
  running it until the client timeout. Returns `{:error, :statement_timeout}`
  then.
  """
  @spec address_to_activity(Hash.Address.t(), [
          Chain.paging_options()
          | Chain.api?()
          | {:show_scam_tokens?, boolean() | nil}
          | {:safe_account?, boolean()}
          | {:user_operations, [UserOperation.t()]}
          | {:statement_timeout, pos_integer()}
        ]) :: {:ok, [item()], paging_params() | nil} | {:error, :statement_timeout}
  def address_to_activity(address_hash, options \\ []) do
    repo = Chain.select_repo(options)
    statement_timeout = Keyword.get(options, :statement_timeout, @default_statement_timeout)

    with {:ok, user_operations} <- user_operations_option(address_hash, options) do
      options = Keyword.put(options, :user_operations, user_operations)

      case StatementTimeout.run(repo, statement_timeout, &fetch_activity(address_hash, options, &1)) do
        {:ok, {items, continuation}} -> {:ok, items, continuation}
        {:error, :statement_timeout} = error -> error
      end
    end
  end

  defp user_operations_option(address_hash, options) do
    case Keyword.fetch(options, :user_operations) do
      {:ok, user_operations} ->
        {:ok, user_operations}

      :error ->
        user_operations(address_hash, options)
    end
  end

  defp paging_options(options), do: Keyword.get(options, :paging_options, PagingOptions.default_paging_options())

  defp fetch_activity(address_hash, options, repo) do
    paging_options = paging_options(options)
    # the tests lower them through the application environment
    config = Application.get_env(:explorer, __MODULE__, [])

    scan_limits = %{
      default: Keyword.get(config, :scan_limit, @default_scan_limit),
      token_transfers: Keyword.get(config, :token_transfers_scan_limit, @default_token_transfers_scan_limit)
    }

    {items, continuation} = fetch_rounds(address_hash, paging_options, @scan_rounds, scan_limits, options, repo)

    {batch_map(items, [:internal_transaction], &resolve_internal_transactions(&1, options, repo)), continuation}
  end

  defp fetch_rounds(address_hash, %PagingOptions{} = paging_options, rounds_left, scan_limits, options, repo) do
    {items, boundary} = fetch_round(address_hash, paging_options, scan_limits, options, repo)
    missing_count = paging_options.page_size - Enum.count(items)

    cond do
      is_nil(boundary) or missing_count == 0 ->
        {items, nil}

      rounds_left == 1 ->
        {items, paging_params(boundary)}

      true ->
        next_paging_options = %PagingOptions{paging_options | page_size: missing_count, key: paging_key(boundary)}

        {next_items, continuation} =
          fetch_rounds(address_hash, next_paging_options, rounds_left - 1, scan_limits, options, repo)

        {items ++ next_items, continuation}
    end
  end

  # Returns the page items not older than the boundary, which is the newest of
  # the oldest scanned rows of the queries that hit the scan limit without
  # filling the page.
  #
  # Each query is bounded by the block of the `page_size`-th item found so far
  # or of the boundary so far, whichever is newer: the older items don't get on
  # the page. The received transactions query reads the most expensive rows, so
  # it goes last and gets the narrowest bound. The bound by the sent transactions
  # also keeps the transfer queries from scanning the transfers of the address's
  # own transactions, which they filter out.
  #
  # For a Safe account this query goes first: most of the received transactions
  # are Safe ones, which fill the page soon and bound the other queries.
  defp fetch_round(address_hash, paging_options, scan_limits, options, repo) do
    page_size = paging_options.page_size
    safe_account? = safe_account?(options)
    sent_transactions = sent_transactions(address_hash, paging_options, repo)

    {safe_account_transactions, boundary} =
      if safe_account?,
        do: received_transactions(address_hash, nil, paging_options, scan_limits.default, options, repo),
        else: {[], nil}

    safe_transaction_hashes = for {:safe_transaction, transaction} <- safe_account_transactions, do: transaction.hash
    options = Keyword.put(options, :safe_transaction_hashes, safe_transaction_hashes)

    found = sent_transactions ++ safe_account_transactions ++ user_operations_after_paging_key(paging_options, options)
    min_block_number = min_block_number(found, boundary, page_size)

    {internal_transactions_from, internal_transactions_from_boundary} =
      internal_transactions(address_hash, :from, min_block_number, paging_options, scan_limits.default, options, repo)

    found = found ++ internal_transactions_from
    boundary = newest_boundary([boundary, internal_transactions_from_boundary])
    min_block_number = min_block_number(found, boundary, page_size)

    {internal_transactions_to, internal_transactions_to_boundary} =
      internal_transactions(address_hash, :to, min_block_number, paging_options, scan_limits.default, options, repo)

    found = found ++ internal_transactions_to
    boundary = newest_boundary([boundary, internal_transactions_to_boundary])
    min_block_number = min_block_number(found, boundary, page_size)

    {token_transfers_from, token_transfers_from_boundary} =
      token_transfers(address_hash, :from, min_block_number, paging_options, scan_limits.token_transfers, options, repo)

    found = found ++ token_transfers_from
    boundary = newest_boundary([boundary, token_transfers_from_boundary])
    min_block_number = min_block_number(found, boundary, page_size)

    {token_transfers_to, token_transfers_to_boundary} =
      token_transfers(address_hash, :to, min_block_number, paging_options, scan_limits.token_transfers, options, repo)

    found = found ++ token_transfers_to
    boundary = newest_boundary([boundary, token_transfers_to_boundary])
    min_block_number = min_block_number(found, boundary, page_size)

    {coin_transfers, coin_transfers_boundary} =
      if safe_account?,
        do: {[], nil},
        else: received_transactions(address_hash, min_block_number, paging_options, scan_limits.default, options, repo)

    boundary = newest_boundary([boundary, coin_transfers_boundary])

    items =
      (found ++ coin_transfers)
      # a transfer to self is returned by both the `from` and the `to` query
      |> Enum.uniq_by(&sort_key/1)
      |> Enum.sort_by(&sort_key/1, :desc)
      |> take_not_older_than(boundary)
      |> Enum.take(page_size)

    {items, boundary}
  end

  defp user_operations_after_paging_key(%PagingOptions{key: key}, options) do
    user_operations =
      for user_operation <- Keyword.fetch!(options, :user_operations), do: {:user_operation, user_operation}

    case key do
      nil -> user_operations
      _ -> Enum.filter(user_operations, &(sort_key(&1) < paging_key_sort_key(key)))
    end
  end

  defp min_block_number(found_items, boundary, page_size) do
    page_size_th_item =
      found_items
      |> Enum.uniq_by(&sort_key/1)
      |> Enum.sort_by(&sort_key/1, :desc)
      |> Enum.at(page_size - 1)

    [page_size_th_item, boundary]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn {_type, entity} -> entity.block_number end)
    |> Enum.max(fn -> nil end)
  end

  defp newest_boundary(boundaries) do
    boundaries
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&sort_key/1, fn -> nil end)
  end

  defp take_not_older_than(sorted_items, nil), do: sorted_items

  defp take_not_older_than(sorted_items, boundary) do
    boundary_sort_key = sort_key(boundary)
    Enum.take_while(sorted_items, &(sort_key(&1) >= boundary_sort_key))
  end

  defp paging_key(item) do
    Map.merge(
      %{bundle_index: nil, user_operation_index: nil, log_index: nil, index_in_batch: nil, index: nil},
      paging_params(item)
    )
  end

  @doc """
  Returns the paging params pointing right after the given activity item.
  """
  @spec paging_params(item()) :: paging_params()
  def paging_params({type, %Transaction{} = transaction})
      when type in [:transaction, :safe_transaction, :coin_transfer] do
    %{block_number: transaction.block_number, transaction_index: transaction.index}
  end

  def paging_params({:user_operation, user_operation}) do
    %{
      block_number: user_operation.block_number,
      transaction_index: user_operation.transaction_index,
      bundle_index: user_operation.bundle_index,
      user_operation_index: user_operation.index
    }
  end

  def paging_params({:token_transfer, token_transfer}) do
    params = %{
      block_number: token_transfer.block_number,
      transaction_index: token_transfer.transaction.index,
      log_index: token_transfer.log_index
    }

    case token_transfer.index_in_batch do
      nil -> params
      index_in_batch -> Map.put(params, :index_in_batch, index_in_batch)
    end
  end

  def paging_params({:internal_transaction, internal_transaction}) do
    %{
      block_number: internal_transaction.block_number,
      transaction_index: internal_transaction.transaction_index,
      index: internal_transaction.index
    }
  end

  @doc """
  Returns the token transfers from or to the address in its sent and Safe
  transactions and user operations among the given items, which the feed doesn't
  return separately.

  They go in the order of the items, the ones of an item by `log_index`
  ascending, with `:transaction` set. An ERC-1155 batch transfer is returned as
  one item per token, in the batch order. At most one token transfer more than
  `Chain.get_token_transfers_per_transaction_preview_count/0` is returned per
  item, so that the caller can tell whether there are more of them than it
  shows. The options are the ones of `address_to_activity/2`.
  """
  @spec nested_token_transfers(Hash.Address.t(), [item()], [Chain.api?() | {:show_scam_tokens?, boolean() | nil}]) ::
          [{:token_transfer, TokenTransfer.t()}]
  def nested_token_transfers(address_hash, items, options) do
    limit = Chain.get_token_transfers_per_transaction_preview_count() + 1
    options = [address_hash: address_hash, limit: limit] ++ options

    transaction_hashes =
      for {type, transaction} <- items, type in [:transaction, :safe_transaction], do: transaction.hash

    user_operations = for {:user_operation, user_operation} <- items, do: user_operation

    # a bundle has user operations of other accounts: only the logs of the user operation are its own
    bundle_token_transfers =
      Chain.transactions_to_token_transfers(
        Enum.map(user_operations, & &1.transaction_hash),
        [log_index_ranges: Enum.map(user_operations, &UserOperation.log_indexes/1)] ++ options
      )

    transaction_token_transfers = Chain.transactions_to_token_transfers(transaction_hashes, options)

    items
    |> Enum.flat_map(&item_token_transfers(&1, transaction_token_transfers, bundle_token_transfers, limit))
    # a token transfer inside several items, e.g. a Safe transaction and its user
    # operation, is returned once: the view finds the ones of an item by the hash
    # and the log index
    |> Enum.uniq_by(&{&1.transaction_hash, &1.log_index, &1.index_in_batch})
    |> put_transactions(items)
    # the bundle transactions of the user operations are not among the items
    |> Chain.select_repo(options).preload(:transaction)
    |> Enum.map(&{:token_transfer, &1})
  end

  defp item_token_transfers({type, transaction}, transaction_token_transfers, _bundle_token_transfers, limit)
       when type in [:transaction, :safe_transaction] do
    transaction_token_transfers |> Map.get(transaction.hash, []) |> flat_batches(limit)
  end

  defp item_token_transfers(
         {:user_operation, user_operation},
         _transaction_token_transfers,
         bundle_token_transfers,
         limit
       ) do
    log_indexes = UserOperation.log_indexes(user_operation)

    bundle_token_transfers
    |> Map.get(user_operation.transaction_hash, [])
    |> Enum.filter(&(&1.log_index in log_indexes))
    |> flat_batches(limit)
  end

  defp item_token_transfers(_item, _transaction_token_transfers, _bundle_token_transfers, _limit), do: []

  defp flat_batches(token_transfers, limit) do
    token_transfers
    |> Chain.flat_1155_batch_token_transfers()
    # the flattening reverses the items of a batch
    |> Enum.sort_by(&{&1.log_index, &1.index_in_batch})
    |> Enum.take(limit)
  end

  defp put_transactions(token_transfers, items) do
    transactions = for {_type, %Transaction{} = transaction} <- items, into: %{}, do: {transaction.hash, transaction}

    Enum.map(token_transfers, fn %TokenTransfer{} = token_transfer ->
      case Map.fetch(transactions, token_transfer.transaction_hash) do
        {:ok, transaction} -> %TokenTransfer{token_transfer | transaction: transaction}
        :error -> token_transfer
      end
    end)
  end

  @doc """
  Replaces the entities of the items of the given types with the result of a
  single `fun` call on all of them, keeping the order of the items.

  `fun` receives the entities in the items order and must return a list of the
  same length and order. It is not called when there are no such items.
  """
  @spec batch_map([{item_type(), any()}], [item_type()], ([any()] -> [any()])) :: [{item_type(), any()}]
  def batch_map(items, types, fun) do
    entities = for {type, entity} <- items, type in types, do: entity

    case entities do
      [] ->
        items

      _ ->
        {mapped_items, []} = Enum.map_reduce(items, fun.(entities), &replace_entity(&1, &2, types))
        mapped_items
    end
  end

  defp replace_entity({type, entity}, mapped_entities, types) do
    if type in types do
      [mapped_entity | rest] = mapped_entities
      {{type, mapped_entity}, rest}
    else
      {{type, entity}, mapped_entities}
    end
  end

  defp sent_transactions(address_hash, paging_options, repo) do
    Transaction
    |> where([transaction], transaction.from_address_hash == ^address_hash and transaction.block_consensus == true)
    |> transactions_query(paging_options)
    |> limit(^paging_options.page_size)
    |> repo.all()
    |> Enum.map(&{:transaction, &1})
  end

  # Returns the received coin transfers and, for a Safe account, the Safe transactions.
  defp received_transactions(address_hash, min_block_number, paging_options, scan_limit, options, repo) do
    safe_account? = safe_account?(options)

    query =
      Transaction
      |> where([transaction], transaction.to_address_hash == ^address_hash)
      |> where_min_block_number(min_block_number)
      |> transactions_query(paging_options)

    received_transactions =
      query
      |> limit(^scan_limit)
      |> subquery()
      |> from(as: :transaction)
      |> where(
        [transaction],
        transaction.block_consensus == true and transaction.from_address_hash != ^address_hash and
          transaction.status == :ok
      )
      |> where(^received_transaction_condition(address_hash, safe_account?))
      |> order_by([transaction], desc: transaction.block_number, desc: transaction.index)
      |> limit(^paging_options.page_size)
      |> repo.all()
      |> Enum.map(&{received_transaction_type(&1, safe_account?), &1})

    boundary =
      if Enum.count(received_transactions) < paging_options.page_size,
        do: scan_boundary(query, :coin_transfer, [:block_number, :index], scan_limit, repo)

    {received_transactions, boundary}
  end

  defp received_transaction_condition(address_hash, true),
    do: dynamic([transaction], transaction.value > ^0 or ^safe_transaction_condition(address_hash))

  defp received_transaction_condition(_address_hash, false), do: dynamic([transaction], transaction.value > ^0)

  defp received_transaction_type(%Transaction{input: %Data{bytes: @safe_exec_transaction_method_id <> _}}, true),
    do: :safe_transaction

  defp received_transaction_type(_transaction, _safe_account?), do: :coin_transfer

  defp safe_account?(options), do: Keyword.get(options, :safe_account?, false)

  # The same condition selects the Safe transactions and drops their token
  # transfers, so a token transfer is never dropped without its transaction.
  defp safe_transaction_condition(address_hash) do
    dynamic(
      [transaction: transaction],
      transaction.to_address_hash == ^address_hash and
        fragment("SUBSTRING(? FOR 4)", transaction.input) == ^@safe_exec_transaction_method_id and
        transaction.status == :ok
    )
  end

  # The condition is `NULL` for a transaction without a status or a recipient,
  # and `NOT` would keep it `NULL` and drop the token transfers of the transaction.
  defp reject_safe_transactions(query, address_hash, options) do
    if safe_account?(options),
      do: where(query, ^dynamic(not coalesce(^safe_transaction_condition(address_hash), false))),
      else: query
  end

  # The token transfers of the Safe transactions found in this round are dropped
  # before the join with the transactions: a Safe account paying out to many
  # recipients has thousands of them on a page, and each join costs a lookup.
  # `reject_safe_transactions/3` drops the ones of the other Safe transactions.
  defp reject_found_safe_transactions(query, options) do
    case Keyword.get(options, :safe_transaction_hashes, []) do
      [] -> query
      hashes -> where(query, [token_transfer], token_transfer.transaction_hash not in ^hashes)
    end
  end

  defp reject_user_operations_token_transfers(query, options) do
    case Keyword.fetch!(options, :user_operations) do
      [] ->
        query

      user_operations ->
        log_indexes = Enum.map(user_operations, &UserOperation.log_indexes/1)

        where(
          query,
          [token_transfer],
          not fragment(
            "EXISTS (SELECT 1 FROM unnest(?, ?, ?) AS logs(transaction_hash, first_index, last_index) WHERE logs.transaction_hash = ? AND ? BETWEEN logs.first_index AND logs.last_index)",
            type(^Enum.map(user_operations, & &1.transaction_hash), {:array, Hash.Full}),
            type(^Enum.map(log_indexes, & &1.first), {:array, :integer}),
            type(^Enum.map(log_indexes, & &1.last), {:array, :integer}),
            token_transfer.transaction_hash,
            token_transfer.log_index
          )
        )
    end
  end

  defp transactions_query(query, paging_options) do
    query
    |> where([transaction], not is_nil(transaction.block_number))
    |> page_transactions(paging_options)
    |> order_by([transaction], desc: transaction.block_number, desc: transaction.index)
  end

  # Returns the `scan_limit`-th row of the ordered query as an item of the given
  # type, with only the given fields loaded, or `nil` if the query has fewer
  # rows. The fields are the columns of the index the query scans, so the
  # database can skip the table rows on the pages the visibility map marks as
  # all-visible. The pages of the newest `transactions` rows mostly aren't, as
  # the rows are updated after the import, so for them it still visits the table.
  #
  # The callers skip it when the scanned rows filled the page: the page doesn't
  # get past the oldest of them then.
  defp scan_boundary(query, type, fields, scan_limit, repo) do
    boundary =
      query
      |> select([entity], struct(entity, ^fields))
      |> offset(^(scan_limit - 1))
      |> limit(1)
      |> repo.one()

    case boundary do
      nil -> nil
      entity -> {type, entity}
    end
  end

  # The transfers of the paging key's block are read by a query of their own:
  # the paging key orders them by their transactions, and the transaction index
  # is in the transactions table only. Reading them by an index scan within one
  # block needs no scan limit. The transfers of the older blocks are read like
  # the received transactions.
  #
  # The scan boundary query reads the scanned rows again. A CTE shared by both
  # queries would read them once, but PostgreSQL before 17 doesn't know the
  # order of the CTE rows: it would read and sort all of them, joined with the
  # transactions, even when the first rows fill the page.
  #
  # The epoch transfers of Celo have no transaction, so they are not on the feed.
  # They are skipped by the query itself, so that the boundary doesn't fall on one.
  defp token_transfers(address_hash, direction, min_block_number, paging_options, scan_limit, options, repo) do
    query =
      TokenTransfer.only_consensus_transfers_query()
      |> TokenTransfer.filter_by_direction(direction, address_hash)
      |> where([token_transfer], not is_nil(token_transfer.transaction_hash))
      |> where_min_block_number(min_block_number)

    older_blocks_query = where_older_than_paging_key_block(query, paging_options)

    # one log more than the page size: the log of the batch the previous page
    # ended in is fetched again, and it may have no batch items left
    rows_limit = paging_options.page_size + 1

    older_blocks_token_transfers =
      older_blocks_query
      |> limit_scanned_token_transfers(scan_limit)
      |> subquery()
      |> filter_token_transfers(address_hash, options)
      |> order_token_transfers()
      |> limit(^rows_limit)
      |> repo.all()

    token_transfers =
      paging_key_block_token_transfers(query, address_hash, paging_options, rows_limit, options, repo) ++
        older_blocks_token_transfers

    boundary =
      if Enum.count(token_transfers) < rows_limit,
        do: token_transfers_scan_boundary(older_blocks_query, scan_limit, repo)

    items =
      token_transfers
      |> Chain.flat_1155_batch_token_transfers()
      |> Enum.map(&{:token_transfer, &1})
      |> drop_returned_batch_items(paging_options)

    {items, boundary}
  end

  defp paging_key_block_token_transfers(
         query,
         address_hash,
         %PagingOptions{key: %{block_number: block_number}} = paging_options,
         rows_limit,
         options,
         repo
       ) do
    query
    |> where([token_transfer], token_transfer.block_number == ^block_number)
    |> filter_token_transfers(address_hash, options)
    |> page_token_transfers(paging_options)
    |> order_token_transfers()
    |> limit(^rows_limit)
    |> repo.all()
  end

  defp paging_key_block_token_transfers(_query, _address_hash, _paging_options, _rows_limit, _options, _repo), do: []

  defp where_older_than_paging_key_block(query, %PagingOptions{key: %{block_number: block_number}}),
    do: where(query, [token_transfer], token_transfer.block_number < ^block_number)

  defp where_older_than_paging_key_block(query, _paging_options), do: query

  # The token transfers of the last scanned block are scanned to the end: which of
  # them are the newest is known only after the join with the transactions.
  defp limit_scanned_token_transfers(query, scan_limit) do
    query
    |> order_by([token_transfer], desc: token_transfer.block_number)
    |> limit(^scan_limit)
    |> with_ties(true)
  end

  defp order_token_transfers(query) do
    order_by(query, [token_transfer, transaction: transaction],
      desc: token_transfer.block_number,
      desc: transaction.index,
      desc: token_transfer.log_index
    )
  end

  # The first binding is the token transfer, of the table or of a subquery.
  defp filter_token_transfers(query, address_hash, options) do
    query
    |> reject_found_safe_transactions(options)
    |> reject_user_operations_token_transfers(options)
    |> join(:inner, [token_transfer], transaction in Transaction,
      on: transaction.hash == token_transfer.transaction_hash,
      as: :transaction
    )
    |> where([transaction: transaction], transaction.from_address_hash != ^address_hash)
    |> reject_safe_transactions(address_hash, options)
    |> ExplorerHelper.maybe_hide_scam_addresses_for_token_transfers_without_token_join(options)
    |> preload([transaction: transaction], transaction: transaction)
  end

  # Returns the oldest item of the `scan_limit`-th token transfer of the query, or
  # `nil` if the query has fewer rows. An ERC-1155 batch is scanned whole, so the
  # boundary is its last item. Any token transfer of the last scanned block will do,
  # as the block is scanned whole.
  defp token_transfers_scan_boundary(query, scan_limit, repo) do
    boundary =
      query
      |> order_by([token_transfer], desc: token_transfer.block_number, desc: token_transfer.log_index)
      |> offset(^(scan_limit - 1))
      |> limit(1)
      |> repo.one()

    case boundary do
      nil ->
        nil

      token_transfer ->
        [repo.preload(token_transfer, :transaction)]
        |> Chain.flat_1155_batch_token_transfers()
        |> Enum.map(&{:token_transfer, &1})
        |> Enum.min_by(&sort_key/1)
    end
  end

  defp drop_returned_batch_items(
         token_transfer_items,
         %PagingOptions{
           key: %{
             block_number: block_number,
             transaction_index: transaction_index,
             log_index: log_index,
             index_in_batch: index_in_batch
           }
         }
       )
       when not is_nil(log_index) and not is_nil(index_in_batch) do
    Enum.reject(token_transfer_items, fn {:token_transfer, token_transfer} ->
      token_transfer.block_number == block_number and token_transfer.transaction.index == transaction_index and
        token_transfer.log_index == log_index and token_transfer.index_in_batch <= index_in_batch
    end)
  end

  defp drop_returned_batch_items(token_transfer_items, _paging_options), do: token_transfer_items

  defp internal_transactions(address_hash, direction, min_block_number, paging_options, scan_limit, options, repo) do
    # `where_is_different_from_parent_transaction/1` is the condition of the
    # partial indexes on the address fields
    query =
      InternalTransaction
      |> InternalTransaction.where_address_fields_match(address_hash, direction, Keyword.take(options, [:api?]))
      |> InternalTransaction.where_is_different_from_parent_transaction()
      |> where_min_block_number(min_block_number)
      |> page_internal_transactions(paging_options)
      |> order_by([internal_transaction],
        desc: internal_transaction.block_number,
        desc: internal_transaction.transaction_index,
        desc: internal_transaction.index
      )

    internal_transactions =
      query
      |> limit(^scan_limit)
      |> subquery()
      |> InternalTransaction.where_nonpending_operation()
      |> where([internal_transaction], internal_transaction.value > ^0 and is_nil(internal_transaction.error_id))
      # the call types are `NULL` for the creations, and `NOT` would keep the condition `NULL`
      |> where(
        [internal_transaction],
        not coalesce(
          internal_transaction.call_type in ^@no_transfer_call_types or
            internal_transaction.call_type_enum in ^@no_transfer_call_types,
          false
        )
      )
      |> InternalTransaction.join_transaction_query()
      # a failed transaction reverts its internal transactions, even the ones without an error
      |> where(
        [transaction: transaction],
        transaction.from_address_hash != ^address_hash and transaction.status == :ok
      )
      |> select_merge([transaction: transaction], %{transaction_hash: transaction.hash})
      |> order_by([internal_transaction],
        desc: internal_transaction.block_number,
        desc: internal_transaction.transaction_index,
        desc: internal_transaction.index
      )
      |> limit(^paging_options.page_size)
      |> repo.all()
      |> Enum.map(&{:internal_transaction, &1})

    boundary =
      if Enum.count(internal_transactions) < paging_options.page_size,
        do: scan_boundary(query, :internal_transaction, [:block_number, :transaction_index, :index], scan_limit, repo)

    {internal_transactions, boundary}
  end

  defp where_min_block_number(query, nil), do: query

  defp where_min_block_number(query, min_block_number) do
    where(query, [entity], entity.block_number >= ^min_block_number)
  end

  defp resolve_internal_transactions(internal_transactions, options, repo) do
    internal_transactions
    |> InternalTransaction.preload_addresses(options, repo)
    |> repo.preload(:block)
  end

  # In the paging conditions below, the explicit `block_number` bound limits the
  # index range the query scans: the database can't do it with the condition on
  # the whole key, and would scan all the rows newer than the paging key.
  defp page_transactions(query, %PagingOptions{
         key: %{block_number: block_number, transaction_index: transaction_index}
       }) do
    where(
      query,
      [transaction],
      transaction.block_number <= ^block_number and
        (transaction.block_number < ^block_number or transaction.index < ^transaction_index)
    )
  end

  defp page_transactions(query, _paging_options), do: query

  defp page_token_transfers(
         query,
         %PagingOptions{key: %{block_number: block_number, transaction_index: transaction_index} = key}
       ) do
    condition =
      dynamic(
        [token_transfer, transaction: transaction],
        token_transfer.block_number <= ^block_number and
          (token_transfer.block_number < ^block_number or transaction.index < ^transaction_index or
             (transaction.index == ^transaction_index and ^same_transaction_token_transfers_condition(key)))
      )

    where(query, ^condition)
  end

  defp page_token_transfers(query, _paging_options), do: query

  # the previous page ended on an internal transaction, which goes after the token transfers
  defp same_transaction_token_transfers_condition(%{index: index}) when not is_nil(index), do: dynamic(false)

  # the previous page ended inside an ERC-1155 batch: its log is fetched again,
  # and the returned batch items are dropped after flattening
  defp same_transaction_token_transfers_condition(%{log_index: log_index, index_in_batch: index_in_batch})
       when not is_nil(log_index) and not is_nil(index_in_batch),
       do: dynamic([token_transfer], token_transfer.log_index <= ^log_index)

  defp same_transaction_token_transfers_condition(%{log_index: log_index}) when not is_nil(log_index),
    do: dynamic([token_transfer], token_transfer.log_index < ^log_index)

  # the previous page ended on the transaction itself
  defp same_transaction_token_transfers_condition(_key), do: dynamic(true)

  defp page_internal_transactions(
         query,
         %PagingOptions{key: %{block_number: block_number, transaction_index: transaction_index} = key}
       ) do
    same_transaction_condition =
      case key do
        %{index: index} when not is_nil(index) ->
          dynamic([internal_transaction], internal_transaction.index < ^index)

        # the previous page ended on the transaction or on one of its token transfers
        _ ->
          dynamic(true)
      end

    condition =
      dynamic(
        [internal_transaction],
        internal_transaction.block_number <= ^block_number and
          (internal_transaction.block_number < ^block_number or
             internal_transaction.transaction_index < ^transaction_index or
             (internal_transaction.transaction_index == ^transaction_index and ^same_transaction_condition))
      )

    where(query, ^condition)
  end

  defp page_internal_transactions(query, _paging_options), do: query

  # Keys are compared in descending order, so the negated `index_in_batch` keeps
  # the items of an ERC-1155 batch in the batch order.
  defp sort_key({type, %Transaction{} = transaction}) when type in [:transaction, :safe_transaction, :coin_transfer],
    do: {transaction.block_number, transaction.index, 3, 0, 0}

  defp sort_key({:user_operation, user_operation}),
    do:
      {user_operation.block_number, user_operation.transaction_index, 2, user_operation.bundle_index,
       user_operation.index}

  defp sort_key({:token_transfer, token_transfer}),
    do:
      {token_transfer.block_number, token_transfer.transaction.index, 1, token_transfer.log_index,
       -(token_transfer.index_in_batch || 0)}

  defp sort_key({:internal_transaction, internal_transaction}),
    do: {internal_transaction.block_number, internal_transaction.transaction_index, 0, internal_transaction.index, 0}

  # The sort key of the item the paging key points right after.
  defp paging_key_sort_key(%{block_number: block_number, transaction_index: transaction_index} = key) do
    position =
      case key do
        %{index: index} when not is_nil(index) -> {0, index, 0}
        %{log_index: log_index} when not is_nil(log_index) -> {1, log_index, -(key[:index_in_batch] || 0)}
        %{bundle_index: bundle_index} when not is_nil(bundle_index) -> {2, bundle_index, key.user_operation_index}
        _ -> {3, 0, 0}
      end

    {place, first, second} = position
    {block_number, transaction_index, place, first, second}
  end
end
