# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Arbitrum.Utils.RpcTest do
  use EthereumJSONRPC.Case, async: false

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Mox

  alias Indexer.Fetcher.Arbitrum.Utils.Rpc

  @block_hash "0xbb9577aef7eae2c284a2efdef915d6e0ca1213f6a0e18f8d0cbf3b4ee2c08ed2"
  @transaction_hash "0x0ca6110d1a4c84c443180831d9a3aa03e1c11ed791f3d997c04fe13955ad197d"

  setup :verify_on_exit!

  setup %{json_rpc_named_arguments: json_rpc_named_arguments} do
    %{json_rpc_named_arguments: Keyword.put(json_rpc_named_arguments, :transport, EthereumJSONRPC.Mox)}
  end

  describe "get_block_number_by_hash/2" do
    test "returns the number of a block which the node has", %{json_rpc_named_arguments: json_rpc_named_arguments} do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn %{method: "eth_getBlockByHash", params: [@block_hash, false]},
                                                _options ->
        {:ok, %{"number" => "0xc2a7b8f"}}
      end)

      assert Rpc.get_block_number_by_hash(@block_hash, json_rpc_named_arguments) == {:ok, 204_110_735}
    end

    # The node answers `null`: it has no block with this hash. This answer is a
    # result and not a failure. Mox allows one request, so a second request
    # fails the test.
    test "returns at once when the node has no block with the hash", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn %{method: "eth_getBlockByHash", params: [@block_hash, false]},
                                                   _options ->
        {:ok, nil}
      end)

      assert Rpc.get_block_number_by_hash(@block_hash, json_rpc_named_arguments) == {:error, :not_found}
    end

    # The first request fails in the transport, and the second request gives the
    # block. The function waits 3 seconds before the second request, so this
    # test takes 3 seconds.
    test "sends the request again after a transport error", %{json_rpc_named_arguments: json_rpc_named_arguments} do
      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn %{method: "eth_getBlockByHash"}, _options -> {:error, :timeout} end)
      |> expect(:json_rpc, fn %{method: "eth_getBlockByHash"}, _options -> {:ok, %{"number" => "0xa"}} end)

      log =
        capture_log(fn ->
          assert Rpc.get_block_number_by_hash(@block_hash, json_rpc_named_arguments) == {:ok, 10}
        end)

      assert log =~ "Retrying..."
    end
  end

  describe "get_block_hash_by_number/2" do
    test "returns the hash of a block which the node has", %{json_rpc_named_arguments: json_rpc_named_arguments} do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn %{method: "eth_getBlockByNumber", params: ["0xA", false]}, _options ->
        {:ok, %{"number" => "0xA", "hash" => @block_hash}}
      end)

      assert Rpc.get_block_hash_by_number(10, json_rpc_named_arguments) == {:ok, @block_hash}
    end

    test "returns :not_found when the node has no block with the number", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn %{method: "eth_getBlockByNumber"}, _options -> {:ok, nil} end)

      assert Rpc.get_block_hash_by_number(10, json_rpc_named_arguments) == {:error, :not_found}
    end

    test "returns the error of a failed request without a second request", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn %{method: "eth_getBlockByNumber"}, _options ->
        {:error, :timeout}
      end)

      assert Rpc.get_block_hash_by_number(10, json_rpc_named_arguments) == {:error, :timeout}
    end
  end

  describe "get_transaction_receipt/2" do
    test "returns the receipt of a transaction which the node has", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      receipt = %{"transactionHash" => @transaction_hash, "logs" => []}

      expect(EthereumJSONRPC.Mox, :json_rpc, fn %{method: "eth_getTransactionReceipt", params: [@transaction_hash]},
                                                _options ->
        {:ok, receipt}
      end)

      assert Rpc.get_transaction_receipt(@transaction_hash, json_rpc_named_arguments) == {:ok, receipt}
    end

    test "returns :not_found when the node has no receipt for the hash", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn %{method: "eth_getTransactionReceipt"}, _options -> {:ok, nil} end)

      assert Rpc.get_transaction_receipt(@transaction_hash, json_rpc_named_arguments) == {:error, :not_found}
    end
  end
end
