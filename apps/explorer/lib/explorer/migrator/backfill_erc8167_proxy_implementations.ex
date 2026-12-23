# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.BackfillERC8167ProxyImplementations do
  @moduledoc """
  Resolves again the cached proxy implementations of ERC-8167 modular dispatch
  proxies, which were stored before this proxy type was supported.

  Such a proxy used to be cached either as a contract without implementations
  or, when the contract matches another proxy pattern as well, with the type and
  the implementations of that pattern only. A cached row is served until it is
  refetched, and an empty row of a verified contract is kept for a long time.

  The candidates are the contracts which emitted the `SelectorDelegated` event
  and have a cached `proxy_implementations` row of a type other than `erc8167`.
  The contracts without a cached row are not candidates: they are resolved on
  demand. The proxies which don't emit the event, which the standard only
  recommends, can't be found in the database: they are resolved with the new
  type when their cached row expires.

  Every candidate goes through the regular proxy detection, so a contract which
  emits the event without being an ERC-8167 proxy keeps its data. A candidate
  whose detection failed on the node side keeps its cached row and is skipped:
  to re-run the migration, delete the `backfill_erc8167_proxy_implementations`
  record from the `migration_status` table.

  The candidates are found again whenever the migration starts, in the same
  order, and the migration state keeps the last processed one, so an
  interrupted migration resumes from the contract it stopped at.
  """

  use Explorer.Migrator.FillingMigration

  require Logger

  alias Explorer.Chain.{Hash, Log}
  alias Explorer.Chain.SmartContract.Proxy
  alias Explorer.Chain.SmartContract.Proxy.ERC8167
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Explorer.Migrator.FillingMigration
  alias Explorer.Repo

  @migration_name "backfill_erc8167_proxy_implementations"

  # the process dictionary key of the candidates found on start
  @candidates_key :backfill_erc8167_proxy_implementations_candidates

  @impl FillingMigration
  def migration_name, do: @migration_name

  @impl FillingMigration
  def unprocessed_data_query, do: nil

  # The candidate list is kept in memory rather than in the migration state,
  # which is saved after every batch: the state keeps the last processed
  # candidate only.
  @impl FillingMigration
  def last_unprocessed_identifiers(state) do
    cursor = state["last_processed"]

    {identifiers, _rest} =
      candidates()
      |> Enum.drop_while(&(not is_nil(cursor) and &1 <= cursor))
      |> Enum.split(batch_size() * concurrency())

    case List.last(identifiers) do
      nil -> {[], state}
      last_identifier -> {identifiers, Map.put(state, "last_processed", last_identifier)}
    end
  end

  @impl FillingMigration
  def update_batch(identifiers) do
    Enum.count(identifiers, fn proxy_address_hash_string ->
      {:ok, proxy_address_hash} = Hash.Address.cast(proxy_address_hash_string)

      case Proxy.fetch_implementation_address_hash(proxy_address_hash, []) do
        %Implementation{} ->
          true

        result ->
          Logger.warning(
            "BackfillERC8167ProxyImplementations skipped #{proxy_address_hash_string}: " <>
              "proxy detection returned #{inspect(result)}"
          )

          false
      end
    end)
  end

  @impl FillingMigration
  def update_cache, do: :ok

  defp candidates do
    case Process.get(@candidates_key) do
      nil ->
        candidates = find_candidates()
        Logger.info("BackfillERC8167ProxyImplementations found #{Enum.count(candidates)} candidate proxies")
        Process.put(@candidates_key, candidates)
        candidates

      candidates ->
        candidates
    end
  end

  # The emitters of `SelectorDelegated` logs, found through the index on the
  # first topic, ordered by the address. The lowercase hex strings sort the same
  # way as the addresses.
  defp find_candidates do
    emitters_query =
      from(l in Log, where: ^Log.topic_filter_dynamic(:first_topic, [ERC8167.selector_delegated_event()]))
      |> Log.join_address_mapping_query()
      |> distinct(true)
      |> select([l], %{address_hash: coalesce(l.address_hash, as(:address_mapping).address_hash)})

    from(proxy_implementations in Implementation,
      join: emitter in subquery(emitters_query),
      on: emitter.address_hash == proxy_implementations.proxy_address_hash,
      where: is_nil(proxy_implementations.proxy_type) or proxy_implementations.proxy_type != :erc8167,
      order_by: proxy_implementations.proxy_address_hash,
      select: proxy_implementations.proxy_address_hash
    )
    |> Repo.all(timeout: :infinity)
    |> Enum.map(&to_string/1)
  end
end
