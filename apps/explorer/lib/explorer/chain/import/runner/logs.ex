# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.Logs do
  @moduledoc """
  Bulk imports `t:Explorer.Chain.Log.t/0`.
  """

  use Utils.RuntimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  require Ecto.Query

  alias Ecto.{Changeset, Multi, Repo}
  alias Explorer.Chain.{Import, Log}
  alias Explorer.Chain.Import.Runner.Helper
  alias Explorer.Chain.Import.WriteLock
  alias Explorer.Prometheus.Instrumenter
  alias Explorer.Utility.{AddressIdToAddressHash, DeferredImportQueue, LogFirstTopic, LogHelper}

  import Ecto.Query, only: [from: 2]

  @behaviour Import.Runner

  # milliseconds
  @timeout 60_000

  @type imported :: [Log.t()]

  @impl Import.Runner
  def ecto_schema_module, do: Log

  @impl Import.Runner
  def option_key, do: :logs

  @impl Import.Runner
  def imported_table_row do
    %{
      value_type: "[#{ecto_schema_module()}.t()]",
      value_description: "List of `t:#{ecto_schema_module()}.t/0`s"
    }
  end

  @impl Import.Runner
  def run(multi, changes_list, %{timestamps: timestamps} = options) do
    insert_options =
      options
      |> Map.get(option_key(), %{})
      |> Map.take(~w(on_conflict timeout)a)
      |> Map.put_new(:timeout, @timeout)
      |> Map.put(:timestamps, timestamps)

    Multi.run(multi, :logs, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn -> run_insert(repo, changes_list, insert_options) end,
        :block_referencing,
        :logs,
        :logs
      )
    end)
  end

  @impl Import.Runner
  def prepare_data(logs_params) do
    address_hash_to_address_id_map =
      logs_params
      |> Enum.map(& &1.address_hash)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> AddressIdToAddressHash.find_or_create_multiple()

    first_topic_to_id_map =
      logs_params
      |> Enum.map(&Map.get(&1, :first_topic))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> LogFirstTopic.find_or_create_multiple()

    Enum.map(logs_params, fn entry ->
      entry
      |> Map.drop([:address_hash, :first_topic, :data])
      |> Map.put(:address_id, address_hash_to_address_id_map[String.downcase(to_string(entry[:address_hash]))])
      |> Map.put(
        :first_topic_id,
        entry[:first_topic] && first_topic_to_id_map[String.downcase(to_string(entry[:first_topic]))]
      )
      |> Map.put(:compressed_data, entry[:data])
    end)
  end

  @impl Import.Runner
  def timeout, do: @timeout

  defp run_insert(_repo, [], _insert_options), do: {:ok, []}

  # The `logs` table lock is probed first, before `FOR SHARE` on `blocks`, so
  # that no block rows are held while waiting for it. While the table is locked
  # by a conflicting lock (e.g. `VACUUM FULL`), the logs are not inserted: their
  # heights are queued instead and the import goes on, see
  # `Explorer.Utility.DeferredImportQueue`.
  defp run_insert(repo, changes_list, %{timestamps: timestamps} = insert_options) do
    case WriteLock.acquire(repo, Log) do
      :ok ->
        # logs of a block that lost consensus after its import must not be inserted, see the helper docs
        consensus_changes_list =
          Helper.reject_changes_of_non_consensus_blocks(repo, changes_list, insert_options, "logs")

        insert(repo, consensus_changes_list, insert_options)

      :locked ->
        block_numbers =
          changes_list
          |> Enum.map(&Map.get(&1, :block_number))
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        :ok = DeferredImportQueue.enqueue(repo, :logs, block_numbers, timestamps)
        {:ok, []}
    end
  end

  @spec insert(Repo.t(), [map()], %{
          optional(:on_conflict) => Import.Runner.on_conflict(),
          required(:timeout) => timeout,
          required(:timestamps) => Import.timestamps()
        }) ::
          {:ok, [Log.t()]}
          | {:error, [Changeset.t()]}
  defp insert(repo, changes_list, %{timeout: timeout, timestamps: timestamps} = options) when is_list(changes_list) do
    on_conflict = Map.get_lazy(options, :on_conflict, &default_on_conflict/0)

    # Enforce Log ShareLocks order (see docs: sharelocks.md)
    {ordered_changes_list, conflict_target} =
      case chain_identity() do
        {:optimism, :celo} ->
          if LogHelper.primary_key_updated?() do
            {
              Enum.sort_by(changes_list, &{&1.block_number, &1.index}),
              [:index, :block_number]
            }
          else
            {
              Enum.sort_by(changes_list, &{&1.block_number, &1.index}),
              [:index, :block_hash]
            }
          end

        _ ->
          if LogHelper.primary_key_updated?() do
            {
              Enum.sort_by(changes_list, &{&1.block_number, &1.transaction_index, &1.index}),
              [:transaction_index, :index, :block_number]
            }
          else
            {
              Enum.sort_by(changes_list, &{&1.block_number, &1.transaction_index, &1.index}),
              [:transaction_hash, :index, :block_hash]
            }
          end
      end

    {:ok, _} =
      Import.insert_changes_list(
        repo,
        ordered_changes_list,
        conflict_target: conflict_target,
        on_conflict: on_conflict,
        for: Log,
        returning: true,
        timeout: timeout,
        timestamps: timestamps
      )
  end

  defp default_on_conflict do
    case chain_identity() do
      {:optimism, :celo} ->
        if LogHelper.primary_key_updated?() do
          from(
            log in Log,
            update: [
              set: [
                address_id: fragment("EXCLUDED.address_id"),
                compressed_data: fragment("EXCLUDED.compressed_data"),
                first_topic_id: fragment("EXCLUDED.first_topic_id"),
                second_topic: fragment("EXCLUDED.second_topic"),
                third_topic: fragment("EXCLUDED.third_topic"),
                fourth_topic: fragment("EXCLUDED.fourth_topic"),
                # Don't update `index` as it is part of the composite primary key and used for the conflict target
                transaction_index: fragment("EXCLUDED.transaction_index"),
                inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", log.inserted_at),
                updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", log.updated_at)
              ]
            ],
            where:
              fragment(
                "(EXCLUDED.address_id, EXCLUDED.compressed_data, EXCLUDED.first_topic_id, EXCLUDED.second_topic, EXCLUDED.third_topic, EXCLUDED.fourth_topic, EXCLUDED.transaction_index) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?)",
                log.address_id,
                log.compressed_data,
                log.first_topic_id,
                log.second_topic,
                log.third_topic,
                log.fourth_topic,
                log.transaction_index
              )
          )
        else
          from(
            log in Log,
            update: [
              set: [
                address_id: fragment("EXCLUDED.address_id"),
                compressed_data: fragment("EXCLUDED.compressed_data"),
                first_topic_id: fragment("EXCLUDED.first_topic_id"),
                second_topic: fragment("EXCLUDED.second_topic"),
                third_topic: fragment("EXCLUDED.third_topic"),
                fourth_topic: fragment("EXCLUDED.fourth_topic"),
                # Don't update `index` as it is part of the composite primary key and used for the conflict target
                transaction_hash: fragment("EXCLUDED.transaction_hash"),
                inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", log.inserted_at),
                updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", log.updated_at)
              ]
            ],
            where:
              fragment(
                "(EXCLUDED.address_id, EXCLUDED.compressed_data, EXCLUDED.first_topic_id, EXCLUDED.second_topic, EXCLUDED.third_topic, EXCLUDED.fourth_topic, EXCLUDED.transaction_hash) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?)",
                log.address_id,
                log.compressed_data,
                log.first_topic_id,
                log.second_topic,
                log.third_topic,
                log.fourth_topic,
                log.transaction_hash
              )
          )
        end

      _ ->
        if LogHelper.primary_key_updated?() do
          from(
            log in Log,
            update: [
              set: [
                address_id: fragment("EXCLUDED.address_id"),
                compressed_data: fragment("EXCLUDED.compressed_data"),
                first_topic_id: fragment("EXCLUDED.first_topic_id"),
                second_topic: fragment("EXCLUDED.second_topic"),
                third_topic: fragment("EXCLUDED.third_topic"),
                fourth_topic: fragment("EXCLUDED.fourth_topic"),
                # Don't update `index` as it is part of the composite primary key and used for the conflict target
                # Don't update `transaction_index` as it is part of the composite primary key and used for the conflict target
                inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", log.inserted_at),
                updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", log.updated_at)
              ]
            ],
            where:
              fragment(
                "(EXCLUDED.address_id, EXCLUDED.compressed_data, EXCLUDED.first_topic_id, EXCLUDED.second_topic, EXCLUDED.third_topic, EXCLUDED.fourth_topic) IS DISTINCT FROM (?, ?, ?, ?, ?, ?)",
                log.address_id,
                log.compressed_data,
                log.first_topic_id,
                log.second_topic,
                log.third_topic,
                log.fourth_topic
              )
          )
        else
          from(
            log in Log,
            update: [
              set: [
                address_id: fragment("EXCLUDED.address_id"),
                compressed_data: fragment("EXCLUDED.compressed_data"),
                first_topic_id: fragment("EXCLUDED.first_topic_id"),
                second_topic: fragment("EXCLUDED.second_topic"),
                third_topic: fragment("EXCLUDED.third_topic"),
                fourth_topic: fragment("EXCLUDED.fourth_topic"),
                # Don't update `index` as it is part of the composite primary key and used for the conflict target
                # `transaction_index` is not a part of the conflict target yet, so it has to be updated in order to
                # backfill the rows inserted before the `transaction_index` column was introduced. Otherwise such rows
                # violate the `logs_transaction_index_not_null` constraint on update.
                transaction_index: fragment("EXCLUDED.transaction_index"),
                inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", log.inserted_at),
                updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", log.updated_at)
              ]
            ],
            where:
              fragment(
                "(EXCLUDED.address_id, EXCLUDED.compressed_data, EXCLUDED.first_topic_id, EXCLUDED.second_topic, EXCLUDED.third_topic, EXCLUDED.fourth_topic, EXCLUDED.transaction_index) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?)",
                log.address_id,
                log.compressed_data,
                log.first_topic_id,
                log.second_topic,
                log.third_topic,
                log.fourth_topic,
                log.transaction_index
              )
          )
        end
    end
  end
end
