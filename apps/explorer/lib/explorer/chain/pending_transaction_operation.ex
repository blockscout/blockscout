# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.PendingTransactionOperation do
  @moduledoc """
  Tracks a transaction that has pending operations.
  """

  use Explorer.Schema

  alias Explorer.Chain.{Hash, Transaction}
  alias Explorer.Repo

  @required_attrs ~w(transaction_hash)a

  @typedoc """
   * `transaction_hash` - the hash of the transaction that has pending operations.
  """
  @primary_key false
  typed_schema "pending_transaction_operations" do
    timestamps()

    belongs_to(:transaction, Transaction,
      foreign_key: :transaction_hash,
      primary_key: true,
      references: :hash,
      type: Hash.Full,
      null: false
    )

    field(:priority, :integer)
  end

  def changeset(%__MODULE__{} = pending_ops, attrs) do
    pending_ops
    |> cast(attrs, @required_attrs)
    |> validate_required(@required_attrs)
  end

  @doc """
    Returns the count of pending blocks in provided range
    (between `from_block_number` and `to_block_number`).
  """
  @spec blocks_count_in_range(integer(), integer()) :: integer()
  def blocks_count_in_range(from_block_number, to_block_number) when from_block_number <= to_block_number do
    __MODULE__
    |> join(:inner, [pto], t in assoc(pto, :transaction))
    |> where([_pto, t], t.block_number >= ^from_block_number)
    |> where([_pto, t], t.block_number <= ^to_block_number)
    |> select([_pto, t], count(t.block_number, :distinct))
    |> Repo.one()
  end

  @doc """
  Returns the lowest block number among the transactions that have pending
  operations, or `nil` when there are none.

  The table has no block number of its own, so every pending operation is
  looked up in `transactions` by the primary key: the cost grows with the number
  of pending operations.
  """
  @spec min_block_number() :: non_neg_integer() | nil
  def min_block_number do
    __MODULE__
    |> join(:inner, [pto], t in assoc(pto, :transaction))
    |> select([_pto, t], min(t.block_number))
    |> Repo.one(timeout: :infinity)
  end

  @doc """
  Returns a page of params of the transactions with unfetched internal transactions, using
  the `pending_transaction_operation` table.

  The transactions are sorted by block number and index in the direction set by
  `INDEXER_INTERNAL_TRANSACTIONS_FETCH_ORDER`. Transactions that are not included in a block
  can't be traced, so they are skipped.

  ## Parameters
  - `last_transaction`: The last entry of the previous page, `nil` for the first page.
  - `limit`: The maximum size of the page.
  - `with_priority?`: Whether to return only the transactions with priority set.
  """
  @spec unfetched_transactions_page(transaction_params | nil, pos_integer(), boolean()) :: [transaction_params]
        when transaction_params: %{
               block_number: non_neg_integer(),
               hash: Hash.Full.t(),
               index: non_neg_integer(),
               type: non_neg_integer() | nil
             }
  def unfetched_transactions_page(last_transaction, limit, with_priority? \\ false) do
    direction = Application.get_env(:indexer, :internal_transactions_fetch_order)

    query =
      from(
        po in __MODULE__,
        join: t in assoc(po, :transaction),
        where: not is_nil(t.block_number) and not is_nil(t.index),
        select: %{block_number: t.block_number, hash: t.hash, index: t.index, type: t.type},
        order_by: [{^direction, t.block_number}, {^direction, t.index}],
        limit: ^limit
      )

    query
    |> maybe_add_priority_filter(with_priority?)
    |> page_after(last_transaction, direction)
    |> Repo.all(timeout: :infinity)
  end

  defp page_after(query, nil, _direction), do: query

  defp page_after(query, %{block_number: block_number, index: index}, :asc),
    do: where(query, [_po, t], fragment("(?, ?) > (?, ?)", t.block_number, t.index, ^block_number, ^index))

  defp page_after(query, %{block_number: block_number, index: index}, :desc),
    do: where(query, [_po, t], fragment("(?, ?) < (?, ?)", t.block_number, t.index, ^block_number, ^index))

  defp maybe_add_priority_filter(query, false), do: query

  defp maybe_add_priority_filter(query, true) do
    from(pto in query,
      where: not is_nil(pto.priority)
    )
  end
end
