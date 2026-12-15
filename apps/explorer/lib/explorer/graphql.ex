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
    Token,
    TokenTransfer,
    Transaction
  }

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
