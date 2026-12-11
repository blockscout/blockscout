# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.EthRPCTest do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.Data
  alias Explorer.EthRPC
  alias Explorer.Utility.LogFirstTopic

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

    test "renders the fields of an EIP-8430 transaction with a named sender" do
      transaction = :transaction |> insert(type: 0x79, to_address: nil, r: 0, s: 0, v: 0) |> with_block()
      payer = insert(:address)
      {:ok, payer_data} = Data.cast(to_string(payer.hash))

      insert(:eip_8430_transaction,
        transaction: transaction,
        has_named_sender: true,
        nonce_key: 5,
        valid_after: 0,
        valid_before: 0x1A1C2B2A0B1,
        metadata: %Data{bytes: <<0xAB, 0xCD>>},
        payer_type: :named,
        payer: payer_data,
        sender_auth: %Data{bytes: <<1, 2>>},
        payer_auth: %Data{bytes: <<3>>},
        account_changes: [%{"type" => "0x1"}]
      )

      assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

      assert rendered_transaction["type"] == "0x79"
      assert rendered_transaction["to"] == nil

      for key <- ~w(r s v yParity accessList) do
        refute Map.has_key?(rendered_transaction, key)
      end

      assert rendered_transaction["sender"] == transaction.from_address_hash
      assert rendered_transaction["nonceKey"] == "0x5"
      assert rendered_transaction["validAfter"] == "0x0"
      assert rendered_transaction["validBefore"] == "0x1a1c2b2a0b1"
      assert to_string(rendered_transaction["metadata"]) == "0xabcd"
      assert to_string(rendered_transaction["payer"]) == to_string(payer.hash)
      assert to_string(rendered_transaction["senderAuth"]) == "0x0102"
      assert to_string(rendered_transaction["payerAuth"]) == "0x03"
      assert rendered_transaction["accountChanges"] == [%{"type" => "0x1"}]
    end

    test "renders null for an empty sender and for nil values of an EIP-8430 transaction" do
      transaction = :transaction |> insert(type: 0x79, to_address: nil, r: 0, s: 0, v: 0) |> with_block()

      insert(:eip_8430_transaction,
        transaction: transaction,
        has_named_sender: false,
        metadata: nil,
        payer_type: :self,
        payer: nil,
        sender_auth: %Data{bytes: <<1, 2>>},
        payer_auth: nil,
        account_changes: nil
      )

      assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

      # `sender_auth` is not in the list, because the database does not accept
      # `NULL` in this column.
      for key <- ~w(sender metadata payer payerAuth accountChanges) do
        assert Map.has_key?(rendered_transaction, key)
        assert rendered_transaction[key] == nil
      end

      assert to_string(rendered_transaction["senderAuth"]) == "0x0102"

      assert rendered_transaction["nonceKey"] == "0x0"
    end

    test "renders an EIP-8430 transaction without a row" do
      transaction = :transaction |> insert(type: 0x79, to_address: nil, r: 0, s: 0, v: 0) |> with_block()

      assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

      assert rendered_transaction["type"] == "0x79"

      for key <- ~w(r s v yParity accessList) do
        refute Map.has_key?(rendered_transaction, key)
      end

      for key <- ~w(sender nonceKey validAfter validBefore metadata payer senderAuth payerAuth accountChanges) do
        refute Map.has_key?(rendered_transaction, key)
      end
    end

    test "renders the signature fields of a transaction of a different type" do
      transaction = :transaction |> insert(type: 2) |> with_block()

      assert {:ok, rendered_transaction} = EthRPC.eth_get_transaction_by_hash(to_string(transaction.hash))

      for key <- ~w(r s v yParity accessList) do
        assert Map.has_key?(rendered_transaction, key)
      end

      refute Map.has_key?(rendered_transaction, "nonceKey")
    end
  end

  describe "eth_getTransactionReceipt" do
    test "renders payer, committedPhases and metadata of an EIP-8430 transaction" do
      transaction =
        :transaction |> insert(type: 0x79, to_address: nil) |> with_block(status: :ok)

      resolved_payer = insert(:address)

      insert(:eip_8430_transaction,
        transaction: transaction,
        metadata: %Data{bytes: <<0xAB, 0xCD>>},
        resolved_payer_address_hash: resolved_payer.hash,
        committed_phases_count: 3
      )

      assert {:ok, receipt} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))

      assert receipt["type"] == "0x79"
      assert receipt["payer"] == resolved_payer.hash
      assert receipt["committedPhases"] == "0x3"
      assert to_string(receipt["metadata"]) == "0xabcd"
    end

    test "renders no metadata key for an empty metadata of an EIP-8430 transaction" do
      transaction =
        :transaction |> insert(type: 0x79, to_address: nil) |> with_block(status: :ok)

      insert(:eip_8430_transaction, transaction: transaction, metadata: %Data{bytes: <<>>})

      assert {:ok, receipt} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))

      assert Map.has_key?(receipt, "payer")
      assert Map.has_key?(receipt, "committedPhases")
      refute Map.has_key?(receipt, "metadata")
    end

    test "renders the receipt of an EIP-8430 transaction without a row" do
      transaction =
        :transaction |> insert(type: 0x79, to_address: nil) |> with_block(status: :ok)

      assert {:ok, receipt} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))

      assert receipt["type"] == "0x79"

      for key <- ~w(payer committedPhases metadata) do
        refute Map.has_key?(receipt, key)
      end
    end

    test "returns null for a new pending transaction" do
      transaction = insert(:transaction)

      assert {:ok, nil} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))
    end

    test "returns null for an EIP-8430 transaction that became pending after a reorg" do
      # A reorg sets the receipt values of the row to `NULL`, but a concurrent
      # import of the lost block can write them again.
      transaction = insert(:transaction, type: 0x79, to_address: nil)

      insert(:eip_8430_transaction,
        transaction: transaction,
        resolved_payer_address_hash: insert(:address).hash,
        committed_phases_count: 3
      )

      assert {:ok, nil} = EthRPC.eth_get_transaction_receipt(to_string(transaction.hash))
    end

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

      assert Enum.map(rendered_log["topics"], &to_string/1) == [
               @first_topic_hex_string,
               @second_topic_hex_string,
               @third_topic_hex_string,
               @fourth_topic_hex_string
             ]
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
