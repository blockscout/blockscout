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
  scanned: such balances are not created anymore. A rewrite of the table
  (`VACUUM FULL`, `CLUSTER`, pg_repack) moves rows between pages, so the scan
  is restarted when the end of the scan finds the table rewritten.
  """

  use Explorer.Migrator.FillingMigration

  import Ecto.Query
  import Explorer.QueryHelper, only: [select_ctid: 1, join_on_ctid: 2]

  alias Ecto.Multi
  alias Explorer.Chain.Address.CurrentTokenBalance
  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.Chain.Cache.Counters.{Consolidation, TokenCounters, TokenCountersConsolidator}
  alias Explorer.Chain.{Import, Token}
  alias Explorer.Chain.Import.Runner.Address.CurrentTokenBalances
  alias Explorer.Chain.Import.Runner.Tokens
  alias Explorer.MicroserviceInterfaces.MultichainSearch
  alias Explorer.Migrator.{AddressCurrentTokenBalanceTokenType, FillingMigration, MigrationStatus}
  alias Explorer.Repo

  @migration_name "sanitize_erc_1155_current_token_balances_without_token_ids"
  @recount_batch_size 50
  # extra passes recounting the tokens whose recount failed on a previous pass
  @max_recount_retry_passes 3

  @impl FillingMigration
  def migration_name, do: @migration_name

  @impl FillingMigration
  def dependent_from_migrations, do: [AddressCurrentTokenBalanceTokenType.migration_name()]

  @impl FillingMigration
  def last_unprocessed_identifiers(%{"page" => page, "max_page" => max_page} = state) when page >= max_page do
    table_state = table_state()

    if table_state["relation_filenode"] == state["relation_filenode"] do
      {[], state}
    else
      last_unprocessed_identifiers(Map.merge(state, Map.put(table_state, "page", 0)))
    end
  end

  def last_unprocessed_identifiers(%{"page" => page, "max_page" => max_page} = state) do
    next_page = min(page + batch_size(), max_page)

    {[{page, next_page}], Map.put(state, "page", next_page)}
  end

  def last_unprocessed_identifiers(state) do
    last_unprocessed_identifiers(Map.merge(state, Map.put(table_state(), "page", 0)))
  end

  @impl FillingMigration
  def update_batch([{from_page, to_page}]) do
    {:ok, %{reset_token_counters: reset_token_hashes}} =
      Multi.new()
      |> Multi.run(:deleted, fn repo, _ -> delete_balances(repo, from_page, to_page) end)
      # both the holder counts update and the counters reset lock the tokens of
      # the deleted positive balances, so the tokens are locked here at once
      |> Multi.run(:tokens, fn repo, %{deleted: deleted} ->
        deleted
        |> positive_balances()
        |> Enum.map(& &1.token_contract_address_hash)
        |> Enum.uniq()
        |> lock_tokens(repo)
      end)
      |> Multi.run(:holder_counts, fn repo, %{deleted: deleted} ->
        deltas = CurrentTokenBalances.token_holder_count_deltas(repo, %{deleted: deleted, inserted: []}, :infinity)
        Tokens.update_holder_counts_with_deltas(repo, deltas, %{timeout: :infinity, timestamps: Import.timestamps()})
      end)
      |> Multi.run(:reset_token_counters, fn repo, %{tokens: token_hashes} ->
        {:ok, reset_token_counters(repo, token_hashes)}
      end)
      |> Multi.run(:multichain_search, fn _repo, %{deleted: deleted} ->
        {:ok, send_zero_balances_to_multichain_search(deleted)}
      end)
      |> Repo.transaction(timeout: :infinity)

    # the consolidator could take the markers set in the transaction before the
    # commit, when the counters weren't reset yet, so they are set again
    mark_tokens_dirty(reset_token_hashes)
    TokenCounters.invalidate(reset_token_hashes)

    # the scanned pages are the processed elements, so the timeout between
    # batches applies to the ranges without such balances as well
    to_page - from_page
  end

  # The markers of the tokens with reset counters are kept in memory only, so
  # a restart loses them, and a token without new transfers or reads would keep
  # its counters reset. Such tokens are recounted here: the migration isn't
  # completed before it finishes, so after a restart it runs again. The reset
  # updates the tokens, so the ones not updated since the migration started are
  # left to `Explorer.Migrator.BackfillTokenCounters`.
  @impl FillingMigration
  def on_finish do
    %MigrationStatus{inserted_at: started_at} = MigrationStatus.fetch(@migration_name)

    from(token in Token,
      where: token.type == "ERC-1155" and is_nil(token.counters_updated_at),
      where: token.updated_at >= ^started_at,
      select: token.contract_address_hash
    )
    |> Repo.all(timeout: :infinity)
    |> recount_tokens(@max_recount_retry_passes)
  end

  @impl FillingMigration
  def update_cache, do: :ok

  defp table_state do
    %{rows: [[max_page, relation_filenode]]} =
      Repo.query!("""
      SELECT pg_relation_size('address_current_token_balances') / current_setting('block_size')::bigint,
             pg_relation_filenode('address_current_token_balances')
      """)

    %{"max_page" => max_page, "relation_filenode" => relation_filenode}
  end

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

  # The deleted positive balances could have been exported to the Multichain
  # Search DB already, so they are zeroed there.
  defp send_zero_balances_to_multichain_search(deleted) do
    case positive_balances(deleted) do
      [] ->
        :ignore

      balances ->
        MultichainSearch.send_data_to_queue(%{
          addresses: [],
          blocks: [],
          transactions: [],
          address_coin_balances: [],
          address_current_token_balances: Enum.map(balances, &%{&1 | value: Decimal.new(0)})
        })
    end
  end

  defp lock_tokens([], _repo), do: {:ok, []}

  defp lock_tokens(token_hashes, repo) do
    {:ok, token_hashes |> Token.lock_query() |> repo.all(timeout: :infinity)}
  end

  # The holder count deltas are computed from the balances each transaction
  # sees, so a balance of the same address and token imported concurrently can
  # make both transactions miss each other's change. The holder counts of the
  # affected tokens are therefore recounted by the token counters consolidation,
  # which is safe against concurrent updates. The counters are reset in the
  # deletion transaction, so a restart can't lose the recount.
  defp reset_token_counters(repo, token_hashes) do
    token_hashes
    |> Map.new(&{&1.bytes, 0})
    |> TokenCountersConsolidator.reset_covered_watermarks(repo)
  end

  defp recount_tokens([], _retry_passes), do: :ok

  # a token whose recount keeps failing is left to the consolidator, so that it
  # doesn't keep the migration unfinished
  defp recount_tokens(token_hashes, retry_passes) when retry_passes < 0 do
    token_hashes |> Enum.map(& &1.bytes) |> mark_tokens_dirty()
  end

  defp recount_tokens(token_hashes, retry_passes) do
    safe_block = Consolidation.await_safe_block("#{@migration_name} migration")

    token_hashes
    |> Enum.chunk_every(@recount_batch_size)
    |> Enum.each(&TokenCountersConsolidator.consolidate_tokens(&1, safe_block))

    # the consolidation logs and skips a token whose recount failed, so it keeps
    # its counters reset and is recounted in the next pass
    from(token in Token,
      where: token.contract_address_hash in ^token_hashes and is_nil(token.counters_updated_at),
      select: token.contract_address_hash
    )
    |> Repo.all(timeout: :infinity)
    |> recount_tokens(retry_passes - 1)
  end

  defp mark_tokens_dirty(token_hash_bytes) do
    TokenCounters.mark_dirty(Enum.map(token_hash_bytes, &{&1, BlockNumber.get_max()}))
  end

  defp positive_balances(balances) do
    Enum.filter(balances, &(not is_nil(&1.value) and Decimal.compare(&1.value, 0) == :gt))
  end
end
