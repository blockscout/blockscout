# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeErc1155CurrentTokenBalancesWithoutTokenIds do
  @moduledoc """
  Deletes current token balances of ERC-1155 tokens without token id and
  updates holder counts of the affected tokens.

  ERC-1155 balances are tracked per token id only, so such rows are never
  fetched or updated, see https://github.com/blockscout/blockscout/issues/9188.

  No index can find such rows, so the table is scanned once, by ranges of
  `batch_size` pages (TID Range Scans, PostgreSQL 14+). Every range is scanned by a short query,
  so no snapshot is held during the whole scan, and the next page is saved in
  the migration meta. The pages added after the start of the migration are not
  scanned: such balances are not created anymore.
  """

  use Explorer.Migrator.FillingMigration

  import Ecto.Query
  import Explorer.QueryHelper, only: [select_ctid: 1, join_on_ctid: 2]

  alias Ecto.Multi
  alias Explorer.Chain.Address.CurrentTokenBalance
  alias Explorer.Chain.Import
  alias Explorer.Chain.Import.Runner.Address.CurrentTokenBalances
  alias Explorer.Chain.Import.Runner.Tokens
  alias Explorer.Migrator.{AddressCurrentTokenBalanceTokenType, FillingMigration}
  alias Explorer.Repo

  @migration_name "sanitize_erc_1155_current_token_balances_without_token_ids"

  @impl FillingMigration
  def migration_name, do: @migration_name

  @impl FillingMigration
  def dependent_from_migrations, do: [AddressCurrentTokenBalanceTokenType.migration_name()]

  @impl FillingMigration
  def last_unprocessed_identifiers(%{"page" => page, "max_page" => max_page} = state) when page >= max_page do
    {[], state}
  end

  def last_unprocessed_identifiers(%{"page" => page, "max_page" => max_page} = state) do
    next_page = min(page + batch_size(), max_page)

    {[{page, next_page}], Map.put(state, "page", next_page)}
  end

  def last_unprocessed_identifiers(state) do
    %{rows: [[max_page]]} =
      Repo.query!("SELECT pg_relation_size('address_current_token_balances') / current_setting('block_size')::bigint")

    last_unprocessed_identifiers(Map.merge(state, %{"page" => 0, "max_page" => max_page}))
  end

  @impl FillingMigration
  def update_batch([{from_page, to_page}]) do
    {:ok, _} =
      Multi.new()
      |> Multi.run(:deleted, fn repo, _ -> delete_balances(repo, from_page, to_page) end)
      |> Multi.run(:holder_counts, fn repo, %{deleted: deleted} ->
        deltas = CurrentTokenBalances.token_holder_count_deltas(repo, %{deleted: deleted, inserted: []}, :infinity)
        Tokens.update_holder_counts_with_deltas(repo, deltas, %{timeout: :infinity, timestamps: Import.timestamps()})
      end)
      |> Repo.transaction(timeout: :infinity)

    # the scanned pages are the processed elements, so the timeout between
    # batches applies to the ranges without such balances as well
    to_page - from_page
  end

  @impl FillingMigration
  def update_cache, do: :ok

  defp delete_balances(repo, from_page, to_page) do
    ordered_query =
      from(
        ctb in CurrentTokenBalance,
        where: fragment(~s(?."ctid" >= ?::tid AND ?."ctid" < ?::tid), ctb, ^{from_page, 0}, ctb, ^{to_page, 0}),
        where: ctb.token_type == "ERC-1155" and is_nil(ctb.token_id),
        # a subquery, not a join: it looks up the token only for the rows that
        # match the conditions above, while a join hashes all ERC-1155 tokens
        where:
          fragment(
            "(SELECT type FROM tokens WHERE contract_address_hash = ?) = 'ERC-1155'",
            ctb.token_contract_address_hash
          ),
        select: select_ctid(ctb),
        # Enforce CurrentTokenBalance ShareLocks order (see docs: sharelocks.md)
        order_by: [ctb.token_contract_address_hash, ctb.token_id, ctb.address_hash],
        lock: "FOR UPDATE"
      )

    query =
      from(
        ctb in CurrentTokenBalance,
        inner_join: ordered_ctb in subquery(ordered_query),
        on: join_on_ctid(ctb, ordered_ctb),
        select: map(ctb, [:address_hash, :token_contract_address_hash, :token_id, :token_type, :value])
      )

    {_count, deleted} = repo.delete_all(query, timeout: :infinity)

    {:ok, deleted}
  end
end
