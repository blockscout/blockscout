# SPDX-License-Identifier: LicenseRef-Blockscout
if Application.get_env(:explorer, :chain_type) == :optimism do
  defmodule Indexer.Fetcher.Optimism.TransactionBatchTest do
    use EthereumJSONRPC.Case, async: false
    use Explorer.DataCase

    import Mox

    alias Indexer.Fetcher.Optimism.TransactionBatch

    setup %{json_rpc_named_arguments: json_rpc_named_arguments} do
      mocked_json_rpc_named_arguments = Keyword.put(json_rpc_named_arguments, :transport, EthereumJSONRPC.Mox)

      %{json_rpc_named_arguments: mocked_json_rpc_named_arguments}
    end

    describe "get_block_numbers_by_hashes/2" do
      test "processes empty list" do
        assert TransactionBatch.get_block_numbers_by_hashes([], %{}) == %{}
      end

      test "processes list of hashes", %{json_rpc_named_arguments: json_rpc_named_arguments} do
        hashA = <<1::256>>

        hashB =
          <<48, 120, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32, 32,
            32, 32, 32, 32, 32>>

        hashes = [
          hashA,
          hashB
        ]

        expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn [
                                                       %{
                                                         id: id1,
                                                         method: "eth_getBlockByHash",
                                                         params: [
                                                           %Explorer.Chain.Hash{byte_count: 32, bytes: hashA},
                                                           false
                                                         ]
                                                       },
                                                       %{
                                                         id: id2,
                                                         method: "eth_getBlockByHash",
                                                         params: [
                                                           %Explorer.Chain.Hash{byte_count: 32, bytes: hashB},
                                                           false
                                                         ]
                                                       }
                                                     ],
                                                     _options ->
          {:ok,
           [
             %{
               id: id1,
               jsonrpc: "2.0",
               result: %{"number" => 1, "hash" => "0x0000000000000000000000000000000000000000000000000000000000000001"}
             },
             %{
               id: id2,
               jsonrpc: "2.0",
               result: %{"number" => 2, "hash" => "0x3078202020202020202020202020202020202020202020202020202020202020"}
             }
           ]}
        end)

        assert %{hashA => 1, hashB => 2} ==
                 TransactionBatch.get_block_numbers_by_hashes(hashes, json_rpc_named_arguments)
      end
    end

    describe "read_system_config/2 batch submitter" do
      @system_config "0x034edd2a225f7f429a63e0f1d2084b9e0a93b538"
      @inbox "0xff00000000000000000000000000000011155420"
      @genesis_batcher "0x8f23bb38f531600e5d8fddaaec41f13fab46e98c"
      @live_batcher "0x64eda4f93314ecd619bd4f79d8d1f8112a4e6e16"
      @env_batcher "0x1111111111111111111111111111111111111111"
      @start_block 100

      setup do
        original_optimism_env = Application.get_env(:indexer, Indexer.Fetcher.Optimism)
        original_batch_env = Application.get_env(:indexer, TransactionBatch)

        toml_path =
          Path.join(System.tmp_dir!(), "transaction_batch_test_#{System.unique_integer([:positive])}.toml")

        File.write!(toml_path, """
        name = "Test Chain"
        batch_inbox_addr = "#{@inbox}"

        [genesis.l1]
        number = #{@start_block}

        [genesis.system_config]
        batcherAddress = "#{@genesis_batcher}"
        """)

        on_exit(fn ->
          Application.put_env(:indexer, Indexer.Fetcher.Optimism, original_optimism_env || [])
          Application.put_env(:indexer, TransactionBatch, original_batch_env || [])
          File.rm(toml_path)
        end)

        Application.put_env(
          :indexer,
          Indexer.Fetcher.Optimism,
          Keyword.merge(original_optimism_env || [], superchain_config_file_path: toml_path, start_block_l1: nil)
        )

        Application.put_env(
          :indexer,
          TransactionBatch,
          Keyword.merge(original_batch_env || [], submitter: nil, inbox: nil)
        )

        :ok
      end

      test "prefers batcherHash() over the TOML genesis batcher", %{json_rpc_named_arguments: json_rpc_named_arguments} do
        Explorer.Chain.Optimism.SuperchainConfig.refresh()
        expect_system_config_getters({:ok, @live_batcher})

        assert {@start_block, @inbox, @live_batcher} ==
                 TransactionBatch.read_system_config(@system_config, json_rpc_named_arguments)
      end

      test "prefers the env submitter over batcherHash() and skips the RPC call", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        Application.put_env(
          :indexer,
          TransactionBatch,
          Keyword.put(Application.get_env(:indexer, TransactionBatch), :submitter, @env_batcher)
        )

        Explorer.Chain.Optimism.SuperchainConfig.refresh()
        expect(EthereumJSONRPC.Mox, :json_rpc, 0, fn _, _ -> {:ok, []} end)

        assert {@start_block, @inbox, @env_batcher} ==
                 TransactionBatch.read_system_config(@system_config, json_rpc_named_arguments)
      end

      test "falls back to the TOML genesis batcher when batcherHash() reverts", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        Explorer.Chain.Optimism.SuperchainConfig.refresh()
        expect_system_config_getters(:revert)

        assert {@start_block, @inbox, @genesis_batcher} ==
                 TransactionBatch.read_system_config(@system_config, json_rpc_named_arguments)
      end
    end

    defp expect_system_config_getters(batcher_hash_result) do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn [
                                                  %{id: start_block_id, params: [%{data: "0x48cd4cb1"}, _]},
                                                  %{id: inbox_id, params: [%{data: "0xdac6e63a"}, _]},
                                                  %{id: batcher_id, params: [%{data: "0xe81b2c6d"}, _]}
                                                ],
                                                _options ->
        revert = %{code: -32_000, message: "execution reverted"}

        batcher_response =
          case batcher_hash_result do
            {:ok, "0x" <> address} -> %{id: batcher_id, jsonrpc: "2.0", result: "0x000000000000000000000000" <> address}
            :revert -> %{id: batcher_id, jsonrpc: "2.0", error: revert}
          end

        {:ok,
         [
           %{
             id: start_block_id,
             jsonrpc: "2.0",
             result: "0x" <> String.pad_leading(Integer.to_string(@start_block, 16), 64, "0")
           },
           %{id: inbox_id, jsonrpc: "2.0", error: revert},
           batcher_response
         ]}
      end)
    end
  end
end
