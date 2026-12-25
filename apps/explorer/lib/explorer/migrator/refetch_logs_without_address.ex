# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.RefetchLogsWithoutAddress do
  @moduledoc """
  Restores the address and the first topic of the logs without an address from the node.

  `Explorer.Migrator.FillLogsOptimizedFields` of v12.0.0 and v12.0.1 wiped `address_id` and `first_topic_id` of the
  logs which had already been stored in the optimized format: mostly the ones imported between the upgrade and the
  start of that migration. The wiped values are not stored anywhere else in the database.

  The logs of a block are left as they are if the node doesn't return all of them, e.g. when the block is pruned. The
  migration is not completed then: it fails after a pause, and the supervisor restarts it to try these blocks again.
  """

  use Explorer.Migrator.FillingMigration, skip_meta_update?: true

  require Logger

  import Ecto.Query

  alias EthereumJSONRPC.Logs
  alias Explorer.Chain.{Block, Log}
  alias Explorer.Chain.Import.Runner.Logs, as: LogsRunner
  alias Explorer.Migrator.{FillingMigration, FillLogsOptimizedFields}
  alias Explorer.Repo
  alias Explorer.Utility.DeferredImportQueue

  @migration_name "refetch_logs_without_address"
  @max_attempts 10
  @request_retry_interval :timer.seconds(30)
  @restart_interval :timer.hours(1)
  # limited by the number of the query parameters
  @update_chunk_size 10_000

  @impl FillingMigration
  def migration_name, do: @migration_name

  @impl FillingMigration
  def dependent_from_migrations, do: [FillLogsOptimizedFields.migration_name()]

  @impl FillingMigration
  def last_unprocessed_identifiers(state) do
    limit = batch_size() * concurrency()

    block_numbers =
      state
      |> unprocessed_data_query()
      |> select([l], l.block_number)
      |> limit(^limit)
      |> Repo.all(timeout: :infinity)

    case List.last(block_numbers) do
      nil -> {[], state}
      min_block_number -> {block_numbers, Map.put(state, "max_block_number", min_block_number - 1)}
    end
  end

  @impl FillingMigration
  def unprocessed_data_query(state) do
    query =
      from(l in damaged_logs(),
        distinct: [asc: l.address_id, desc: l.block_number],
        order_by: [asc: l.address_id, desc: l.block_number, desc: l.index]
      )

    case state do
      %{"max_block_number" => max_block_number} -> where(query, [l], l.block_number <= ^max_block_number)
      _ -> query
    end
  end

  @impl FillingMigration
  def update_batch(block_numbers), do: block_numbers |> Enum.map(&restore_logs/1) |> Enum.sum()

  @impl FillingMigration
  def on_finish do
    if Repo.exists?(damaged_logs(), timeout: :infinity) do
      # without the pause the migration would restart in a loop when the node doesn't have the logs
      pause(@restart_interval)
      raise "Some logs are not restored, the migration has to be restarted"
    end
  end

  @impl FillingMigration
  def update_cache, do: :ok

  # The logs without a transaction are skipped: they exist only on Celo, and can't be matched with the ones of the node.
  # The logs at the queued heights may be left from another block, and are replaced by the fetcher of the queue
  defp damaged_logs do
    query = from(l in Log, where: is_nil(l.address_id) and not is_nil(l.transaction_index))

    DeferredImportQueue.exclude_queued_heights(query, :logs)
  end

  defp restore_logs(block_number) do
    with {:ok, logs} <- fetch_logs(block_number),
         {:ok, logs_to_restore} <- filter_damaged_logs(logs, block_number) do
      logs_to_restore |> Enum.chunk_every(@update_chunk_size) |> Enum.map(&update_logs(&1, block_number)) |> Enum.sum()
    else
      error ->
        Logger.warning(fn -> ["Logs of the block ", to_string(block_number), " are not restored: ", inspect(error)] end)
        0
    end
  end

  # Only a request without a response is repeated: the node may be temporarily unavailable
  defp fetch_logs(block_number, attempts_left \\ @max_attempts) do
    request = Logs.request(block_number, %{from_block: block_number, to_block: block_number})

    case EthereumJSONRPC.json_rpc([request], Application.get_env(:explorer, :json_rpc_named_arguments)) do
      {:ok, [%{result: logs}]} when is_list(logs) ->
        {:ok, logs |> Logs.to_elixir() |> Logs.elixir_to_params()}

      {:ok, response} ->
        {:error, response}

      {:error, _reason} when attempts_left > 1 ->
        pause(@request_retry_interval)
        fetch_logs(block_number, attempts_left - 1)

      error ->
        error
    end
  end

  defp pause(interval), do: Process.sleep(Application.get_env(:explorer, __MODULE__)[:retry_interval] || interval)

  # The logs are matched by all the fields which are not wiped: the node may have another block at this height, and the
  # stored logs may be left from another one. If the node returns duplicated indexes, the indexer renumbers the logs of the
  # block, so they can't be matched
  defp filter_damaged_logs(logs, block_number) do
    query =
      from(l in damaged_logs(),
        join: b in Block,
        on: b.number == l.block_number and b.consensus == true,
        where: l.block_number == ^block_number,
        select: %{l | block_hash: b.hash, data: l.compressed_data}
      )

    stored_logs = query |> Repo.all(timeout: :infinity) |> MapSet.new(&not_wiped_fields/1)
    damaged_logs = Enum.filter(logs, &(not_wiped_fields(&1) in stored_logs))

    if Enum.count(damaged_logs) == MapSet.size(stored_logs) and Enum.uniq_by(logs, & &1.index) == logs,
      do: {:ok, damaged_logs},
      else: {:error, :not_matched_logs}
  end

  defp not_wiped_fields(log) do
    [:block_hash, :transaction_index, :index, :data, :second_topic, :third_topic, :fourth_topic]
    |> Enum.map(&(log |> Map.fetch!(&1) |> to_string() |> String.downcase()))
  end

  # Unlike the import, sets only the wiped fields, and waits if the table is locked
  defp update_logs(logs, block_number) do
    values =
      logs
      |> LogsRunner.prepare_data()
      |> Enum.map(&Map.take(&1, [:transaction_index, :index, :address_id, :first_topic_id]))

    query =
      from(l in damaged_logs(),
        join: v in values(values, Log),
        on: v.transaction_index == l.transaction_index and v.index == l.index,
        where: l.block_number == ^block_number,
        update: [set: [address_id: v.address_id, first_topic_id: v.first_topic_id]]
      )

    {count, _} = Repo.update_all(query, [], timeout: :infinity)
    count
  end
end
