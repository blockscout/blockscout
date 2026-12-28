# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SignedAuthorization.Reader do
  @moduledoc """
  Reads signed authorization data from the database.
  """

  import Ecto.Query, only: [from: 2, where: 3, with_cte: 3]

  alias Explorer.Chain.{Block, Hash, SignedAuthorization}
  alias Explorer.Repo

  @doc """
  Returns a page of consensus blocks which have signed authorizations with missing statuses, sorted by number.

  The blocks are collected in a materialized CTE before sorting: otherwise the planner may prefer to walk all the
  blocks in the index order looking for a few matching ones.

  ## Parameters

    - `last_block`: The last entry of the previous page, `nil` for the first page.
    - `limit`: The maximum size of the page.

  ## Returns

    - `[%{block_hash: Hash.Full.t(), block_number: Block.block_number()}]`: The page of blocks.
  """
  @spec blocks_with_missing_statuses_page(block_key | nil, pos_integer()) :: [block_key]
        when block_key: %{block_hash: Hash.Full.t(), block_number: Block.block_number()}
  def blocks_with_missing_statuses_page(last_block, limit) do
    blocks_query =
      from(
        b in Block,
        join: t in assoc(b, :transactions),
        join: s in assoc(t, :signed_authorizations),
        where: is_nil(s.status) and b.consensus == true and b.refetch_needed == false,
        distinct: true,
        select: %{hash: b.hash, number: b.number}
      )

    # There is only one consensus block with the given number, so the number is enough to separate pages.
    blocks_query = if last_block, do: where(blocks_query, [b], b.number > ^last_block.block_number), else: blocks_query

    query =
      from(
        b in {"blocks_with_missing_statuses", Block},
        order_by: [asc: b.number],
        limit: ^limit,
        select: %{block_hash: b.hash, block_number: b.number}
      )

    query
    |> with_cte("blocks_with_missing_statuses", as: ^blocks_query, materialized: true)
    |> Repo.all(timeout: :infinity)
  end

  @doc """
  Returns latest successful authorizations for a list of addresses.

  ## Parameters

    - `address_hashes`: The list of `authority` addresses to fetch authorizations for.

  ## Returns

    - `[%{authority: Hash.Address.t(), nonce: non_neg_integer()}]`: The list of latest
      successful authorizations and their nonces for the given addresses, if there are any.
  """
  @spec address_hashes_to_latest_authorizations([Hash.Address.t()]) :: [
          %{authority: Hash.Address.t(), nonce: non_neg_integer()}
        ]
  def address_hashes_to_latest_authorizations(address_hashes) do
    query =
      from(
        s in SignedAuthorization,
        where: s.authority in ^address_hashes and s.status == :ok,
        select: %{authority: s.authority, nonce: max(s.nonce)},
        group_by: s.authority
      )

    Repo.all(query)
  end
end
