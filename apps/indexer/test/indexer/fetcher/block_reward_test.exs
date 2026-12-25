# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.BlockRewardTest do
  # MUST be `async: false` so that {:shared, pid} is set for connection to allow CoinBalanceFetcher's self-send to have
  # connection allowed immediately.
  use EthereumJSONRPC.Case, async: false
  use Explorer.DataCase

  import EthereumJSONRPC, only: [integer_to_quantity: 1]
  import Mox

  alias Explorer.Chain
  alias Explorer.Chain.{Block, Hash, Wei}
  alias Indexer.BufferedTask
  alias Indexer.Fetcher.BlockReward

  @moduletag :capture_log

  # the ones of `Indexer.Fetcher.BlockReward`
  @no_reward_blocks_table :block_reward_fetcher_no_reward_blocks
  @max_no_reward_blocks 100_000

  # MUST use global mode because we aren't guaranteed to get `start_supervised`'s pid back fast enough to `allow` it to
  # use expectations and stubs from test's pid.
  setup :set_mox_global

  setup :verify_on_exit!

  setup do
    start_supervised!({Task.Supervisor, name: Indexer.TaskSupervisor})

    # Need to always mock to allow consensus switches to happen on demand and protect from them happening when we don't
    # want them to.
    %{
      json_rpc_named_arguments: [
        transport: EthereumJSONRPC.Mox,
        transport_options: [],
        # Which one does not matter, so pick one
        variant: EthereumJSONRPC.Nethermind
      ]
    }
  end

  describe "init/3" do
    test "without blocks" do
      assert [] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "with consensus block without reward" do
      %Block{number: block_number} = insert(:block, number: 1)

      assert [^block_number] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "with consensus block with reward" do
      block = insert(:block, number: 1)
      insert(:reward, address_hash: block.miner_hash, block_hash: block.hash)

      assert [] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "with non-consensus block" do
      insert(:block, consensus: false)

      assert [] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "skips blocks after the configured last block" do
      put_last_block(5)

      insert(:block, number: 4)
      insert(:block, number: 5)
      insert(:block, number: 6)

      assert [4, 5] = [] |> BlockReward.init(&[&1 | &2], nil) |> Enum.sort()
    end
  end

  describe "async_fetch/1" do
    setup %{json_rpc_named_arguments: json_rpc_named_arguments} = context do
      # Must be configured before the fetcher starts, as its initial stream already applies the limit.
      if context[:last_block], do: put_last_block(context[:last_block])

      BlockReward.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)

      block = insert(:block, number: 1)

      %{block: block}
    end

    test "with consensus block without reward", %{
      block: %Block{
        hash: block_hash,
        number: block_number,
        miner_hash: %Hash{bytes: miner_hash_bytes} = miner_hash,
        consensus: true
      }
    } do
      block_quantity = integer_to_quantity(block_number)

      trace_block_expectation(block_quantity, miner_hash, block_hash, block_number, "0x0")

      assert count(Chain.Block.Reward) == 0

      parent = self()

      pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:buffer, balance_fields, _front?}} ->
              GenServer.reply(from, :ok)
              send(parent, {:balance_fields, balance_fields})
          end
        end)

      Process.register(pid, Indexer.Fetcher.CoinBalance.Catchup)

      assert :ok = BlockReward.async_fetch([block_number], false)

      wait_for_tasks(BlockReward)

      assert count(Chain.Block.Reward) == 1
      assert_receive {:balance_fields, [{^miner_hash_bytes, ^block_number}]}, 500
    end

    @tag last_block: 0
    test "does not fetch rewards of blocks after the configured last block", %{
      block: %Block{number: block_number}
    } do
      parent = self()

      stub(EthereumJSONRPC.Mox, :json_rpc, fn _request, _options ->
        send(parent, :json_rpc_called)
        {:ok, []}
      end)

      assert :ok = BlockReward.async_fetch([block_number], false)

      wait_for_tasks(BlockReward)

      refute_receive :json_rpc_called, 500
      assert count(Chain.Block.Reward) == 0
    end

    test "with consensus block with reward", %{
      block: %Block{
        hash: block_hash,
        number: block_number,
        miner_hash: %Hash{bytes: miner_hash_bytes} = miner_hash,
        consensus: true
      }
    } do
      insert(:reward, block_hash: block_hash, address_hash: miner_hash)

      block_quantity = integer_to_quantity(block_number)

      trace_block_expectation(block_quantity, miner_hash, block_hash, block_number, "0x0")

      parent = self()

      pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:buffer, balance_fields, _front?}} ->
              GenServer.reply(from, :ok)
              send(parent, {:balance_fields, balance_fields})
          end
        end)

      Process.register(pid, Indexer.Fetcher.CoinBalance.Catchup)

      assert :ok = BlockReward.async_fetch([block_number], false)

      wait_for_tasks(BlockReward)

      assert count(Chain.Block.Reward) == 1
      assert_receive {:balance_fields, [{^miner_hash_bytes, ^block_number}]}, 500
    end

    test "with consensus block does not import if fetch beneficiaries returns a different block hash for block number",
         %{
           block: %Block{hash: block_hash, number: block_number, consensus: true, miner_hash: miner_hash}
         } do
      block_quantity = integer_to_quantity(block_number)
      new_block_hash = block_hash()

      refute block_hash == new_block_hash

      trace_block_expectation(block_quantity, miner_hash, new_block_hash, block_number, "0x0")

      assert :ok = BlockReward.async_fetch([block_number], false)

      wait_for_tasks(BlockReward)

      assert count(Chain.Block.Reward) == 0
    end
  end

  describe "run/2" do
    setup do
      block = insert(:block, number: 1)

      %{block: block}
    end

    test "with consensus block without reward", %{
      block: %Block{
        hash: block_hash,
        number: block_number,
        miner_hash: %Hash{bytes: miner_hash_bytes} = miner_hash,
        consensus: true
      },
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      block_quantity = integer_to_quantity(block_number)

      trace_block_expectation(block_quantity, miner_hash, block_hash, block_number, "0x0")

      assert count(Chain.Block.Reward) == 0
      assert count(Chain.Address.CoinBalance) == 0

      parent = self()

      pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:buffer, balance_fields, _front?}} ->
              GenServer.reply(from, :ok)
              send(parent, {:balance_fields, balance_fields})
          end
        end)

      Process.register(pid, Indexer.Fetcher.CoinBalance.Catchup)

      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)

      assert count(Chain.Block.Reward) == 1
      assert count(Chain.Address.CoinBalance) == 1
      assert_receive {:balance_fields, [{^miner_hash_bytes, ^block_number}]}, 500
    end

    test "remembers a block, for which the node returns no rewards, so that init/3 skips it", %{
      block: %Block{number: block_number},
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      # creates the table of blocks without rewards, as the fetcher's supervisor does
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "trace_block"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: []}]}
      end)

      assert [^block_number] = BlockReward.init([], &[&1 | &2], nil)

      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)

      assert count(Chain.Block.Reward) == 0
      assert [] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "does not remember a block, for which the node returns an error", %{
      block: %Block{number: block_number},
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "trace_block"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", error: %{code: -32000, message: "unavailable"}}]}
      end)

      assert {:retry, [^block_number]} = BlockReward.run([block_number], json_rpc_named_arguments)

      assert [^block_number] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "does not remember a block, for which the node returns no response", %{
      block: %Block{number: block_number},
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{method: "trace_block"}], _options -> {:ok, []} end)

      assert {:retry, [^block_number]} = BlockReward.run([block_number], json_rpc_named_arguments)

      assert [^block_number] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "remembers the genesis block, for which no request is sent", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      insert(:block, number: 0)

      stub(EthereumJSONRPC.Mox, :json_rpc, fn [], _options -> {:ok, []} end)

      assert :ok = BlockReward.run([0], json_rpc_named_arguments)

      assert [1] = BlockReward.init([], &[&1 | &2], nil)
    end

    test "makes room in the full table of blocks without rewards by dropping the ones due for a recheck", %{
      block: %Block{number: block_number},
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      fill_no_reward_blocks_table(System.monotonic_time(:millisecond) - 1)

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "trace_block"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: []}]}
      end)

      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)

      assert [] = BlockReward.init([], &[&1 | &2], nil)
      assert no_reward_blocks_count() == 1
    end

    test "does not scan the full table of blocks without rewards again until the next cleanup time", %{
      block: %Block{number: block_number},
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      now = System.monotonic_time(:millisecond)
      fill_no_reward_blocks_table(now - 1)
      :ets.insert(@no_reward_blocks_table, {:next_cleanup_at, now + :timer.minutes(1)})

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "trace_block"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: []}]}
      end)

      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)

      # the rows due for a recheck are still there, so there is no room for the block
      refute :ets.member(@no_reward_blocks_table, block_number)
      assert no_reward_blocks_count() == @max_no_reward_blocks
    end

    test "keeps the full table of blocks without rewards bounded, but refreshes the blocks it has", %{
      block: %Block{number: block_number},
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      recheck_at = System.monotonic_time(:millisecond) + :timer.minutes(1)
      fill_no_reward_blocks_table(recheck_at)

      %Block{number: known_block_number} = insert(:block, number: @max_no_reward_blocks + 1_000)
      assert [{^known_block_number, ^recheck_at}] = :ets.lookup(@no_reward_blocks_table, known_block_number)

      expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options ->
        {:ok, Enum.map(requests, fn %{id: id, method: "trace_block"} -> %{id: id, jsonrpc: "2.0", result: []} end)}
      end)

      assert :ok = BlockReward.run([block_number, known_block_number], json_rpc_named_arguments)

      # the new block does not fit, the known one gets a later recheck time
      refute :ets.member(@no_reward_blocks_table, block_number)
      assert no_reward_blocks_count() == @max_no_reward_blocks
      assert [{^known_block_number, refreshed_at}] = :ets.lookup(@no_reward_blocks_table, known_block_number)
      assert refreshed_at > recheck_at
    end

    test "does not exceed the capacity of the table of blocks without rewards when tasks run concurrently", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      free_rows = 5

      fill_no_reward_blocks_table(
        System.monotonic_time(:millisecond) + :timer.minutes(1),
        @max_no_reward_blocks - free_rows
      )

      block_numbers = Enum.map(2..41, fn number -> insert(:block, number: number).number end)

      stub(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options ->
        {:ok, Enum.map(requests, fn %{id: id, method: "trace_block"} -> %{id: id, jsonrpc: "2.0", result: []} end)}
      end)

      block_numbers
      |> Task.async_stream(&BlockReward.run([&1], json_rpc_named_arguments), max_concurrency: 40)
      |> Enum.each(fn result -> assert {:ok, :ok} = result end)

      assert no_reward_blocks_count() == @max_no_reward_blocks
      assert [{:count, @max_no_reward_blocks}] = :ets.lookup(@no_reward_blocks_table, :count)
      assert Enum.count(block_numbers, &:ets.member(@no_reward_blocks_table, &1)) == free_rows
    end

    test "puts off the next passes when blocks without rewards do not fit into the table", %{
      block: %Block{number: block_number},
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      BlockReward.child_spec([[json_rpc_named_arguments: json_rpc_named_arguments], []])

      fill_no_reward_blocks_table(System.monotonic_time(:millisecond) + :timer.hours(1))

      expect(EthereumJSONRPC.Mox, :json_rpc, 2, fn [%{id: id, method: "trace_block"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: []}]}
      end)

      # the block does not fit, so the next pass is put off
      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)
      assert [] = BlockReward.init([], &[&1 | &2], nil)
      assert [{:init_backoff, min_backoff, _put_off_until, false}] = :ets.lookup(@no_reward_blocks_table, :init_backoff)
      assert [] = BlockReward.init([], &[&1 | &2], nil)

      # the pass is made when the backoff is over
      end_init_backoff()
      assert [^block_number] = BlockReward.init([], &[&1 | &2], nil)

      # the block does not fit again, so the next pass is put off for twice as long
      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)
      assert [] = BlockReward.init([], &[&1 | &2], nil)
      double_backoff = min_backoff * 2

      assert [{:init_backoff, ^double_backoff, _put_off_until, false}] =
               :ets.lookup(@no_reward_blocks_table, :init_backoff)

      # a pass that does not overflow the table ends the backoff
      end_init_backoff()
      assert [^block_number] = BlockReward.init([], &[&1 | &2], nil)
      assert [^block_number] = BlockReward.init([], &[&1 | &2], nil)
      assert [] = :ets.lookup(@no_reward_blocks_table, :init_backoff)
    end

    test "with consensus block without reward with new address adds rewards for all addresses", %{
      block: %Block{
        hash: block_hash,
        number: block_number,
        miner_hash: %Hash{bytes: miner_hash_bytes} = miner_hash,
        consensus: true
      },
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      block_quantity = integer_to_quantity(block_number)
      %Hash{bytes: new_address_hash_bytes} = new_address_hash = address_hash()

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [
                                                  %{
                                                    id: id,
                                                    jsonrpc: "2.0",
                                                    method: "trace_block",
                                                    params: [^block_quantity]
                                                  }
                                                ],
                                                _ ->
        {
          :ok,
          [
            %{
              id: id,
              jsonrpc: "2.0",
              result: [
                %{
                  "action" => %{
                    "author" => to_string(miner_hash),
                    "rewardType" => "external",
                    "value" => "0x1"
                  },
                  # ... but, switches to non-consensus by the time `trace_block` is called
                  "blockHash" => to_string(block_hash),
                  "blockNumber" => block_number,
                  "result" => nil,
                  "subtraces" => 0,
                  "traceAddress" => [],
                  "transactionHash" => nil,
                  "transactionPosition" => nil,
                  "type" => "reward"
                },
                %{
                  "action" => %{
                    "author" => to_string(new_address_hash),
                    "rewardType" => "external",
                    "value" => "0x2"
                  },
                  "blockHash" => to_string(block_hash),
                  "blockNumber" => block_number,
                  "result" => nil,
                  "subtraces" => 0,
                  "traceAddress" => [],
                  "transactionHash" => nil,
                  "transactionPosition" => nil,
                  "type" => "reward"
                }
              ]
            }
          ]
        }
      end)

      assert count(Chain.Block.Reward) == 0
      assert count(Chain.Address.CoinBalance) == 0

      parent = self()

      pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:buffer, balance_fields, _front?}} ->
              GenServer.reply(from, :ok)
              send(parent, {:balance_fields, balance_fields})
          end
        end)

      Process.register(pid, Indexer.Fetcher.CoinBalance.Catchup)

      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)

      assert count(Chain.Block.Reward) == 2
      assert count(Chain.Address.CoinBalance) == 2

      assert_receive {:balance_fields, balance_fields}, 500
      assert {miner_hash_bytes, block_number} in balance_fields
      assert {new_address_hash_bytes, block_number} in balance_fields
    end

    test "with consensus block with reward", %{
      block: %Block{
        hash: block_hash,
        number: block_number,
        miner_hash: %Hash{bytes: miner_hash_bytes} = miner_hash,
        consensus: true
      },
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      insert(:reward, block_hash: block_hash, address_hash: miner_hash, reward: 0)
      insert(:unfetched_balance, address_hash: miner_hash, block_number: block_number)

      block_quantity = integer_to_quantity(block_number)

      trace_block_expectation(block_quantity, miner_hash, block_hash, block_number, "0x1")

      assert count(Chain.Block.Reward) == 1
      assert count(Chain.Address.CoinBalance) == 1

      value = Decimal.new(0)

      assert [%Chain.Block.Reward{reward: %Wei{value: ^value}}] = Repo.all(Chain.Block.Reward)

      parent = self()

      pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:buffer, balance_fields, _front?}} ->
              GenServer.reply(from, :ok)
              send(parent, {:balance_fields, balance_fields})
          end
        end)

      Process.register(pid, Indexer.Fetcher.CoinBalance.Catchup)

      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)

      assert count(Chain.Block.Reward) == 1
      assert count(Chain.Address.CoinBalance) == 1

      value = Decimal.new(1)

      assert [%Chain.Block.Reward{reward: %Wei{value: ^value}}] = Repo.all(Chain.Block.Reward)
      assert_receive {:balance_fields, [{^miner_hash_bytes, ^block_number}]}, 500
    end

    test "with consensus block does not import if fetch beneficiaries returns a different block hash for block number",
         %{
           block: %Block{hash: block_hash, number: block_number, consensus: true, miner_hash: miner_hash},
           json_rpc_named_arguments: json_rpc_named_arguments
         } do
      block_quantity = integer_to_quantity(block_number)
      new_block_hash = block_hash()

      refute block_hash == new_block_hash

      trace_block_expectation(block_quantity, miner_hash, new_block_hash, block_number, "0x0")

      assert :ok = BlockReward.run([block_number], json_rpc_named_arguments)

      assert count(Chain.Block.Reward) == 0
      assert count(Chain.Address.CoinBalance) == 0
    end

    test "with mix of beneficiaries_params and errors, imports beneficiaries_params and retries errors", %{
      block: %Block{
        hash: block_hash,
        number: block_number,
        miner_hash: %Hash{bytes: miner_hash_bytes} = miner_hash,
        consensus: true
      },
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      block_quantity = integer_to_quantity(block_number)
      %Block{number: error_block_number} = insert(:block, number: 2)

      error_block_quantity = integer_to_quantity(error_block_number)

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [_, _] = requests, _ ->
        {
          :ok,
          Enum.map(requests, fn
            %{
              id: id,
              jsonrpc: "2.0",
              method: "trace_block",
              params: [^block_quantity]
            } ->
              %{
                id: id,
                jsonrpc: "2.0",
                result: [
                  %{
                    "action" => %{
                      "author" => to_string(miner_hash),
                      "rewardType" => "external",
                      "value" => "0x1"
                    },
                    # ... but, switches to non-consensus by the time `trace_block` is called
                    "blockHash" => to_string(block_hash),
                    "blockNumber" => block_number,
                    "result" => nil,
                    "subtraces" => 0,
                    "traceAddress" => [],
                    "transactionHash" => nil,
                    "transactionPosition" => nil,
                    "type" => "reward"
                  }
                ]
              }

            %{id: id, jsonrpc: "2.0", method: "trace_block", params: [^error_block_quantity]} ->
              %{id: id, jsonrpc: "2.0", result: nil}
          end)
        }
      end)

      assert count(Chain.Block.Reward) == 0
      assert count(Chain.Address.CoinBalance) == 0

      parent = self()

      pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:buffer, balance_fields, _front?}} ->
              GenServer.reply(from, :ok)
              send(parent, {:balance_fields, balance_fields})
          end
        end)

      Process.register(pid, Indexer.Fetcher.CoinBalance.Catchup)

      assert {:retry, [^error_block_number]} =
               BlockReward.run([block_number, error_block_number], json_rpc_named_arguments)

      assert count(Chain.Block.Reward) == 1
      assert count(Chain.Address.CoinBalance) == 1

      assert_receive {:balance_fields, balance_fields}, 500
      assert {miner_hash_bytes, block_number} in balance_fields
    end
  end

  # Fills the table with blocks other than the ones the tests insert.
  defp fill_no_reward_blocks_table(recheck_at, count \\ @max_no_reward_blocks) do
    :ets.insert(@no_reward_blocks_table, Enum.map(1_001..(count + 1_000), &{&1, recheck_at}))
    :ets.insert(@no_reward_blocks_table, {:count, count})
  end

  defp end_init_backoff do
    [{key, interval, _put_off_until, pass_made?}] = :ets.lookup(@no_reward_blocks_table, :init_backoff)
    :ets.insert(@no_reward_blocks_table, {key, interval, System.monotonic_time(:millisecond) - 1, pass_made?})
  end

  defp no_reward_blocks_count do
    :ets.select_count(@no_reward_blocks_table, [{{:"$1", :_}, [{:is_integer, :"$1"}], [true]}])
  end

  defp put_last_block(last_block) do
    config = Application.get_env(:indexer, BlockReward, [])
    Application.put_env(:indexer, BlockReward, Keyword.put(config, :last_block, last_block))

    on_exit(fn -> Application.put_env(:indexer, BlockReward, config) end)
  end

  defp count(schema) do
    Repo.one!(select(schema, fragment("COUNT(*)")))
  end

  defp wait_for_tasks(buffered_task) do
    wait_until(:timer.seconds(10), fn ->
      counts = BufferedTask.debug_count(buffered_task, false)
      counts.buffer == 0 and counts.tasks == 0
    end)
  end

  defp wait_until(timeout, producer) do
    parent = self()
    ref = make_ref()

    spawn(fn -> do_wait_until(parent, ref, producer) end)

    receive do
      {^ref, :ok} -> :ok
    after
      timeout -> :ok
    end
  end

  defp do_wait_until(parent, ref, producer) do
    if producer.() do
      send(parent, {ref, :ok})
    else
      :timer.sleep(100)
      do_wait_until(parent, ref, producer)
    end
  end

  defp trace_block_expectation(block_quantity, miner_hash, block_hash, block_number, value) do
    expect(EthereumJSONRPC.Mox, :json_rpc, fn [
                                                %{
                                                  id: id,
                                                  jsonrpc: "2.0",
                                                  method: "trace_block",
                                                  params: [^block_quantity]
                                                }
                                              ],
                                              _ ->
      {
        :ok,
        [
          %{
            id: id,
            jsonrpc: "2.0",
            result: [
              %{
                "action" => %{
                  "author" => to_string(miner_hash),
                  "rewardType" => "external",
                  "value" => value
                },
                # ... but, switches to non-consensus by the time `trace_block` is called
                "blockHash" => to_string(block_hash),
                "blockNumber" => block_number,
                "result" => nil,
                "subtraces" => 0,
                "traceAddress" => [],
                "transactionHash" => nil,
                "transactionPosition" => nil,
                "type" => "reward"
              }
            ]
          }
        ]
      }
    end)
  end
end
