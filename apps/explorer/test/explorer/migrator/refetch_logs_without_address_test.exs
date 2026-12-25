# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.RefetchLogsWithoutAddressTest do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.Log
  alias Explorer.Migrator.{FillLogsOptimizedFields, MigrationStatus, RefetchLogsWithoutAddress}

  @moduletag capture_log: true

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

    run_migration()

    Enum.each(node_logs, fn {block_number, logs} ->
      assert stored_logs(block_number) == Enum.map(logs, &{&1["logIndex"], &1["address"], hd(&1["topics"])})
    end)
  end

  test "leaves the logs of a block as they are when the node doesn't return all of them" do
    node_logs = Map.new([10, 20, 30, 40, 50], &{&1, insert_logs(&1, nil)})
    another_block_hash = to_string(block_hash())

    stub_node(fn
      10 -> %{error: %{code: 4444, message: "pruned history unavailable"}}
      20 -> %{result: []}
      30 -> %{result: Enum.take(node_logs[30], 1)}
      40 -> %{result: Enum.map(node_logs[40], &Map.put(&1, "blockHash", another_block_hash))}
      50 -> %{result: node_logs[50]}
    end)

    run_migration()

    assert damaged_blocks() == [10, 20, 30, 40]
  end

  test "repeats the request when the node is unavailable" do
    logs = insert_logs(10, nil)

    EthereumJSONRPC.Mox
    |> expect(:json_rpc, fn _requests, _options -> {:error, :econnrefused} end)
    |> expect(:json_rpc, fn [%{id: id}], _options -> {:ok, [%{id: id, jsonrpc: "2.0", result: logs}]} end)

    run_migration()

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
        index: index
      )

      %{
        "address" => to_string(address_hash()),
        "blockHash" => to_string(transaction.block_hash),
        "blockNumber" => EthereumJSONRPC.integer_to_quantity(block_number),
        "data" => "0x01",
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

  defp run_migration do
    {:ok, pid} = RefetchLogsWithoutAddress.start_link([])
    ref = Process.monitor(pid)

    # `:noproc` if the migration stops before the monitor is set up
    assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc], 5_000
    assert MigrationStatus.get_status(RefetchLogsWithoutAddress.migration_name()) == "completed"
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
