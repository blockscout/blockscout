# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.RefetchLogsWithoutAddressTest do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.Log
  alias Explorer.Migrator.{FillLogsOptimizedFields, MigrationStatus, RefetchLogsWithoutAddress}
  alias Explorer.Utility.DeferredImportQueue

  @moduletag capture_log: true

  @migration_name RefetchLogsWithoutAddress.migration_name()

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    configuration = Application.get_env(:explorer, RefetchLogsWithoutAddress)

    Application.put_env(
      :explorer,
      RefetchLogsWithoutAddress,
      Keyword.merge(configuration || [], batch_size: 1, concurrency: 2, retry_interval: 0)
    )

    on_exit(fn -> Application.put_env(:explorer, RefetchLogsWithoutAddress, configuration) end)

    insert(:db_migration_status, migration_name: FillLogsOptimizedFields.migration_name(), status: "completed")

    :ok
  end

  test "restores the address and the first topic of the logs" do
    # more blocks than a single iteration takes
    node_logs = Map.new([10, 20, 30, 50, 60], &{&1, insert_logs(&1, nil)})
    # the logs of this block have an address, so a request of it fails the test
    insert_logs(40, insert(:address))

    stub_node(fn block_number -> %{result: Map.fetch!(node_logs, block_number)} end)

    assert run_migration() == :normal
    assert MigrationStatus.get_status(@migration_name) == "completed"

    Enum.each(node_logs, fn {block_number, logs} ->
      assert stored_logs(block_number) == Enum.map(logs, &{&1["logIndex"], &1["address"], hd(&1["topics"])})
    end)
  end

  test "leaves the logs of a block as they are when they don't match the logs from the node" do
    node_logs = Map.new([10, 20, 30, 40, 50, 60, 70], &{&1, insert_logs(&1, nil)})
    another_block_hash = to_string(block_hash())

    stub_node(fn
      10 -> %{error: %{code: 4444, message: "pruned history unavailable"}}
      20 -> %{result: []}
      30 -> %{result: Enum.take(node_logs[30], 1)}
      40 -> %{result: Enum.map(node_logs[40], &Map.put(&1, "blockHash", another_block_hash))}
      50 -> %{result: Enum.map(node_logs[50], &Map.put(&1, "logIndex", "0x1"))}
      60 -> %{result: Enum.map(node_logs[60], &Map.put(&1, "data", "0x01"))}
      70 -> %{result: node_logs[70]}
    end)

    assert {%RuntimeError{}, _stacktrace} = run_migration()
    assert MigrationStatus.get_status(@migration_name) == "started"
    assert damaged_blocks() == [10, 20, 30, 40, 50, 60]
  end

  test "leaves the blocks in the deferred import queue to its fetcher" do
    insert_logs(10, nil)
    logs = insert_logs(20, nil)

    now = DateTime.utc_now()
    DeferredImportQueue.enqueue(Repo, :logs, [10], %{inserted_at: now, updated_at: now})

    # a request of the queued block fails the test
    stub_node(fn 20 -> %{result: logs} end)

    assert run_migration() == :normal
    assert damaged_blocks() == [10]
  end

  test "repeats the request when the node is unavailable" do
    logs = insert_logs(10, nil)

    EthereumJSONRPC.Mox
    |> expect(:json_rpc, fn _requests, _options -> {:error, :econnrefused} end)
    |> expect(:json_rpc, fn [%{id: id}], _options -> {:ok, [%{id: id, jsonrpc: "2.0", result: logs}]} end)

    assert run_migration() == :normal
    assert damaged_blocks() == []
  end

  test "is restarted by the supervisor to try the blocks which are not restored again" do
    logs = insert_logs(10, nil)

    EthereumJSONRPC.Mox
    |> expect(:json_rpc, fn [%{id: id}], _options -> {:ok, [%{id: id, jsonrpc: "2.0", result: nil}]} end)
    |> expect(:json_rpc, fn [%{id: id}], _options -> {:ok, [%{id: id, jsonrpc: "2.0", result: logs}]} end)

    start_supervised!(RefetchLogsWithoutAddress)

    wait_for_results(fn -> Repo.get_by!(MigrationStatus, migration_name: @migration_name, status: "completed") end)

    assert damaged_blocks() == []
  end

  # Returns the logs as the node does
  defp insert_logs(block_number, address) do
    transaction = :transaction |> insert() |> with_block(insert(:block, number: block_number))

    Enum.map(0..1, fn index ->
      insert(:log,
        address: address,
        transaction: transaction,
        block: transaction.block,
        block_number: block_number,
        index: index,
        compressed_data: "0xab"
      )

      %{
        "address" => to_string(address_hash()),
        "blockHash" => to_string(transaction.block_hash),
        "blockNumber" => EthereumJSONRPC.integer_to_quantity(block_number),
        "data" => "0xAB",
        "logIndex" => EthereumJSONRPC.integer_to_quantity(index),
        "topics" => [to_string(transaction_hash())],
        "transactionHash" => to_string(transaction.hash),
        "transactionIndex" => EthereumJSONRPC.integer_to_quantity(transaction.index)
      }
    end)
  end

  defp stub_node(response) do
    stub(EthereumJSONRPC.Mox, :json_rpc, fn [request], _options ->
      %{id: id, method: "eth_getLogs", params: [%{fromBlock: block, toBlock: block}]} = request

      {:ok, [block |> EthereumJSONRPC.quantity_to_integer() |> response.() |> Map.merge(%{id: id, jsonrpc: "2.0"})]}
    end)
  end

  # Returns the reason the migration stops with
  defp run_migration do
    Process.flag(:trap_exit, true)
    {:ok, pid} = RefetchLogsWithoutAddress.start_link([])
    assert_receive {:EXIT, ^pid, reason}, 5_000

    reason
  end

  defp damaged_blocks do
    Repo.all(
      from(l in Log, where: is_nil(l.address_id), distinct: true, order_by: l.block_number, select: l.block_number)
    )
  end

  defp stored_logs(block_number) do
    Log
    |> where([l], l.block_number == ^block_number)
    |> order_by([l], asc: l.index)
    |> Repo.all()
    |> Log.prepare_optimized_fields()
    |> Enum.map(&{EthereumJSONRPC.integer_to_quantity(&1.index), to_string(&1.address_hash), to_string(&1.first_topic)})
  end
end
