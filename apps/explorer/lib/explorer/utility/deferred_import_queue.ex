# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Utility.DeferredImportQueue do
  @moduledoc """
  Keeps block numbers whose data of some kind was not written by the block
  import, because the table the data belongs to was locked by a conflicting
  operation (`VACUUM FULL`, `ALTER TABLE`, etc., see
  `Explorer.Chain.Import.WriteLock`).

  A row `(block_number, kind)` means "the data of `kind` for the consensus
  block at this height is incomplete or stale and must be re-imported". The
  rows are consumed by `Indexer.Fetcher.DeferredImportQueue` once the table is
  writable again.

  Kinds:
  - `:logs` - the logs of the block were not inserted, or the logs of a block
    that lost consensus were not deleted. While a row exists, the API reports
    the logs within the height as not yet processed.
  - `:zilliqa_zrc2_tokens` - (Zilliqa) the ZRC-2 token transfers and adapters
    are not yet derived from the logs which `Indexer.Fetcher.DeferredImportQueue`
    imported at this height. The rows are added in the transaction of the logs
    import, so the derivation is retried until it succeeds.

  `kind` is stored as the Postgres enum `deferred_import_queue_kind`, so a new
  kind needs a migration adding its value to the type.
  """

  use Explorer.Schema
  use Utils.RuntimeEnvHelper, chain_type: [:explorer, :chain_type]

  alias Explorer.{Chain, Repo}
  alias Explorer.Chain.{Block, Import}

  @kinds [:logs, :zilliqa_zrc2_tokens]

  @pending_messages %{
    logs: "Some logs within this block range have not yet been processed"
  }

  # The kinds whose data is derived from the data of other kinds: their heights
  # are processed only after the heights of these kinds, see `batch/2`
  @derived_from %{zilliqa_zrc2_tokens: [:logs]}

  @type kind :: :logs | :zilliqa_zrc2_tokens

  @primary_key false
  typed_schema "deferred_import_queue" do
    field(:block_number, :integer, primary_key: true)
    field(:kind, Ecto.Enum, values: @kinds, primary_key: true)

    timestamps()
  end

  @doc """
  Returns the kinds of deferred data which can be queued on the current chain
  type: `:zilliqa_zrc2_tokens` only on Zilliqa.
  """
  @spec kinds() :: [kind()]
  def kinds do
    if chain_type() == :zilliqa, do: @kinds, else: List.delete(@kinds, :zilliqa_zrc2_tokens)
  end

  @doc """
  Returns the message reported by the API while the data of `kind` within the
  requested block range is in the queue.
  """
  @spec pending_message(:logs) :: String.t()
  def pending_message(kind), do: Map.fetch!(@pending_messages, kind)

  @doc """
  Adds the given block numbers to the queue of `kind` using the given repo, so
  it can be called within an import transaction.

  The existing rows keep their `inserted_at`, which is used for the age metric,
  and get the new `updated_at`.
  """
  @spec enqueue(Ecto.Repo.t(), kind(), [non_neg_integer()], Import.timestamps()) :: :ok
  def enqueue(_repo, _kind, [], _timestamps), do: :ok

  def enqueue(repo, kind, block_numbers, %{inserted_at: inserted_at, updated_at: updated_at}) do
    params =
      block_numbers
      |> Enum.uniq()
      # Enforce DeferredImportQueue ShareLocks order (see docs: sharelocks.md)
      |> Enum.sort()
      |> Enum.map(&%{block_number: &1, kind: kind, inserted_at: inserted_at, updated_at: updated_at})

    repo.insert_all(__MODULE__, params,
      conflict_target: [:block_number, :kind],
      on_conflict: {:replace, [:updated_at]}
    )

    :ok
  end

  @doc """
  Returns up to `limit` block numbers of the queue of `kind`, starting from the
  highest one.

  Only the heights with a consensus block that doesn't wait for a refetch are
  returned: the other heights are re-imported by the catchup fetcher first, and
  must not fill up the batch meanwhile. Nor are the heights still queued for a
  kind the data of `kind` is derived from: the data would be derived from the
  stale data of that kind.
  """
  @spec batch(kind(), pos_integer()) :: [non_neg_integer()]
  def batch(kind, limit) do
    from(q in __MODULE__, as: :queue)
    |> join(:inner, [q], b in Block,
      on: b.number == q.block_number and b.consensus == true and b.refetch_needed == false
    )
    |> where([q], q.kind == ^kind)
    |> exclude_heights_queued_for(Map.get(@derived_from, kind, []))
    |> order_by([q], desc: q.block_number)
    |> limit(^limit)
    |> select([q], q.block_number)
    |> Repo.all()
  end

  @doc """
  Removes the given block numbers from the queue of `kind` using the given repo.
  """
  @spec dequeue(Ecto.Repo.t(), kind(), [non_neg_integer()]) :: :ok
  def dequeue(_repo, _kind, []), do: :ok

  def dequeue(repo, kind, block_numbers) do
    __MODULE__
    |> where([q], q.kind == ^kind and q.block_number in ^block_numbers)
    |> repo.delete_all()

    :ok
  end

  @doc """
  Checks whether any of the given block numbers is in the queue of `kind`.

  ## Options
  - `:api?` - read from the replica.
  """
  @spec block_numbers_pending?(kind(), [non_neg_integer()], Keyword.t()) :: boolean()
  def block_numbers_pending?(kind, block_numbers, options \\ [])

  def block_numbers_pending?(_kind, [], _options), do: false

  def block_numbers_pending?(kind, block_numbers, options) do
    repo = Chain.select_repo(options)

    __MODULE__
    |> where([q], q.kind == ^kind and q.block_number in ^block_numbers)
    |> repo.exists?()
  end

  @doc """
  Checks whether any block number within the given range is in the queue of
  `kind`. A `nil` bound means the range is not bounded from that side.

  ## Options
  - `:api?` - read from the replica.
  """
  @spec block_range_pending?(kind(), non_neg_integer() | nil, non_neg_integer() | nil, Keyword.t()) :: boolean()
  def block_range_pending?(kind, min_block_number, max_block_number, options \\ []) do
    repo = Chain.select_repo(options)

    __MODULE__
    |> where([q], q.kind == ^kind)
    |> where_block_range(min_block_number, max_block_number)
    |> repo.exists?()
  end

  @doc """
  Excludes the rows at the heights in the queue of `kind` from the query by its
  `block_number` field: until a height is processed, its rows may be left from a
  block that lost consensus. Returns the query as is when `exclude?` is falsy.

  `OFFSET 0` keeps PostgreSQL from turning the filter into an anti-join, which it
  estimates to return no rows when the queue is long, and picks a slow plan.
  """
  @spec exclude_queued_heights(Ecto.Queryable.t(), kind(), boolean() | nil) :: Ecto.Queryable.t()
  def exclude_queued_heights(query, kind, exclude? \\ true) do
    if exclude? do
      from(row in query,
        as: :row,
        where:
          not exists(
            from(queue in __MODULE__,
              where: queue.block_number == parent_as(:row).block_number and queue.kind == ^kind,
              offset: 0,
              select: 1
            )
          )
      )
    else
      query
    end
  end

  @doc """
  Returns the highest block number of the queue of `kind` which is not greater
  than `max_block_number` (`nil` means no bound), or `nil` when there is none.

  ## Options
  - `:api?` - read from the replica.
  """
  @spec highest_block_number(kind(), non_neg_integer() | nil, Keyword.t()) :: non_neg_integer() | nil
  def highest_block_number(kind, max_block_number, options \\ []) do
    repo = Chain.select_repo(options)

    __MODULE__
    |> where([q], q.kind == ^kind)
    |> where_block_range(nil, max_block_number)
    |> select([q], max(q.block_number))
    |> repo.one()
  end

  @doc """
  Returns the number of the rows in the queue of `kind` and the oldest
  `inserted_at` among them (`nil` when the queue is empty).
  """
  @spec stats(kind()) :: {non_neg_integer(), DateTime.t() | nil}
  def stats(kind) do
    __MODULE__
    |> where([q], q.kind == ^kind)
    |> select([q], {count(q.block_number), min(q.inserted_at)})
    |> Repo.one()
  end

  defp exclude_heights_queued_for(query, []), do: query

  defp exclude_heights_queued_for(query, kinds) do
    where(
      query,
      [q],
      not exists(
        from(other in __MODULE__,
          where: other.block_number == parent_as(:queue).block_number and other.kind in ^kinds
        )
      )
    )
  end

  defp where_block_range(query, nil, nil), do: query

  defp where_block_range(query, min_block_number, nil),
    do: where(query, [q], q.block_number >= ^min_block_number)

  defp where_block_range(query, nil, max_block_number),
    do: where(query, [q], q.block_number <= ^max_block_number)

  defp where_block_range(query, min_block_number, max_block_number),
    do: where(query, [q], q.block_number >= ^min_block_number and q.block_number <= ^max_block_number)
end
