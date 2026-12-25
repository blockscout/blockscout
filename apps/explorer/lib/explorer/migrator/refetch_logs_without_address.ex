# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.RefetchLogsWithoutAddress do
  @moduledoc """
  Re-imports the logs without an address from the node.

  `Explorer.Migrator.FillLogsOptimizedFields` of v12.0.0 and v12.0.1 wiped `address_id` and `first_topic_id` of the
  logs which had already been stored in the optimized format: mostly the ones imported between the upgrade and the
  start of that migration. The wiped values are not stored anywhere else in the database.

  The logs of a block are left as they are if the node doesn't return all of them, e.g. when the block is pruned.
  """

  use Explorer.Migrator.FillingMigration

  require Logger

  import Ecto.Query

  alias EthereumJSONRPC.Logs
  alias Explorer.{Chain, Repo}
  alias Explorer.Chain.{Block, Log}
  alias Explorer.Migrator.{FillingMigration, FillLogsOptimizedFields}

  @migration_name "refetch_logs_without_address"
  @max_attempts 10
  @default_retry_interval :timer.seconds(30)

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
      from(l in Log,
        where: is_nil(l.address_id),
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
  def update_cache, do: :ok

  defp restore_logs(block_number) do
    with {:ok, logs} <- fetch_logs(block_number),
         {:ok, damaged_logs} <- filter_damaged_logs(logs, block_number),
         {:ok, _} <- Chain.import(%{logs: %{params: damaged_logs, timeout: :infinity}}) do
      Enum.count(damaged_logs)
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
        Process.sleep(Application.get_env(:explorer, __MODULE__)[:retry_interval] || @default_retry_interval)
        fetch_logs(block_number, attempts_left - 1)

      error ->
        error
    end
  end

  # The logs are matched by the hash of the stored block as well, since the node may have another block at this height.
  # The logs without a transaction (they exist only on Celo) are skipped
  defp filter_damaged_logs(logs, block_number) do
    query =
      from(l in Log,
        join: b in Block,
        on: b.number == l.block_number and b.consensus == true,
        where: is_nil(l.address_id) and l.block_number == ^block_number and not is_nil(l.transaction_index),
        select: {b.hash, l.transaction_index, l.index}
      )

    keys =
      query
      |> Repo.all(timeout: :infinity)
      |> MapSet.new(fn {block_hash, transaction_index, index} -> {to_string(block_hash), transaction_index, index} end)

    damaged_logs = Enum.filter(logs, &MapSet.member?(keys, {&1.block_hash, &1.transaction_index, &1.index}))

    if Enum.count(damaged_logs) == MapSet.size(keys), do: {:ok, damaged_logs}, else: {:error, :incomplete_logs}
  end
end
