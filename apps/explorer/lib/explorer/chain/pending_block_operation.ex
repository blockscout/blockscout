# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.PendingBlockOperation do
  @moduledoc """
  Tracks a block that has pending operations.
  """

  use Explorer.Schema

  alias Explorer.Chain.{Block, Hash}
  alias Explorer.Repo

  @required_attrs ~w(block_hash block_number)a

  @typedoc """
   * `block_hash` - the hash of the block that has pending operations.
  """
  @primary_key false
  typed_schema "pending_block_operations" do
    timestamps()

    field(:block_number, :integer, null: false)

    belongs_to(:block, Block,
      foreign_key: :block_hash,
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
    |> foreign_key_constraint(:block_hash)
    |> unique_constraint(:block_hash, name: :pending_block_operations_pkey)
  end

  def block_hashes do
    from(
      pending_ops in __MODULE__,
      select: pending_ops.block_hash
    )
  end

  @doc """
    Returns the count of pending block operations in provided blocks range
    (between `from_block_number` and `to_block_number`).
  """
  @spec blocks_count_in_range(integer(), integer()) :: integer()
  def blocks_count_in_range(from_block_number, to_block_number) when from_block_number <= to_block_number do
    __MODULE__
    |> where([pbo], pbo.block_number >= ^from_block_number)
    |> where([pbo], pbo.block_number <= ^to_block_number)
    |> select([pbo], count(pbo.block_number))
    |> Repo.one(timeout: :infinity)
  end

  @doc """
  Returns a page of numbers of the blocks with unfetched internal transactions, using
  the `pending_block_operation` table.

  The numbers are sorted in the direction set by `INDEXER_INTERNAL_TRANSACTIONS_FETCH_ORDER`.

  ## Parameters
  - `last_block_number`: The last number of the previous page, `nil` for the first page.
  - `limit`: The maximum size of the page.
  - `with_priority?`: Whether to return only the blocks with priority set.
  """
  @spec unfetched_block_numbers_page(Block.block_number() | nil, pos_integer(), boolean()) :: [Block.block_number()]
  def unfetched_block_numbers_page(last_block_number, limit, with_priority? \\ false) do
    direction = Application.get_env(:indexer, :internal_transactions_fetch_order)

    query =
      from(
        po in __MODULE__,
        where: not is_nil(po.block_number),
        select: po.block_number,
        order_by: [{^direction, po.block_number}],
        limit: ^limit
      )

    query
    |> maybe_add_priority_filter(with_priority?)
    |> page_after(last_block_number, direction)
    |> Repo.all(timeout: :infinity)
  end

  defp page_after(query, nil, _direction), do: query
  defp page_after(query, block_number, :asc), do: where(query, [po], po.block_number > ^block_number)
  defp page_after(query, block_number, :desc), do: where(query, [po], po.block_number < ^block_number)

  defp maybe_add_priority_filter(query, false), do: query

  defp maybe_add_priority_filter(query, true) do
    from(pbo in query,
      where: not is_nil(pbo.priority)
    )
  end
end
