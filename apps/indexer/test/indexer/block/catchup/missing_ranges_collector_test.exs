# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Block.Catchup.MissingRangesCollectorTest do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Utility.{MassiveBlock, MissingBlockRange}
  alias Indexer.Block.Catchup.MissingRangesCollector

  setup :set_mox_global

  describe "default_init" do
    setup do
      initial_env = Application.get_all_env(:indexer)
      on_exit(fn -> Application.put_all_env([{:indexer, initial_env}]) end)
    end

    test "empty envs" do
      stub(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_getBlockByNumber", params: ["latest", false]}],
                                              _options ->
        block_response(id, 1_000_000)
      end)

      insert(:block, number: 1_000_000)
      insert(:block, number: 500_123)
      MissingRangesCollector.start_link([])
      Process.sleep(1500)

      assert [999_999..999_900//-1] = batch = MissingBlockRange.get_latest_batch(100)
      MissingBlockRange.clear_batch(batch)
      assert [999_899..999_800//-1] = batch = MissingBlockRange.get_latest_batch(100)
      MissingBlockRange.clear_batch(batch)
      assert [999_799..999_700//-1] = batch = MissingBlockRange.get_latest_batch(100)
      MissingBlockRange.clear_batch(batch)

      # the backward scanning has reached the first block, so everything below the forward boundary is accounted for
      assert MissingRangesCollector.settled_block_number() in 999_999..1_000_000

      assert {first_scanned_block_number, settled_block_number} = MissingRangesCollector.settled_block_range()
      assert first_scanned_block_number == Application.get_env(:indexer, :first_block)
      assert settled_block_number in 999_999..1_000_000

      stub(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_getBlockByNumber", params: ["latest", false]}],
                                              _options ->
        block_response(id, 1_000_200)
      end)

      insert(:block, number: 1_000_200)
      Process.sleep(1000)

      assert [1_000_199..1_000_100//-1] = batch = MissingBlockRange.get_latest_batch(100)
      MissingBlockRange.clear_batch(batch)
      assert [1_000_099..1_000_001//-1, 999_699..999_699//-1] = batch = MissingBlockRange.get_latest_batch(100)
      MissingBlockRange.clear_batch(batch)
      assert [999_698..999_599//-1] = MissingBlockRange.get_latest_batch(100)

      assert MissingRangesCollector.settled_block_number() in 1_000_199..1_000_200
    end
  end

  describe "settled_block_number/0" do
    test "returns nil when the collector is not running" do
      assert MissingRangesCollector.settled_block_number() == nil
      assert MissingRangesCollector.settled_block_range() == nil
    end
  end

  describe "ranges_init" do
    setup do
      initial_env = Application.get_all_env(:indexer)
      on_exit(fn -> Application.put_all_env([{:indexer, initial_env}]) end)
    end

    test "infinite range" do
      stub(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_getBlockByNumber", params: ["latest", false]}],
                                              _options ->
        block_response(id, 200)
      end)

      Application.put_env(:indexer, :block_ranges, "1..5,3..5,2qw1..12,10..11a,,asd..qwe,10..latest")

      insert(:block, number: 200)

      MissingRangesCollector.start_link([])
      Process.sleep(500)

      assert [199..100//-1] = batch = MissingBlockRange.get_latest_batch(100)
      MissingBlockRange.clear_batch(batch)
      assert [99..10//-1, 5..1//-1] = MissingBlockRange.get_latest_batch(100)
    end

    test "finite range" do
      Application.put_env(:indexer, :block_ranges, "10..20,5..15,18..25,35..40,30..50,150..200")

      insert(:block, number: 200_000)

      MissingRangesCollector.start_link([])
      Process.sleep(500)

      assert [200..150//-1, 50..30//-1, 25..5//-1] = batch = MissingBlockRange.get_latest_batch(100)
      MissingBlockRange.clear_batch(batch)
      assert [] = MissingBlockRange.get_latest_batch()
    end

    test "finite range with existing blocks" do
      Application.put_env(:indexer, :block_ranges, "10..20,5..15,18..25,35..40,30..50,150..200")

      insert(:block, number: 200_000)
      insert(:block, number: 175)
      insert(:block, number: 33)

      MissingRangesCollector.start_link([])
      Process.sleep(500)

      assert [200..176//-1, 174..150//-1, 50..34//-1, 32..30//-1, 25..5//-1] =
               batch = MissingBlockRange.get_latest_batch(91)

      MissingBlockRange.clear_batch(batch)
      assert [] = MissingBlockRange.get_latest_batch()
    end

    test "deletes massive blocks out of the finite ranges" do
      Application.put_env(:indexer, :block_ranges, "10..20,30..50")

      insert(:block, number: 200_000)

      Enum.each([9, 10, 15, 20, 21, 29, 40, 51], &insert(:massive_block, number: &1))

      MissingRangesCollector.start_link([])
      Process.sleep(500)

      assert [10, 15, 20, 40] == massive_block_numbers()
    end

    test "deletes massive blocks out of the ranges with the trailing latest range" do
      stub(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_getBlockByNumber", params: ["latest", false]}],
                                              _options ->
        block_response(id, 300)
      end)

      Application.put_env(:indexer, :block_ranges, "10..20,100..latest")

      insert(:block, number: 300)

      Enum.each([9, 10, 20, 21, 99, 100, 150, 1000], &insert(:massive_block, number: &1))

      MissingRangesCollector.start_link([])
      Process.sleep(500)

      assert [10, 20, 100, 150, 1000] == massive_block_numbers()
    end
  end

  test "parse_block_ranges/1" do
    assert MissingRangesCollector.parse_block_ranges("1..5,3..5,2qw1..12,10..11a,,asd..qwe,10..latest") ==
             {:infinite_ranges, [1..5], 9}

    assert MissingRangesCollector.parse_block_ranges("latest..123,,fvdskvjglav!@#$%^&,2..1") == :no_ranges

    assert MissingRangesCollector.parse_block_ranges("10..20,5..15,18..25,35..40,30..50,100..latest,150..200") ==
             {:infinite_ranges, [5..25, 30..50], 99}

    assert MissingRangesCollector.parse_block_ranges("10..20,5..15,18..25,35..40,30..50,150..200") ==
             {:finite_ranges, [5..25, 30..50, 150..200]}
  end

  defp massive_block_numbers do
    MassiveBlock
    |> Repo.all()
    |> Enum.map(& &1.number)
    |> Enum.sort()
  end

  defp block_response(id, block_number) do
    {:ok,
     [
       %{
         id: id,
         result: %{
           "difficulty" => "0x0",
           "gasLimit" => "0x0",
           "gasUsed" => "0x0",
           "hash" => "0x29c850324e357f3c0c836d79860c5af55f7b651e5d7ee253c1af1b14908af49c",
           "extraData" => "0x0",
           "logsBloom" => "0x0",
           "miner" => "0x0",
           "number" => block_number,
           "parentHash" => "0x0",
           "receiptsRoot" => "0x0",
           "size" => "0x0",
           "sha3Uncles" => "0x0",
           "stateRoot" => "0x0",
           "timestamp" => "0x0",
           "totalDifficulty" => "0x0",
           "transactions" => [],
           "transactionsRoot" => "0x0",
           "uncles" => []
         }
       }
     ]}
  end
end
