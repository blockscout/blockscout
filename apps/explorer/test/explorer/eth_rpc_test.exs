# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.EthRPCTest do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.Import
  alias Explorer.EthRPC
  alias Explorer.Utility.{DeferredImportQueue, LogFirstTopic}

  @log_address_hash_string "0xe93c8cd0d409341205a592f8c4ac1a5fe5585cfa"
  @first_topic_hex_string "0xb3813568d9991fc951961fcb4c784893574240a28925604d09fc577c55bb7c32"
  @second_topic_hex_string "0x000000000000000000000000e38ecdf3cfbaf5cf347e6a3d6490eb34e3a0119d"
  @third_topic_hex_string "0x000000000000000000000000e38ecdf3cfbaf5cf347e6a3d6490eb34e3a0119d"
  @fourth_topic_hex_string "0x0000000000000000000000000000000000000000000000000000000000000000"
  @logs_bloom "0x00000000000000000000000000000000000000000000000000000000000000000000000000000000000000008000000000000000000000000000000000040000000000000000000000000002000000000000000000000000000000000000000000000000030000000000000000000800000000000000000000000000000000000000000000000002000000008000000000000000000000000000000000000000008000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000020000000000000000000000000002000000000000000080000000000000000000000"

  setup :verify_on_exit!
  setup :set_mox_global

  setup do
    original_json_rpc_named_arguments = Application.get_env(:explorer, :json_rpc_named_arguments)
    original_eth_rpc_config = Application.get_env(:explorer, Explorer.EthRPC)

    Application.put_env(:explorer, :json_rpc_named_arguments,
      transport: EthereumJSONRPC.Mox,
      transport_options: []
    )

    on_exit(fn ->
      restore_env(:explorer, :json_rpc_named_arguments, original_json_rpc_named_arguments)
      restore_env(:explorer, Explorer.EthRPC, original_eth_rpc_config)
    end)

    :ok
  end

  test "extended proxy methods are disabled by default" do
    request = %{"id" => 1, "jsonrpc" => "2.0", "method" => "net_version", "params" => []}

    assert [response] = EthRPC.responses([request])
    assert response == %{error: %{code: -32601, message: "Method not found."}, id: 1}
  end

  test "extended proxy methods are proxied when feature flag is enabled" do
    set_extended_proxy_methods_enabled(true)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [%{id: id, jsonrpc: "2.0", method: "net_version", params: []}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: "1"}]}
    end)

    request = %{"id" => 1, "jsonrpc" => "2.0", "method" => "net_version", "params" => []}

    assert [response] = EthRPC.responses([request])
    assert response == %{id: 1, result: "1"}
  end

  test "proxy validation errors are returned without re-dispatching locally" do
    request = %{
      "id" => 1,
      "jsonrpc" => "2.0",
      "method" => "eth_getCode",
      "params" => ["not-an-address", "latest"]
    }

    assert [response] = EthRPC.responses([request])
    assert response == %{error: %{code: -32_602, message: "Invalid address"}, id: 1}
  end

  test "JSONRPC error returned by the node for a proxied request is passed through" do
    set_extended_proxy_methods_enabled(true)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [%{id: id, jsonrpc: "2.0", method: "eth_getProof", params: _}], _options ->
        {:ok,
         [
           %{
             id: id,
             jsonrpc: "2.0",
             error: %{code: -32_602, message: "distance to target block exceeds maximum proof window"}
           }
         ]}
    end)

    request = %{
      "id" => 3,
      "jsonrpc" => "2.0",
      "method" => "eth_getProof",
      "params" => ["0x96f56752bde1b9f6f86393658a79dec9f7095de3", [], "0x2d69fc1"]
    }

    assert [response] = EthRPC.responses([request])

    assert response == %{
             error: %{code: -32_602, message: "distance to target block exceeds maximum proof window"},
             id: 3
           }
  end

  test "transport error for a proxied request is returned as an internal error" do
    set_extended_proxy_methods_enabled(true)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: _, jsonrpc: "2.0", method: "net_version", params: []}], _options ->
      {:error, :timeout}
    end)

    request = %{"id" => 1, "jsonrpc" => "2.0", "method" => "net_version", "params" => []}

    assert [response] = EthRPC.responses([request])
    assert response == %{error: %{code: -32_603, message: ":timeout"}, id: 1}
  end

  test "undecodable node response for a proxied request is returned as an internal error without the node URL" do
    set_extended_proxy_methods_enabled(true)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: _, jsonrpc: "2.0", method: "net_version", params: []}], _options ->
      {:error, {:bad_response, "http://node.example.com:8545"}}
    end)

    request = %{"id" => 1, "jsonrpc" => "2.0", "method" => "net_version", "params" => []}

    assert [response] = EthRPC.responses([request])
    assert response == %{error: %{code: -32_603, message: ":bad_response"}, id: 1}
  end

  test "bad gateway node response for a proxied request is returned as an internal error without the node URL" do
    set_extended_proxy_methods_enabled(true)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: _, jsonrpc: "2.0", method: "net_version", params: []}], _options ->
      {:error, {:bad_gateway, "http://node.example.com:8545"}}
    end)

    request = %{"id" => 1, "jsonrpc" => "2.0", "method" => "net_version", "params" => []}

    assert [response] = EthRPC.responses([request])
    assert response == %{error: %{code: -32_603, message: ":bad_gateway"}, id: 1}
  end

  test "default proxy methods remain available when feature flag is disabled" do
    set_extended_proxy_methods_enabled(false)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [%{id: id, jsonrpc: "2.0", method: "eth_getCode", params: [_, "latest"]}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: "0x"}]}
    end)

    request = %{
      "id" => 1,
      "jsonrpc" => "2.0",
      "method" => "eth_getCode",
      "params" => ["0x0000000000000000000000000000000000000007", "latest"]
    }

    assert [response] = EthRPC.responses([request])
    assert response == %{id: 1, result: "0x"}
  end

  test "eth_feeHistory accepts both arity 2 and arity 3" do
    set_extended_proxy_methods_enabled(true)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [
        %{id: first_id, jsonrpc: "2.0", method: "eth_feeHistory", params: ["0x4", "latest"]},
        %{id: second_id, jsonrpc: "2.0", method: "eth_feeHistory", params: ["0x4", "latest", [25, 50]]}
      ],
      _options ->
        {:ok,
         [
           %{id: first_id, jsonrpc: "2.0", result: %{oldestBlock: "0x1"}},
           %{id: second_id, jsonrpc: "2.0", result: %{oldestBlock: "0x1"}}
         ]}
    end)

    requests = [
      %{"id" => 1, "jsonrpc" => "2.0", "method" => "eth_feeHistory", "params" => ["0x4", "latest"]},
      %{"id" => 2, "jsonrpc" => "2.0", "method" => "eth_feeHistory", "params" => ["0x4", "latest", [25, 50]]}
    ]

    assert [%{id: 1, result: %{oldestBlock: "0x1"}}, %{id: 2, result: %{oldestBlock: "0x1"}}] =
             EthRPC.responses(requests)
  end

  test "core proxy methods are disabled when API_ETH_RPC_DISABLE_CORE_PROXY_METHODS is true" do
    set_core_proxy_methods_disabled(true)

    request = %{
      "id" => 1,
      "jsonrpc" => "2.0",
      "method" => "eth_getCode",
      "params" => ["0x0000000000000000000000000000000000000007", "latest"]
    }

    assert [response] = EthRPC.responses([request])
    assert response == %{error: %{code: -32601, message: "Method not found."}, id: 1}
  end

  test "core proxy methods remain available when API_ETH_RPC_DISABLE_CORE_PROXY_METHODS is false" do
    set_core_proxy_methods_disabled(false)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [%{id: id, jsonrpc: "2.0", method: "eth_getCode", params: [_, "latest"]}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: "0x"}]}
    end)

    request = %{
      "id" => 1,
      "jsonrpc" => "2.0",
      "method" => "eth_getCode",
      "params" => ["0x0000000000000000000000000000000000000007", "latest"]
    }

    assert [response] = EthRPC.responses([request])
    assert response == %{id: 1, result: "0x"}
  end

  test "extended proxy methods still work when core proxy methods are disabled" do
    set_core_proxy_methods_disabled(true)
    set_extended_proxy_methods_enabled(true)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn
      [%{id: id, jsonrpc: "2.0", method: "net_version", params: []}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: "1"}]}
    end)

    request = %{"id" => 1, "jsonrpc" => "2.0", "method" => "net_version", "params" => []}

    assert [response] = EthRPC.responses([request])
    assert response == %{id: 1, result: "1"}
  end

  # TODO: An empty `authorizationList` does not agree with EIP-7702, because a
  # transaction of type 4 cannot have an empty authorization list. The cause is
  # that Blockscout does not store the authorizations of pending transactions.
  describe "eth_getTransactionByHash" do
    test "renders an empty authorizationList for a new pending type 4 transaction" do
      transaction = insert(:transaction, type: 4)

      assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

      assert rendered_transaction["blockHash"] == nil
      assert rendered_transaction["type"] == "0x4"
      assert rendered_transaction["authorizationList"] == []
    end

    test "renders an empty authorizationList for a type 4 transaction that became pending after a reorg" do
      # A transaction that became pending after a reorg keeps the rows that the
      # import of the lost block wrote.
      transaction = insert(:transaction, type: 4)
      insert(:signed_authorization, transaction: transaction, index: 0, status: :ok)

      assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

      assert rendered_transaction["blockHash"] == nil
      assert rendered_transaction["type"] == "0x4"
      assert rendered_transaction["authorizationList"] == []
    end
  end

  if Application.compile_env(:explorer, :chain_type) == :optimism do
    describe "eth_getTransactionByHash for OP Stack post-exec transactions" do
      @absent_fields ~w(nonce chainId gasPrice maxFeePerGas maxPriorityFeePerGas to accessList v r s yParity)

      test "omits the fields that do not apply" do
        transaction = :transaction |> insert(type: 0x7D, nonce: 0, r: 0, s: 0, v: 0, to_address: nil) |> with_block()

        assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

        assert rendered_transaction["type"] == "0x7d"
        assert rendered_transaction["hash"] == transaction.hash
        assert rendered_transaction["blockHash"] == transaction.block_hash
        assert Map.take(rendered_transaction, @absent_fields) == %{}
      end

      test "keeps the fields of other transactions" do
        transaction = :transaction |> insert(type: 2, nonce: 0, r: 0, s: 0, v: 0) |> with_block()

        assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

        assert %{"nonce" => "0x0", "v" => "0x0", "r" => "0x0", "s" => "0x0", "yParity" => "0x0"} = rendered_transaction
      end
    end
  end

  describe "eth_getTransactionReceipt" do
    test "renders logs and logsBloom of a transaction with already migrated logs" do
      address = insert(:address, hash: @log_address_hash_string)

      transaction = :transaction |> insert() |> with_block()

      log =
        insert(:log,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          address: address,
          address_hash: nil,
          data: nil,
          first_topic: nil,
          first_topic_id: LogFirstTopic.find_or_create(@first_topic_hex_string).id,
          second_topic: @second_topic_hex_string,
          third_topic: @third_topic_hex_string,
          fourth_topic: @fourth_topic_hex_string
        )

      assert {:ok, receipt} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))

      assert receipt["logsBloom"] == @logs_bloom

      assert [rendered_log] = receipt["logs"]
      assert to_string(rendered_log["address"]) == @log_address_hash_string
      assert rendered_log["data"] == log.compressed_data
      assert rendered_log["blockHash"] == transaction.block_hash
      assert rendered_log["transactionHash"] == transaction.hash

      assert Enum.map(rendered_log["topics"], &to_string/1) == [
               @first_topic_hex_string,
               @second_topic_hex_string,
               @third_topic_hex_string,
               @fourth_topic_hex_string
             ]
    end

    test "returns an error while the logs of the block of the transaction are deferred" do
      block = insert(:block, number: 10)
      transaction = :transaction |> insert() |> with_block(block)
      insert(:log, transaction: transaction, block: block, block_number: block.number)

      # the deferred heights of the neighbor blocks don't affect the receipt
      DeferredImportQueue.enqueue(Repo, :logs, [9, 11], Import.timestamps())

      assert {:ok, %{"logs" => [_]}} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))

      DeferredImportQueue.enqueue(Repo, :logs, [10], Import.timestamps())

      assert {:error, %{code: -32000, message: "Some logs within this block range have not yet been processed"}} =
               EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))
    end

    test "renders no logs for a transaction of a block that lost consensus" do
      non_consensus_block = insert(:block)

      non_consensus_transaction =
        :transaction
        |> insert()
        |> with_block(non_consensus_block, index: 0, block_consensus: false)

      non_consensus_block |> change(consensus: false) |> Repo.update!()

      # the consensus transaction takes the position kept by the non-consensus one
      transaction =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: non_consensus_block.number), index: 0)

      insert(:log, transaction: transaction, block: transaction.block, block_number: transaction.block_number)

      assert {:ok, %{"logs" => []}} = EthRPC.eth_get_transaction_receipt(to_string(non_consensus_transaction.hash))
      assert {:ok, %{"logs" => [_log]}} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))
    end

    test "renders only the logs of the current block of the transaction" do
      # a block that lost consensus while the `logs` table was locked keeps its logs
      old_block = insert(:block, consensus: false)

      # the transaction is included again in another block
      transaction = :transaction |> insert() |> with_block(index: 0)
      insert(:log, transaction: transaction, block: transaction.block, block_number: transaction.block_number, index: 1)
      insert(:log, transaction: transaction, block: old_block, block_number: old_block.number, index: 0)

      assert {:ok, %{"logs" => [%{"logIndex" => "0x1"}]}} =
               EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))
    end

    test "returns no receipt for a transaction without a block" do
      old_block = insert(:block, consensus: false)

      # the transaction is dropped from its block, which keeps its logs
      transaction = insert(:transaction)
      insert(:log, transaction: transaction, block: old_block, block_number: old_block.number, transaction_index: 0)

      assert {:ok, nil} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))
    end
  end

  defp set_extended_proxy_methods_enabled(value) do
    initial = Application.get_env(:explorer, Explorer.EthRPC) || []
    Application.put_env(:explorer, Explorer.EthRPC, Keyword.merge(initial, extended_proxy_methods_enabled: value))
  end

  defp set_core_proxy_methods_disabled(value) do
    initial = Application.get_env(:explorer, Explorer.EthRPC) || []
    Application.put_env(:explorer, Explorer.EthRPC, Keyword.merge(initial, disable_core_proxy_methods: value))
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  @address_hash "0x1643E812aE58766192Cf7D2Cf9567dF2C37e9B7F"

  describe "responses/1" do
    test "matches responses of a batch to the requests by id, not by their order" do
      requests = [
        %{
          "jsonrpc" => "2.0",
          "id" => "storage",
          "method" => "eth_getStorageAt",
          "params" => [@address_hash, "0x0", "latest"]
        },
        %{
          "jsonrpc" => "2.0",
          "id" => "call",
          "method" => "eth_call",
          "params" => [%{"to" => @address_hash, "input" => "0xd4aae0c4"}, "latest"]
        }
      ]

      # the node is free to respond in any order, and `EthereumJSONRPC.HTTP` splits a batch
      # by the url type its methods are mapped to, so the responses are reversed here
      expect(EthereumJSONRPC.Mox, :json_rpc, fn batch, _options ->
        assert [%{method: "eth_getStorageAt"}, %{method: "eth_call"}] = batch

        responses =
          Enum.map(batch, fn
            %{id: id, method: "eth_getStorageAt"} -> %{jsonrpc: "2.0", id: id, result: "0x123"}
            %{id: id, method: "eth_call"} -> %{jsonrpc: "2.0", id: id, result: "0x234"}
          end)

        {:ok, Enum.reverse(responses)}
      end)

      assert [
               %{id: "storage", result: "0x123"},
               %{id: "call", result: "0x234"}
             ] = EthRPC.responses(requests)
    end

    test "matches responses of a batch with duplicated user ids" do
      request = fn id, storage_pointer ->
        %{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "eth_getStorageAt",
          "params" => [@address_hash, storage_pointer, "latest"]
        }
      end

      expect(EthereumJSONRPC.Mox, :json_rpc, fn batch, _options ->
        responses =
          Enum.map(batch, fn %{id: id, params: [_, storage_pointer, _]} ->
            %{jsonrpc: "2.0", id: id, result: storage_pointer}
          end)

        {:ok, Enum.reverse(responses)}
      end)

      assert [
               %{id: 1, result: "0x0"},
               %{id: 1, result: "0x1"}
             ] = EthRPC.responses([request.(1, "0x0"), request.(1, "0x1")])
    end
  end
end
