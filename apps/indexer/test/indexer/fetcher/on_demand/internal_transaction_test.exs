# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.OnDemand.InternalTransactionTest do
  use EthereumJSONRPC.Case, async: false
  use Explorer.DataCase

  import ExUnit.CaptureLog
  import Mox

  alias Explorer.Chain.InternalTransaction
  alias Explorer.PagingOptions
  alias Indexer.Fetcher.OnDemand.InternalTransaction, as: InternalTransactionOnDemand

  setup :set_mox_global

  setup :verify_on_exit!

  setup do
    snapshot_env_restore()

    %{json_rpc_named_arguments: json_rpc_named_arguments} = EthereumJSONRPC.Case.Geth.Mox.setup()
    Application.put_env(:explorer, :json_rpc_named_arguments, json_rpc_named_arguments)
  end

  test "returns empty results when internal transactions fetcher is disabled" do
    Application.put_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction, disabled?: true)

    transaction = :transaction |> insert() |> with_block()
    block = transaction.block
    address = insert(:address)
    opts = [paging_options: %PagingOptions{page_size: 5}]

    assert {:ok, []} = InternalTransactionOnDemand.fetch_latest(opts)
    assert [] = InternalTransactionOnDemand.fetch_by_transaction(transaction, opts)
    assert [] = InternalTransactionOnDemand.fetch_by_block(block, opts)
    assert {:ok, []} = InternalTransactionOnDemand.fetch_by_address(address.hash, opts)
  end

  test "should_fetch?/2 returns false when internal transactions fetcher is disabled" do
    Application.put_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction, disabled?: true)

    address = insert(:address)
    id_to_hash = insert(:address_id_to_address_hash, address: address)

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 1,
      count_tos: 1,
      count_froms: 1
    )

    refute InternalTransactionOnDemand.should_fetch?([], 10)
  end

  describe "should_fetch?/3" do
    setup do
      id_to_hash = insert(:address_id_to_address_hash, address: insert(:address))

      insert(:deleted_internal_transactions_address_placeholder,
        address_id: id_to_hash.address_id,
        block_number: 1,
        count_tos: 1,
        count_froms: 1
      )

      :ok
    end

    test "does not fetch internal transactions without zero-value calls when they are stored" do
      put_storage_disabled(false)

      assert InternalTransactionOnDemand.should_fetch?([], 10, true)
      refute InternalTransactionOnDemand.should_fetch?([], 10, false)
    end

    test "fetches internal transactions without zero-value calls when the storage is disabled" do
      put_storage_disabled(true)

      assert InternalTransactionOnDemand.should_fetch?([], 10, true)
      assert InternalTransactionOnDemand.should_fetch?([], 10, false)
    end
  end

  test "fetch_by_transaction/2 rejects zero-value calls when include_zero_value is false" do
    transaction = :transaction |> insert() |> with_block()

    mock_transaction_trace_with_zero_value_call(2)

    assert [%InternalTransaction{index: 1}, %InternalTransaction{index: 2}] =
             InternalTransactionOnDemand.fetch_by_transaction(transaction)

    assert [%InternalTransaction{index: 2}] =
             InternalTransactionOnDemand.fetch_by_transaction(transaction, include_zero_value: false)
  end

  test "etherscan_fetch_by_transaction/2 orders internal transactions and rejects zero-value calls by default" do
    transaction = :transaction |> insert() |> with_block()

    mock_transaction_trace_with_zero_value_call(2)

    assert [%{index: 2}] = InternalTransactionOnDemand.etherscan_fetch_by_transaction(transaction, %{})

    assert [%{index: 2}, %{index: 1}] =
             InternalTransactionOnDemand.etherscan_fetch_by_transaction(transaction, %{include_zero_value: true})
  end

  test "etherscan_fetch_by_address/2 returns the requested page" do
    address = insert(:address)
    address_hash_str = to_string(address.hash)
    id_to_hash = insert(:address_id_to_address_hash, address: address)

    for block_number <- 1..3 do
      insert(:block, number: block_number)

      insert(:deleted_internal_transactions_address_placeholder,
        address_id: id_to_hash.address_id,
        block_number: block_number,
        count_tos: block_number,
        count_froms: 0
      )
    end

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [%{id: id_1, params: ["0x3", _]}, %{id: id_2, params: ["0x2", _]}], _ ->
        {:ok,
         [
           %{id: id_1, result: block_traces_with_calls_to(address_hash_str, 3, 3)},
           %{id: id_2, result: block_traces_with_calls_to(address_hash_str, 2, 2)}
         ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: true
    )

    # the first page holds the internal transactions of transactions 2 and 1 of block 3
    assert {:ok, [%{block_number: 3, transaction_index: 0}, %{block_number: 2, transaction_index: 1}]} =
             InternalTransactionOnDemand.etherscan_fetch_by_address(address.hash, %{
               filter_by: "to",
               page_size: 2,
               page_number: 2
             })
  end

  describe "fetch_by_address/2" do
    setup do
      address = insert(:address)
      %{address_id: address_id} = insert(:address_id_to_address_hash, address: address)

      %{address: address, address_hash_str: to_string(address.hash), address_id: address_id}
    end

    test "goes on past the block of the paging key", %{
      address: address,
      address_hash_str: address_hash_str,
      address_id: address_id
    } do
      insert_to_placeholders(address_id, %{3 => 3, 2 => 2})

      mock_block_traces(2, %{
        "0x3" => block_traces_with_calls_to(address_hash_str, 3, 3),
        "0x2" => block_traces_with_calls_to(address_hash_str, 2, 2)
      })

      # the previous page ended in the middle of block 3
      assert {:ok, [%{block_number: 3, transaction_index: 0}, %{block_number: 2, transaction_index: 1}]} =
               InternalTransactionOnDemand.fetch_by_address(address.hash,
                 direction: :to,
                 paging_options: %PagingOptions{key: {3, 1, 1}, page_size: 2}
               )
    end

    test "doesn't trace the block of the paging key that leaves it out", %{
      address: address,
      address_hash_str: address_hash_str,
      address_id: address_id
    } do
      insert_to_placeholders(address_id, %{3 => 1, 2 => 1})

      # the previous page went on with block 2
      mock_block_traces(1, %{"0x2" => block_traces_with_calls_to(address_hash_str, 2, 1)})

      assert {:ok, [%{block_number: 2}]} =
               InternalTransactionOnDemand.fetch_by_address(address.hash,
                 direction: :to,
                 paging_options: %PagingOptions{key: {3, 0, 0}, page_size: 1}
               )
    end

    test "goes on past the blocks without matching internal transactions", %{
      address: address,
      address_hash_str: address_hash_str,
      address_id: address_id
    } do
      insert_to_placeholders(address_id, %{4 => 2, 3 => 2, 2 => 2})

      mock_block_traces(3, %{
        # outdated placeholders, e.g. of a reorged block
        "0x4" => block_traces_with_calls_to(to_string(insert(:address).hash), 4, 2),
        "0x3" => block_traces_with_calls_to(address_hash_str, 3, 2, "0x0"),
        "0x2" => block_traces_with_calls_to(address_hash_str, 2, 2)
      })

      assert {:ok, [%{block_number: 2, transaction_index: 1}, %{block_number: 2, transaction_index: 0}]} =
               InternalTransactionOnDemand.fetch_by_address(address.hash,
                 direction: :to,
                 include_zero_value: false,
                 paging_options: %PagingOptions{page_size: 2}
               )
    end

    test "fetches a range of a single block", %{
      address: address,
      address_hash_str: address_hash_str,
      address_id: address_id
    } do
      insert_to_placeholders(address_id, %{2 => 1})

      mock_block_traces(1, %{"0x2" => block_traces_with_calls_to(address_hash_str, 2, 1)})

      assert {:ok, [%{block_number: 2}]} =
               InternalTransactionOnDemand.fetch_by_address(address.hash,
                 direction: :to,
                 from_block: 2,
                 to_block: 2,
                 paging_options: %PagingOptions{page_size: 2}
               )
    end

    test "reports the block to go on with when the rounds are over", %{
      address: address,
      address_hash_str: address_hash_str,
      address_id: address_id
    } do
      insert_to_placeholders(address_id, Map.new(1..6, &{&1, 1}))

      # the newer blocks have zero-value calls only, so each round traces one of them and finds nothing
      mock_block_traces(
        5,
        Map.new(2..6, &{"0x#{Integer.to_string(&1, 16)}", block_traces_with_calls_to(address_hash_str, &1, 1, "0x0")})
      )

      assert {:incomplete, [], 1} =
               InternalTransactionOnDemand.fetch_by_address(address.hash,
                 direction: :to,
                 include_zero_value: false,
                 paging_options: %PagingOptions{page_size: 1}
               )
    end

    test "keeps the internal transactions traced before a block that fails to be traced", %{
      address: address,
      address_hash_str: address_hash_str,
      address_id: address_id
    } do
      Application.put_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction, blocks_batch_size: 1)

      insert_to_placeholders(address_id, %{3 => 1, 2 => 1, 1 => 1})

      expect(EthereumJSONRPC.Mox, :json_rpc, 3, fn [%{id: id, params: ["0x" <> block_number_str, _]}], _ ->
        case String.to_integer(block_number_str, 16) do
          2 ->
            {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}

          block_number ->
            {:ok, [%{id: id, result: block_traces_with_calls_to(address_hash_str, block_number, 1)}]}
        end
      end)

      put_block_traceable_geth_config()

      # block 1 is traced, but it is left out with the failed block 2, not to leave a gap, and the caller can retry
      # with block 2
      assert {:failed, [%InternalTransaction{block_number: 3}], 2} =
               InternalTransactionOnDemand.fetch_by_address(address.hash,
                 direction: :to,
                 paging_options: %PagingOptions{page_size: 3}
               )
    end

    test "keeps the internal transactions traced before a block that fails to be traced (block_traceable?: false)",
         %{
           address: address,
           address_hash_str: address_hash_str,
           address_id: address_id
         } do
      Application.put_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction, transactions_batch_size: 1)

      block_numbers_by_transaction_hash =
        Map.new([3, 2, 1], fn block_number ->
          insert(:deleted_internal_transactions_address_placeholder,
            address_id: address_id,
            block_number: block_number,
            count_tos: 1,
            count_froms: 0
          )

          transaction = :transaction |> insert() |> with_block(insert(:block, number: block_number))
          {to_string(transaction.hash), block_number}
        end)

      expect(EthereumJSONRPC.Mox, :json_rpc, 3, fn [%{id: id, params: [transaction_hash_str, _]}], _ ->
        case Map.fetch!(block_numbers_by_transaction_hash, transaction_hash_str) do
          2 ->
            {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}

          block_number ->
            [%{"result" => trace}] = block_traces_with_calls_to(address_hash_str, block_number, 1)
            {:ok, [%{id: id, result: trace}]}
        end
      end)

      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
        tracer: "call_tracer",
        debug_trace_timeout: "5s",
        block_traceable?: false
      )

      assert {:failed, [%InternalTransaction{block_number: 3}], 2} =
               InternalTransactionOnDemand.fetch_by_address(address.hash,
                 direction: :to,
                 paging_options: %PagingOptions{page_size: 3}
               )
    end
  end

  test "etherscan_fetch_latest/1 traces the blocks up from the lower boundary in ascending order" do
    address_hash_str = to_string(insert(:address).hash)
    insert_blocks_with_transactions(1..3)

    mock_block_traces(2, %{
      "0x1" => block_traces_with_calls_to(address_hash_str, 1, 1),
      "0x2" => block_traces_with_calls_to(address_hash_str, 2, 1)
    })

    assert {:ok, [%{block_number: 2}]} =
             InternalTransactionOnDemand.etherscan_fetch_latest(%{
               order_by_direction: :asc,
               startblock: 1,
               endblock: 3,
               page_size: 1,
               page_number: 2
             })
  end

  test "etherscan_fetch_latest/1 reports the block to go on with when the page is not filled within the request" do
    put_latest_blocks_limit(3)
    insert_blocks_with_transactions(1..5)

    # blocks without internal transactions, so the page is never filled
    expect(EthereumJSONRPC.Mox, :json_rpc, 3, fn [%{id: id, params: [_block_quantity, _]}], _ ->
      {:ok, [%{id: id, result: []}]}
    end)

    put_block_traceable_geth_config()

    # blocks 1 up to 3 are traced
    assert {:incomplete, [], 4} =
             InternalTransactionOnDemand.etherscan_fetch_latest(%{
               order_by_direction: :asc,
               startblock: 1,
               endblock: 1_000,
               page_size: 1
             })
  end

  describe "fetch_latest/1" do
    test "stops after tracing the maximum number of blocks" do
      put_latest_blocks_limit(3)
      insert_blocks_with_transactions(1..5)

      # blocks without internal transactions, so the page is never filled
      expect(EthereumJSONRPC.Mox, :json_rpc, 3, fn [%{id: id, params: [_block_quantity, _]}], _ ->
        {:ok, [%{id: id, result: []}]}
      end)

      put_block_traceable_geth_config()

      # blocks 5 down to 3 are traced
      assert {:incomplete, [], 2} =
               InternalTransactionOnDemand.fetch_latest(to_block: 5, paging_options: %PagingOptions{page_size: 1})
    end

    test "fetches a range of the maximum number of blocks completely" do
      put_latest_blocks_limit(3)
      insert_blocks_with_transactions(1..3)

      expect(EthereumJSONRPC.Mox, :json_rpc, 3, fn [%{id: id, params: [_block_quantity, _]}], _ ->
        {:ok, [%{id: id, result: []}]}
      end)

      put_block_traceable_geth_config()

      assert {:ok, []} =
               InternalTransactionOnDemand.fetch_latest(
                 from_block: 1,
                 to_block: 3,
                 paging_options: %PagingOptions{page_size: 1}
               )
    end

    test "traces only the blocks with transactions" do
      put_latest_blocks_limit(3)
      address_hash_str = to_string(insert(:address).hash)

      # blocks 8, 6, 5, 3 and 1 have no transactions
      for block_number <- [8, 6, 5, 3, 1] do
        insert(:block, number: block_number)
      end

      insert_blocks_with_transactions([7, 4, 2])

      # the limit counts the blocks with transactions only
      mock_block_traces(3, %{
        "0x7" => block_traces_with_calls_to(address_hash_str, 7, 1),
        "0x4" => block_traces_with_calls_to(address_hash_str, 4, 1),
        "0x2" => block_traces_with_calls_to(address_hash_str, 2, 1)
      })

      assert {:ok, [%{block_number: 7}, %{block_number: 4}, %{block_number: 2}]} =
               InternalTransactionOnDemand.fetch_latest(to_block: 8, paging_options: %PagingOptions{page_size: 3})
    end

    test "stops at a block that fails to be traced" do
      address_hash_str = to_string(insert(:address).hash)
      insert_blocks_with_transactions(1..3)

      expect(EthereumJSONRPC.Mox, :json_rpc, 2, fn [%{id: id, params: [block_quantity, _]}], _ ->
        case block_quantity do
          "0x3" -> {:ok, [%{id: id, result: block_traces_with_calls_to(address_hash_str, 3, 1)}]}
          "0x2" -> {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}
        end
      end)

      put_block_traceable_geth_config()

      # block 1 is not traced, so that the failed block 2 doesn't leave a gap, and the caller can retry with block 2
      assert {:failed, [%{block_number: 3}], 2} =
               InternalTransactionOnDemand.fetch_latest(to_block: 3, paging_options: %PagingOptions{page_size: 3})
    end
  end

  test "fetch_all_by_block/2 traces the transactions up to to_transaction_index only (block_traceable?: false)" do
    address_hash_str = to_string(insert(:address).hash)
    block = insert(:block)
    [first_transaction, second_transaction, _] = for _ <- 0..2, do: :transaction |> insert() |> with_block(block)
    [%{"result" => trace}] = block_traces_with_calls_to(address_hash_str, block.number, 1)

    # the third transaction is not traced
    traces_by_transaction_hash_str = Map.new([first_transaction, second_transaction], &{to_string(&1.hash), trace})

    expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _ ->
      {:ok,
       Enum.map(requests, fn %{id: id, params: [transaction_hash_str, _]} ->
         %{id: id, result: Map.fetch!(traces_by_transaction_hash_str, transaction_hash_str)}
       end)}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: false
    )

    assert {:ok, [%InternalTransaction{transaction_index: 0}, %InternalTransaction{transaction_index: 1}]} =
             InternalTransactionOnDemand.fetch_all_by_block(block.number, to_transaction_index: 1)
  end

  test "fetch_all_by_block/2 leaves out the internal transactions after to_transaction_index of a traced block" do
    address_hash_str = to_string(insert(:address).hash)
    block = insert(:block)

    mock_block_traces(1, %{
      EthereumJSONRPC.integer_to_quantity(block.number) => block_traces_with_calls_to(address_hash_str, block.number, 3)
    })

    assert {:ok, [%InternalTransaction{transaction_index: 0}, %InternalTransaction{transaction_index: 1}]} =
             InternalTransactionOnDemand.fetch_all_by_block(block.number, to_transaction_index: 1)
  end

  test "fetch_by_block/2 returns the traced transactions of a block when a batch fails (block_traceable?: false)" do
    Application.put_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction, transactions_batch_size: 1)

    address_hash_str = to_string(insert(:address).hash)
    block = insert(:block)
    traced_transaction = :transaction |> insert() |> with_block(block)
    traced_transaction_hash_str = to_string(traced_transaction.hash)
    :transaction |> insert() |> with_block(block)

    expect(EthereumJSONRPC.Mox, :json_rpc, 2, fn [%{id: id, params: [transaction_hash_str, _]}], _ ->
      if transaction_hash_str == traced_transaction_hash_str do
        [%{"result" => trace}] = block_traces_with_calls_to(address_hash_str, block.number, 1)
        {:ok, [%{id: id, result: trace}]}
      else
        {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}
      end
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: false
    )

    traced_transaction_index = traced_transaction.index

    assert [%InternalTransaction{transaction_index: ^traced_transaction_index, index: 1}] =
             InternalTransactionOnDemand.fetch_by_block(block, [])
  end

  defp insert_to_placeholders(address_id, count_tos_by_block_number) do
    for {block_number, count_tos} <- count_tos_by_block_number do
      insert(:block, number: block_number)

      insert(:deleted_internal_transactions_address_placeholder,
        address_id: address_id,
        block_number: block_number,
        count_tos: count_tos,
        count_froms: 0
      )
    end
  end

  # `debug_traceBlockByNumber` responses for any batches of the given blocks
  defp mock_block_traces(times, traces_by_block_quantity) do
    expect(EthereumJSONRPC.Mox, :json_rpc, times, fn requests, _ ->
      {:ok,
       Enum.map(requests, fn %{id: id, params: [block_quantity, _]} ->
         %{id: id, result: Map.fetch!(traces_by_block_quantity, block_quantity)}
       end)}
    end)

    put_block_traceable_geth_config()
  end

  defp insert_blocks_with_transactions(block_numbers) do
    for block_number <- block_numbers do
      :transaction |> insert() |> with_block(insert(:block, number: block_number))
    end
  end

  defp put_latest_blocks_limit(latest_blocks_limit) do
    config = Application.get_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction) || []

    Application.put_env(
      :indexer,
      Indexer.Fetcher.OnDemand.InternalTransaction,
      Keyword.put(config, :latest_blocks_limit, latest_blocks_limit)
    )
  end

  defp put_block_traceable_geth_config do
    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: true
    )
  end

  defp mock_transaction_trace_with_zero_value_call(times) do
    expect(EthereumJSONRPC.Mox, :json_rpc, times, fn [%{id: id, params: _}], _ ->
      {:ok,
       [
         %{
           id: id,
           result: %{
             "type" => "CALL",
             "from" => "0x117b358218da5a4f647072ddb50ded038ed63d17",
             "to" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
             "value" => "0x0",
             "gas" => "0x106f5",
             "gasUsed" => "0x106f5",
             "input" => "0x",
             "output" => "0x",
             "calls" => [
               %{
                 "type" => "CALL",
                 "from" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
                 "to" => "0x4200000000000000000000000000000000000015",
                 "value" => "0x0",
                 "gas" => "0xe9a3c",
                 "gasUsed" => "0x4a28",
                 "input" => "0x",
                 "output" => "0x"
               },
               %{
                 "type" => "CALL",
                 "from" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
                 "to" => "0x4200000000000000000000000000000000000016",
                 "value" => "0x1",
                 "gas" => "0xe9a3c",
                 "gasUsed" => "0x4a28",
                 "input" => "0x",
                 "output" => "0x"
               }
             ]
           }
         }
       ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, tracer: "call_tracer", debug_trace_timeout: "5s")
  end

  # `debug_traceBlockByNumber` result with `transactions_count` transactions, each of them with a nested call
  # transferring `value` to the given address
  defp block_traces_with_calls_to(to_address_hash_str, block_number, transactions_count, value \\ "0x1") do
    for transaction_index <- 0..(transactions_count - 1) do
      %{
        "result" => %{
          "calls" => [
            %{
              "from" => "0x4200000000000000000000000000000000000015",
              "gas" => "0xe9a3c",
              "gasUsed" => "0x4a28",
              "input" => "0x",
              "output" => "0x",
              "to" => to_address_hash_str,
              "type" => "CALL",
              "value" => value
            }
          ],
          "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
          "gas" => "0xf4240",
          "gasUsed" => "0xb6f9",
          "input" => "0x",
          "output" => "0x",
          "to" => to_address_hash_str,
          "type" => "CALL",
          "value" => "0x0"
        },
        "txHash" => "0x" <> String.pad_leading("#{block_number}#{transaction_index}", 64, "0")
      }
    end
  end

  defp snapshot_env_restore do
    initial_ethereum_jsonrpc_env = Application.get_all_env(:ethereum_jsonrpc)
    initial_json_rpc_named_arguments = Application.get_env(:explorer, :json_rpc_named_arguments)
    initial_internal_transaction_config = Application.get_env(:explorer, InternalTransaction)

    initial_on_demand_internal_transaction_config =
      Application.get_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction)

    on_exit(fn ->
      Application.put_all_env([{:ethereum_jsonrpc, initial_ethereum_jsonrpc_env}])
      Application.put_env(:explorer, :json_rpc_named_arguments, initial_json_rpc_named_arguments)

      if is_nil(initial_internal_transaction_config) do
        Application.delete_env(:explorer, InternalTransaction)
      else
        Application.put_env(:explorer, InternalTransaction, initial_internal_transaction_config)
      end

      if is_nil(initial_on_demand_internal_transaction_config) do
        Application.delete_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction)
      else
        Application.put_env(
          :indexer,
          Indexer.Fetcher.OnDemand.InternalTransaction,
          initial_on_demand_internal_transaction_config
        )
      end
    end)
  end

  defp put_storage_disabled(storage_disabled?) do
    config = Application.get_env(:explorer, InternalTransaction) || []
    Application.put_env(:explorer, InternalTransaction, Keyword.put(config, :storage_disabled?, storage_disabled?))
  end

  test "fetch_by_transaction/2" do
    transaction = :transaction |> insert() |> with_block()
    block_hash = transaction.block_hash

    expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn
      [%{id: id, params: _}], _ ->
        {:ok,
         [
           %{
             id: id,
             result: %{
               "type" => "create",
               "from" => "0x117b358218da5a4f647072ddb50ded038ed63d17",
               "to" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
               "value" => "0x0",
               "gas" => "0x106f5",
               "gasUsed" => "0x106f5",
               "input" =>
                 "0x608060405234801561001057600080fd5b50610150806100206000396000f3fe608060405234801561001057600080fd5b50600436106100365760003560e01c80632e64cec11461003b5780636057361d14610059575b600080fd5b610043610075565b60405161005091906100d9565b60405180910390f35b610073600480360381019061006e919061009d565b61007e565b005b60008054905090565b8060008190555050565b60008135905061009781610103565b92915050565b6000602082840312156100b3576100b26100fe565b5b60006100c184828501610088565b91505092915050565b6100d3816100f4565b82525050565b60006020820190506100ee60008301846100ca565b92915050565b6000819050919050565b600080fd5b61010c816100f4565b811461011757600080fd5b5056fea26469706673582212209a159a4f3847890f10bfb87871a61eba91c5dbf5ee3cf6398207e292eee22a1664736f6c63430008070033",
               "output" =>
                 "0x608060405234801561001057600080fd5b50600436106100365760003560e01c80632e64cec11461003b5780636057361d14610059575b600080fd5b610043610075565b60405161005091906100d9565b60405180910390f35b610073600480360381019061006e919061009d565b61007e565b005b60008054905090565b8060008190555050565b60008135905061009781610103565b92915050565b6000602082840312156100b3576100b26100fe565b5b60006100c184828501610088565b91505092915050565b6100d3816100f4565b82525050565b60006020820190506100ee60008301846100ca565b92915050565b6000819050919050565b600080fd5b61010c816100f4565b811461011757600080fd5b5056fea26469706673582212209a159a4f3847890f10bfb87871a61eba91c5dbf5ee3cf6398207e292eee22a1664736f6c63430008070033"
             }
           }
         ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, tracer: "call_tracer", debug_trace_timeout: "5s")

    assert [
             %InternalTransaction{
               created_contract_address_hash: created_contract_address_hash,
               from_address_hash: from_address_hash,
               transaction: %{block_hash: ^block_hash}
             }
           ] = InternalTransactionOnDemand.fetch_by_transaction(transaction)

    assert to_string(created_contract_address_hash) == "0x205a6b72ce16736c9d87172568a9c0cb9304de0d"
    assert to_string(from_address_hash) == "0x117b358218da5a4f647072ddb50ded038ed63d17"
  end

  test "fetch_by_block/2" do
    block = build(:block)
    block_quantity = EthereumJSONRPC.integer_to_quantity(block.number)
    block_number = block.number

    expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, params: [^block_quantity, _]}], _ ->
      {:ok,
       [
         %{
           id: id,
           result: [
             %{
               "result" => %{
                 "calls" => [
                   %{
                     "from" => "0x4200000000000000000000000000000000000015",
                     "gas" => "0xe9a3c",
                     "gasUsed" => "0x4a28",
                     "input" =>
                       "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                     "to" => "0x6df83a19647a398d48e77a6835f4a28eb7e2f7c0",
                     "type" => "DELEGATECALL",
                     "value" => "0x0"
                   }
                 ],
                 "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                 "gas" => "0xf4240",
                 "gasUsed" => "0xb6f9",
                 "input" =>
                   "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                 "to" => "0x4200000000000000000000000000000000000015",
                 "type" => "CALL",
                 "value" => "0x0"
               },
               "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5c"
             }
           ]
         }
       ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: true
    )

    assert [%InternalTransaction{block_number: ^block_number, index: 1}] =
             InternalTransactionOnDemand.fetch_by_block(block, [])
  end

  test "fetch_by_block/2 (block_traceable?: false)" do
    transaction = :transaction |> insert() |> with_block()
    transaction_hash_str = to_string(transaction.hash)
    block_number = transaction.block_number

    expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, params: [^transaction_hash_str, _]}], _ ->
      {:ok,
       [
         %{
           id: id,
           result: %{
             "calls" => [
               %{
                 "from" => "0x4200000000000000000000000000000000000015",
                 "gas" => "0xe9a3c",
                 "gasUsed" => "0x4a28",
                 "input" =>
                   "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                 "to" => "0x6df83a19647a398d48e77a6835f4a28eb7e2f7c0",
                 "type" => "DELEGATECALL",
                 "value" => "0x0"
               }
             ],
             "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
             "gas" => "0xf4240",
             "gasUsed" => "0xb6f9",
             "input" =>
               "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
             "to" => "0x4200000000000000000000000000000000000015",
             "type" => "CALL",
             "value" => "0x0"
           }
         }
       ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: false
    )

    assert [%InternalTransaction{block_number: ^block_number, index: 1}] =
             InternalTransactionOnDemand.fetch_by_block(transaction.block, [])
  end

  test "fetch_by_address/2" do
    address = insert(:address)
    address_hash_str = to_string(address.hash)
    id_to_hash = insert(:address_id_to_address_hash, address: address)

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 1,
      count_tos: 1,
      count_froms: 1
    )

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 2,
      count_tos: 2,
      count_froms: 2
    )

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 3,
      count_tos: 3,
      count_froms: 3
    )

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [
        %{id: id_1, params: ["0x3", _]},
        %{id: id_2, params: ["0x2", _]}
      ],
      _ ->
        {:ok,
         [
           %{
             id: id_1,
             result: [
               %{
                 "result" => %{
                   "calls" => [
                     %{
                       "from" => "0x4200000000000000000000000000000000000015",
                       "gas" => "0xe9a3c",
                       "gasUsed" => "0x4a28",
                       "input" =>
                         "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                       "to" => address_hash_str,
                       "type" => "CALL",
                       "value" => "0x0"
                     }
                   ],
                   "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                   "gas" => "0xf4240",
                   "gasUsed" => "0xb6f9",
                   "input" =>
                     "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                   "to" => address_hash_str,
                   "type" => "CALL",
                   "value" => "0x0"
                 },
                 "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5c"
               },
               %{
                 "result" => %{
                   "calls" => [
                     %{
                       "from" => "0x4200000000000000000000000000000000000015",
                       "gas" => "0xe9a3c",
                       "gasUsed" => "0x4a28",
                       "input" =>
                         "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                       "to" => address_hash_str,
                       "type" => "CALL",
                       "value" => "0x0"
                     }
                   ],
                   "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                   "gas" => "0xf4240",
                   "gasUsed" => "0xb6f9",
                   "input" =>
                     "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                   "to" => address_hash_str,
                   "type" => "CALL",
                   "value" => "0x0"
                 },
                 "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5d"
               },
               %{
                 "result" => %{
                   "calls" => [
                     %{
                       "from" => "0x4200000000000000000000000000000000000015",
                       "gas" => "0xe9a3c",
                       "gasUsed" => "0x4a28",
                       "input" =>
                         "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                       "to" => address_hash_str,
                       "type" => "CALL",
                       "value" => "0x0"
                     }
                   ],
                   "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                   "gas" => "0xf4240",
                   "gasUsed" => "0xb6f9",
                   "input" =>
                     "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                   "to" => address_hash_str,
                   "type" => "CALL",
                   "value" => "0x0"
                 },
                 "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5e"
               }
             ]
           },
           %{
             id: id_2,
             result: [
               %{
                 "result" => %{
                   "calls" => [
                     %{
                       "from" => "0x4200000000000000000000000000000000000015",
                       "gas" => "0xe9a3c",
                       "gasUsed" => "0x4a28",
                       "input" =>
                         "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                       "to" => address_hash_str,
                       "type" => "CALL",
                       "value" => "0x0"
                     }
                   ],
                   "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                   "gas" => "0xf4240",
                   "gasUsed" => "0xb6f9",
                   "input" =>
                     "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                   "to" => address_hash_str,
                   "type" => "CALL",
                   "value" => "0x0"
                 },
                 "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5f"
               },
               %{
                 "result" => %{
                   "calls" => [
                     %{
                       "from" => "0x4200000000000000000000000000000000000015",
                       "gas" => "0xe9a3c",
                       "gasUsed" => "0x4a28",
                       "input" =>
                         "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                       "to" => address_hash_str,
                       "type" => "CALL",
                       "value" => "0x0"
                     }
                   ],
                   "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                   "gas" => "0xf4240",
                   "gasUsed" => "0xb6f9",
                   "input" =>
                     "0x015d8eb900000000000000000000000000000000000000000000000000000000009cb0d80000000000000000000000000000000000000000000000000000000065898738000000000000000000000000000000000000000000000000000000000000001b65f7961a6893850c1f001edeaa0aa4f1fb36b67eee61a8623f8f4da81be25c0000000000000000000000000000000000000000000000000000000000000000050000000000000000000000007431310e026b69bfc676c0013e12a1a11411eec9000000000000000000000000000000000000000000000000000000000000083400000000000000000000000000000000000000000000000000000000000f4240",
                   "to" => address_hash_str,
                   "type" => "CALL",
                   "value" => "0x0"
                 },
                 "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5b"
               }
             ]
           }
         ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: true
    )

    opts = [
      direction: :to_address_hash,
      paging_options: %PagingOptions{page_size: 4}
    ]

    assert {:ok,
            [%InternalTransaction{}, %InternalTransaction{}, %InternalTransaction{}, %InternalTransaction{}] = result} =
             InternalTransactionOnDemand.fetch_by_address(address.hash, opts)

    assert result |> Enum.filter(&(&1.block_number == 3)) |> Enum.count() == 3
    assert result |> Enum.filter(&(&1.block_number == 2)) |> Enum.count() == 1
  end

  test "fetch_by_address/2 (contract creation)" do
    address = insert(:address)
    address_hash_str = to_string(address.hash)
    id_to_hash = insert(:address_id_to_address_hash, address: address)

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 1,
      count_tos: 1,
      count_froms: 0
    )

    expect(EthereumJSONRPC.Mox, :json_rpc, 2, fn [%{id: id, params: ["0x1", _]}], _ ->
      {:ok,
       [
         %{
           id: id,
           result: [
             %{
               "result" => %{
                 "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                 "gas" => "0x106f5",
                 "gasUsed" => "0x106f5",
                 "input" => "0x6080",
                 "output" => "0x6080",
                 "to" => address_hash_str,
                 "type" => "CREATE",
                 "value" => "0x0"
               },
               "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5c"
             }
           ]
         }
       ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: true
    )

    opts = [paging_options: %PagingOptions{page_size: 1}]

    assert {:ok, [%InternalTransaction{type: :create, to_address_hash: to_address_hash}]} =
             InternalTransactionOnDemand.fetch_by_address(address.hash, Keyword.put(opts, :direction, :to))

    assert to_address_hash == address.hash

    assert {:ok, []} =
             InternalTransactionOnDemand.fetch_by_address(address.hash, Keyword.put(opts, :direction, :to_address_hash))
  end

  test "fetch_by_address/2 chunks block trace requests by blocks_batch_size" do
    Application.put_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction, blocks_batch_size: 1)

    address = insert(:address)
    address_hash_str = to_string(address.hash)
    id_to_hash = insert(:address_id_to_address_hash, address: address)

    for block_number <- [1, 2] do
      insert(:deleted_internal_transactions_address_placeholder,
        address_id: id_to_hash.address_id,
        block_number: block_number,
        count_tos: 1,
        count_froms: 1
      )
    end

    # with batch_size 1, blocks 2 and 1 must arrive as two single-request batches
    expect(EthereumJSONRPC.Mox, :json_rpc, 2, fn [%{id: id, params: [quantity, _]}], _ ->
      assert quantity in ["0x1", "0x2"]

      {:ok,
       [
         %{
           id: id,
           result: [
             %{
               "result" => %{
                 "calls" => [
                   %{
                     "from" => "0x4200000000000000000000000000000000000015",
                     "gas" => "0xe9a3c",
                     "gasUsed" => "0x4a28",
                     "input" => "0x",
                     "to" => address_hash_str,
                     "type" => "CALL",
                     "value" => "0x0"
                   }
                 ],
                 "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                 "gas" => "0xf4240",
                 "gasUsed" => "0xb6f9",
                 "input" => "0x",
                 "to" => address_hash_str,
                 "type" => "CALL",
                 "value" => "0x0"
               },
               "txHash" => "0x32b17f27ddb546eab3c4c33f31eb22c1cb992d4ccc50dae26922805b717efe5c"
             }
           ]
         }
       ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: true
    )

    opts = [
      direction: :to_address_hash,
      paging_options: %PagingOptions{page_size: 2}
    ]

    assert {:ok, [%InternalTransaction{block_number: 2}, %InternalTransaction{block_number: 1}]} =
             InternalTransactionOnDemand.fetch_by_address(address.hash, opts)
  end

  test "fetch_by_address/2 batches transaction trace requests across blocks" do
    address = insert(:address)
    address_hash_str = to_string(address.hash)
    id_to_hash = insert(:address_id_to_address_hash, address: address)

    transactions =
      for block_number <- [1, 2] do
        insert(:deleted_internal_transactions_address_placeholder,
          address_id: id_to_hash.address_id,
          block_number: block_number,
          count_tos: 1,
          count_froms: 1
        )

        block = insert(:block, number: block_number)
        :transaction |> insert() |> with_block(block)
      end

    transaction_hashes = MapSet.new(transactions, &to_string(&1.hash))

    # transactions of both blocks must arrive in one cross-block batch
    expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn requests, _ ->
      assert length(requests) == 2
      assert MapSet.new(requests, fn %{params: [hash, _]} -> hash end) == transaction_hashes

      {:ok,
       Enum.map(requests, fn %{id: id} ->
         %{
           id: id,
           result: %{
             "calls" => [
               %{
                 "from" => "0x4200000000000000000000000000000000000015",
                 "gas" => "0xe9a3c",
                 "gasUsed" => "0x4a28",
                 "input" => "0x",
                 "to" => address_hash_str,
                 "type" => "CALL",
                 "value" => "0x0"
               }
             ],
             "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
             "gas" => "0xf4240",
             "gasUsed" => "0xb6f9",
             "input" => "0x",
             "to" => address_hash_str,
             "type" => "CALL",
             "value" => "0x0"
           }
         }
       end)}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: false
    )

    opts = [
      direction: :to_address_hash,
      paging_options: %PagingOptions{page_size: 2}
    ]

    assert {:ok, [%InternalTransaction{block_number: 2}, %InternalTransaction{block_number: 1}]} =
             InternalTransactionOnDemand.fetch_by_address(address.hash, opts)
  end

  describe "fetch_by_address/2 with a failed trace batch" do
    setup do
      address = insert(:address)
      id_to_hash = insert(:address_id_to_address_hash, address: address)

      insert(:deleted_internal_transactions_address_placeholder,
        address_id: id_to_hash.address_id,
        block_number: 1,
        count_tos: 1,
        count_froms: 1
      )

      block = insert(:block, number: 1)
      :transaction |> insert() |> with_block(block)

      stub(EthereumJSONRPC.Mox, :json_rpc, fn _requests, _ ->
        {:error, %{code: -32000, message: "trace failed"}}
      end)

      %{address: address, address_id: id_to_hash.address_id, opts: [paging_options: %PagingOptions{page_size: 2}]}
    end

    for block_traceable? <- [true, false] do
      @block_traceable? block_traceable?

      test "reports the failed block by default (block_traceable?: #{block_traceable?})", %{
        address: address,
        opts: opts
      } do
        put_geth_env(@block_traceable?)

        assert {:failed, [], 1} = InternalTransactionOnDemand.fetch_by_address(address.hash, opts)
      end

      test "raises with raise_on_fetch_error: true (block_traceable?: #{block_traceable?})", %{
        address: address,
        opts: opts
      } do
        put_geth_env(@block_traceable?)

        assert_raise RuntimeError, ~r/Failed to fetch internal transactions on demand/, fn ->
          InternalTransactionOnDemand.fetch_by_address(address.hash, [raise_on_fetch_error: true] ++ opts)
        end
      end
    end

    test "raises at the first failed batch of transactions with raise_on_fetch_error: true", %{
      address: address,
      address_id: address_id,
      opts: opts
    } do
      Application.put_env(:indexer, Indexer.Fetcher.OnDemand.InternalTransaction, transactions_batch_size: 1)
      put_geth_env(false)

      # another transaction of the address, traced in a batch of its own
      insert(:deleted_internal_transactions_address_placeholder,
        address_id: address_id,
        block_number: 2,
        count_tos: 0,
        count_froms: 1
      )

      :transaction |> insert() |> with_block(insert(:block, number: 2))

      log =
        capture_log(fn ->
          assert_raise RuntimeError, ~r/for transactions/, fn ->
            InternalTransactionOnDemand.fetch_by_address(address.hash, [raise_on_fetch_error: true] ++ opts)
          end
        end)

      # the batch after the failed one is not waited for
      assert [_] = Regex.scan(~r/Failed to fetch internal transactions for transactions/, log)
    end

    defp put_geth_env(block_traceable?) do
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
        tracer: "call_tracer",
        debug_trace_timeout: "5s",
        block_traceable?: block_traceable?
      )
    end
  end

  test "fetch_by_address/2 (no suitable placeholders)" do
    address = insert(:address)
    address_hash_str = to_string(address.hash)
    id_to_hash = insert(:address_id_to_address_hash, address: address)

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 1,
      count_tos: 0,
      count_froms: 1
    )

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 2,
      count_tos: 0,
      count_froms: 2
    )

    insert(:deleted_internal_transactions_address_placeholder,
      address_id: id_to_hash.address_id,
      block_number: 3,
      count_tos: 0,
      count_froms: 3
    )

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth,
      tracer: "call_tracer",
      debug_trace_timeout: "5s",
      block_traceable?: true
    )

    opts = [
      direction: :to_address_hash,
      paging_options: %PagingOptions{page_size: 4}
    ]

    assert {:ok, []} = InternalTransactionOnDemand.fetch_by_address(address.hash, opts)
  end

  test "etherscan_fetch_by_transaction/2" do
    transaction = :transaction |> insert() |> with_block()
    block_timestamp = transaction.block.timestamp
    transaction_hash = transaction.hash

    expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn
      [%{id: id, params: _}], _ ->
        {:ok,
         [
           %{
             id: id,
             result: %{
               "type" => "create",
               "from" => "0x117b358218da5a4f647072ddb50ded038ed63d17",
               "to" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
               "value" => "0x0",
               "gas" => "0x106f5",
               "gasUsed" => "0x106f5",
               "input" =>
                 "0x608060405234801561001057600080fd5b50610150806100206000396000f3fe608060405234801561001057600080fd5b50600436106100365760003560e01c80632e64cec11461003b5780636057361d14610059575b600080fd5b610043610075565b60405161005091906100d9565b60405180910390f35b610073600480360381019061006e919061009d565b61007e565b005b60008054905090565b8060008190555050565b60008135905061009781610103565b92915050565b6000602082840312156100b3576100b26100fe565b5b60006100c184828501610088565b91505092915050565b6100d3816100f4565b82525050565b60006020820190506100ee60008301846100ca565b92915050565b6000819050919050565b600080fd5b61010c816100f4565b811461011757600080fd5b5056fea26469706673582212209a159a4f3847890f10bfb87871a61eba91c5dbf5ee3cf6398207e292eee22a1664736f6c63430008070033",
               "output" =>
                 "0x608060405234801561001057600080fd5b50600436106100365760003560e01c80632e64cec11461003b5780636057361d14610059575b600080fd5b610043610075565b60405161005091906100d9565b60405180910390f35b610073600480360381019061006e919061009d565b61007e565b005b60008054905090565b8060008190555050565b60008135905061009781610103565b92915050565b6000602082840312156100b3576100b26100fe565b5b60006100c184828501610088565b91505092915050565b6100d3816100f4565b82525050565b60006020820190506100ee60008301846100ca565b92915050565b6000819050919050565b600080fd5b61010c816100f4565b811461011757600080fd5b5056fea26469706673582212209a159a4f3847890f10bfb87871a61eba91c5dbf5ee3cf6398207e292eee22a1664736f6c63430008070033"
             }
           }
         ]}
    end)

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, tracer: "call_tracer", debug_trace_timeout: "5s")

    assert [
             %{
               created_contract_address_hash: created_contract_address_hash,
               from_address_hash: from_address_hash,
               to_address_hash: to_address_hash,
               block_timestamp: ^block_timestamp,
               transaction_hash: ^transaction_hash,
               error: nil
             }
           ] = InternalTransactionOnDemand.etherscan_fetch_by_transaction(transaction, %{})

    assert to_string(created_contract_address_hash) == "0x205a6b72ce16736c9d87172568a9c0cb9304de0d"
    assert to_string(to_address_hash) == "0x205a6b72ce16736c9d87172568a9c0cb9304de0d"
    assert to_string(from_address_hash) == "0x117b358218da5a4f647072ddb50ded038ed63d17"
  end
end
