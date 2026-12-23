# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.ArbitrumTest do
  use ExUnit.Case, async: true

  import Mox

  alias EthereumJSONRPC.Arbitrum

  setup :verify_on_exit!

  # The data of the `AssertionCreated` event of the assertion
  # 0x89afd1f0eecaca6bd0d9ea71efef1dfad56bd650481bb7b7a598ef4fcc409f60, in the
  # Sepolia transaction
  # 0x05571c81709982836aba423f726250afa04a372f916b3d10770db3d907888cec. The Rollup
  # contract of Arbitrum Sepolia (BoLD protocol) emitted it. The rollup block hash
  # of its after-state is not on the rollup chain.
  @assertion_created_data "0x" <>
                            "1214cdc19b5ff60455d0e6d1b94d60e30063345b0a45ba5999abaf21c9b34ac7" <>
                            "ba226173f98d04a9c9116bd8b12b87ebfafd0ff861ebc502c0d47946b48a17e2" <>
                            "db698a2576298f25448bc092e52cf13b1e24141c997135d70f217d674bbeb69a" <>
                            "000000000000000000000000000000000000000000000001f399b1438a100000" <>
                            "000000000000000000000000c60b56ff6aab3fe8b9bd70040fe9e95a26258b4c" <>
                            "0000000000000000000000000000000000000000000000000000000000000014" <>
                            "00000000000000000000000000000000000000000000000000000000000933fa" <>
                            "a3ef8a2c3e8ba8acf9d99e8335867ab6b425ae70fcfc0db54ba35caea347fc66" <>
                            "d97ccfcda2a66e1aadc4397d7dfdfd6b5f60239b4215dc352834b69041cd9470" <>
                            "00000000000000000000000000000000000000000000000000000000000933f5" <>
                            "0000000000000000000000000000000000000000000000000000000000000000" <>
                            "0000000000000000000000000000000000000000000000000000000000000001" <>
                            "509d3a840bcc4747544ae2e7f25c6aee754416243aa8eecff9c66548138ee1e1" <>
                            "bb9577aef7eae2c284a2efdef915d6e0ca1213f6a0e18f8d0cbf3b4ee2c08ed2" <>
                            "d97ccfcda2a66e1aadc4397d7dfdfd6b5f60239b4215dc352834b69041cd9470" <>
                            "00000000000000000000000000000000000000000000000000000000000933fa" <>
                            "0000000000000000000000000000000000000000000000000000000000000000" <>
                            "0000000000000000000000000000000000000000000000000000000000000001" <>
                            "ea5ef9d514f2b42e8aab99a4b6fdc2293304a4a9b2ed95134fe6e304fcfa496e" <>
                            "0b3d99da8757477b6ee1ce0e03c3f8501a8a1af3ffa63488d708f54ee1511b72" <>
                            "00000000000000000000000000000000000000000000000000000000000933fd" <>
                            "db698a2576298f25448bc092e52cf13b1e24141c997135d70f217d674bbeb69a" <>
                            "000000000000000000000000000000000000000000000001f399b1438a100000" <>
                            "000000000000000000000000c60b56ff6aab3fe8b9bd70040fe9e95a26258b4c" <>
                            "0000000000000000000000000000000000000000000000000000000000000014"

  # The data of the `NodeCreated` event of the rollup node 17824, in the Ethereum
  # transaction 0xf389dc8049812d63f98b352df77afc44020658cbf76000d8d1175bbb59582edb.
  # The Rollup contract of Arbitrum One emitted it before the BoLD upgrade.
  @node_created_data "0x" <>
                       "4198757ae8ae12bcb0ed995ce637d46795e27c9c926f757154945e0b16b91bd5" <>
                       "94ed25562b461619a09fdab9dda005ea5b680318a80db068dc021fef0aa4e340" <>
                       "67dce90fb291e46368b819b5eeee3c8e38ab0e5e9ad79e87893b7d9bd19581e6" <>
                       "00000000000000000000000000000000000000000000000000000000000af622" <>
                       "0000000000000000000000000000000000000000000000000000000000000000" <>
                       "0000000000000000000000000000000000000000000000000000000000000001" <>
                       "1262e9e4241e37fcde4982663a63d64316bfab5a2e2e31f3046fc2ea41caed8c" <>
                       "256d3033b4910b3ed874675bee722799506d27c5754cfe1c81c37d8920033cd9" <>
                       "00000000000000000000000000000000000000000000000000000000000af63b" <>
                       "0000000000000000000000000000000000000000000000000000000000000000" <>
                       "0000000000000000000000000000000000000000000000000000000000000001" <>
                       "000000000000000000000000000000000000000000000000000000000000385d" <>
                       "6f023c02a3a49634a61fa5b8abc2f98213a5155e9874284bac5240acf6336dfb" <>
                       "184884e1eb9fefdc158f6c8ac912bb183bf3cf83f0090317e0bc4ac5860baa39" <>
                       "00000000000000000000000000000000000000000000000000000000000af63b"

  @rollup_address "0x042b2e6c5e99d4c521bd49beed5e99651d9b0cf4"
  @get_node_creation_block_for_log_lookup_selector "0xf63a434a"
  @get_assertion_creation_block_for_log_lookup_selector "0x13c56ca7"

  # Raw 20-byte binaries as the ABI decoder returns them for the `address` type.
  @caller_starting_with_0x3078 Base.decode16!("3078727d4c7fb6619873320688dff66af82346b2", case: :lower)
  @caller_starting_with_0x30 Base.decode16!("30aa727d4c7fb6619873320688dff66af82346b2", case: :lower)
  @caller_with_leading_zero_bytes Base.decode16!("0000007d4c7fb6619873320688dff66af82346b2", case: :lower)

  describe "value_to_address/1" do
    test "hex-encodes a raw 20-byte caller whose first bytes are 0x30 0x78 (ASCII \"0x\")" do
      assert Arbitrum.value_to_address(@caller_starting_with_0x3078) ==
               "0x3078727d4c7fb6619873320688dff66af82346b2"
    end

    test "hex-encodes a raw 20-byte caller whose first byte is 0x30 (ASCII \"0\")" do
      assert Arbitrum.value_to_address(@caller_starting_with_0x30) ==
               "0x30aa727d4c7fb6619873320688dff66af82346b2"
    end

    test "keeps leading zero bytes of a raw 20-byte caller" do
      assert Arbitrum.value_to_address(@caller_with_leading_zero_bytes) ==
               "0x0000007d4c7fb6619873320688dff66af82346b2"
    end

    test "extracts the address from a 32-byte 0x-prefixed topic string" do
      topic = "0x" <> String.duplicate("0", 24) <> "3078727d4c7fb6619873320688dff66af82346b2"

      assert Arbitrum.value_to_address(topic) == "0x3078727d4c7fb6619873320688dff66af82346b2"
    end

    test "keeps a 0x-prefixed 40-digit address string as is" do
      assert Arbitrum.value_to_address("0x3078727d4c7fb6619873320688dff66af82346b2") ==
               "0x3078727d4c7fb6619873320688dff66af82346b2"
    end

    test "treats any 20-byte binary as raw bytes, even one that reads as a short 0x string" do
      # "0x" plus 18 hex digits is 20 bytes long, the same size as a raw address.
      # A raw address can legitimately start with the bytes 0x30 0x78 (ASCII "0x"),
      # so the content of a 20-byte binary is never inspected: it is always hex-encoded.
      # Supported 0x-prefixed strings have 40 or 64 digits and are 42 or 66 bytes long.
      short_string = "0x" <> String.duplicate("a", 18)

      assert Arbitrum.value_to_address(short_string) == "0x" <> Base.encode16(short_string, case: :lower)
    end

    test "raises for a binary that is neither 20 bytes long nor a 0x-prefixed 40- or 64-digit string" do
      assert_raise FunctionClauseError, fn -> Arbitrum.value_to_address("abc") end
      assert_raise FunctionClauseError, fn -> Arbitrum.value_to_address("0xabc") end
      assert_raise FunctionClauseError, fn -> Arbitrum.value_to_address(<<1::152>>) end
    end
  end

  describe "l2_to_l1_event_parse/1" do
    test "returns a valid caller address when the raw caller starts with 0x3078" do
      destination = "de57d68a1f7bf4b26dc0b6b2e9f84b67e20e8b4f"
      message_id = 8_290_647

      event = build_l2_to_l1_event(@caller_starting_with_0x3078, destination, message_id)

      fields = Arbitrum.l2_to_l1_event_parse(event)

      assert fields.caller == "0x3078727d4c7fb6619873320688dff66af82346b2"
      assert fields.destination == "0x" <> destination
      assert fields.message_id == message_id
      assert fields.arb_block_number == 23_771_343
      assert fields.eth_block_number == 7_500_000
      assert fields.timestamp == 1_752_214_129
      assert fields.callvalue == 1_000
      assert fields.data == <<1, 2, 3>>
    end

    test "returns a valid caller address when the raw caller has leading zero bytes" do
      destination = "de57d68a1f7bf4b26dc0b6b2e9f84b67e20e8b4f"

      event = build_l2_to_l1_event(@caller_with_leading_zero_bytes, destination, 1)

      fields = Arbitrum.l2_to_l1_event_parse(event)

      assert fields.caller == "0x0000007d4c7fb6619873320688dff66af82346b2"
    end
  end

  describe "assertion_created_event_parse/1" do
    test "extracts the state of the rollup after the assertion from real event data" do
      assert Arbitrum.assertion_created_event_parse(%{"data" => @assertion_created_data}) == %{
               rollup_block_hash: "0xbb9577aef7eae2c284a2efdef915d6e0ca1213f6a0e18f8d0cbf3b4ee2c08ed2",
               send_root: "0xd97ccfcda2a66e1aadc4397d7dfdfd6b5f60239b4215dc352834b69041cd9470",
               batch_number: 603_130,
               position_in_batch: 0
             }
    end
  end

  describe "node_created_event_parse/1" do
    test "extracts the state of the rollup after the node from real event data" do
      assert Arbitrum.node_created_event_parse(%{"data" => @node_created_data}) == %{
               rollup_block_hash: "0x1262e9e4241e37fcde4982663a63d64316bfab5a2e2e31f3046fc2ea41caed8c",
               send_root: "0x256d3033b4910b3ed874675bee722799506d27c5754cfe1c81c37d8920033cd9",
               batch_number: 718_395,
               position_in_batch: 0
             }
    end
  end

  describe "get_node_creation_block_number/3" do
    # A Rollup contract from nitro-contracts v1.1.0 has the function
    # `getNodeCreationBlockForLogLookup`. One call gives the block.
    test "reads the block from getNodeCreationBlockForLogLookup" do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_call", params: [%{data: data}, _]}], _options ->
        assert String.starts_with?(data, @get_node_creation_block_for_log_lookup_selector)
        {:ok, [%{id: id, jsonrpc: "2.0", result: "0x" <> word(21_000_253)}]}
      end)

      assert Arbitrum.get_node_creation_block_number(@rollup_address, 17_824, json_rpc_named_arguments()) ==
               {:ok, 21_000_253}
    end

    # A Rollup contract before nitro-contracts v1.1.0 does not have this
    # function, and the call is reverted. The function returns the error and
    # sends no other request: there is intentionally no fallback to `getNode`.
    test "returns the error when the contract does not have the function" do
      expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn [%{id: id, method: "eth_call", params: [%{data: data}, _]}],
                                                   _options ->
        assert String.starts_with?(data, @get_node_creation_block_for_log_lookup_selector)
        {:ok, [%{id: id, jsonrpc: "2.0", error: %{code: 3, message: "execution reverted"}}]}
      end)

      assert Arbitrum.get_node_creation_block_number(@rollup_address, 17_824, json_rpc_named_arguments()) ==
               {:error, :contract_failure}
    end

    # The RPC nodes word a failure in the contract in different ways. This is
    # the message of Nethermind.
    test "returns :contract_failure for the message of another RPC node" do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_call"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", error: %{code: -32_015, message: "VM execution error"}}]}
      end)

      assert Arbitrum.get_node_creation_block_number(@rollup_address, 17_824, json_rpc_named_arguments()) ==
               {:error, :contract_failure}
    end

    # An error of the RPC node that is not a revert stays as it is. The caller
    # can send the request again later.
    test "returns the error of the RPC node when it is not a revert" do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_call"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", error: %{code: -32_005, message: "limit exceeded"}}]}
      end)

      assert Arbitrum.get_node_creation_block_number(@rollup_address, 17_824, json_rpc_named_arguments()) ==
               {:error, "(-32005) limit exceeded"}
    end

    # A failed request gives an error without the code of the RPC node.
    test "returns the error of a failed request" do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{method: "eth_call"}], _options ->
        {:error, :timeout}
      end)

      assert Arbitrum.get_node_creation_block_number(@rollup_address, 17_824, json_rpc_named_arguments()) ==
               {:error, "timeout"}
    end
  end

  describe "get_assertion_creation_block_number/3" do
    test "reads the block from getAssertionCreationBlockForLogLookup" do
      assertion_hash = "0x89afd1f0eecaca6bd0d9ea71efef1dfad56bd650481bb7b7a598ef4fcc409f60"

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_call", params: [%{data: data}, _]}], _options ->
        "0x" <> assertion_hash_without_prefix = assertion_hash
        assert data == @get_assertion_creation_block_for_log_lookup_selector <> assertion_hash_without_prefix
        {:ok, [%{id: id, jsonrpc: "2.0", result: "0x" <> word(9_401_355)}]}
      end)

      assert Arbitrum.get_assertion_creation_block_number(@rollup_address, assertion_hash, json_rpc_named_arguments()) ==
               {:ok, 9_401_355}
    end

    # The contract reverts the call if it does not have the assertion. Some RPC
    # nodes add the data of the revert to the error.
    test "returns :contract_failure when the contract reverts the call" do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_call"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", error: %{code: 3, message: "execution reverted", data: "0x"}}]}
      end)

      assert Arbitrum.get_assertion_creation_block_number(
               @rollup_address,
               "0x89afd1f0eecaca6bd0d9ea71efef1dfad56bd650481bb7b7a598ef4fcc409f60",
               json_rpc_named_arguments()
             ) == {:error, :contract_failure}
    end

    # The raw bytes of this hash start with the ASCII text "0x". The function
    # gives the hash to the encoder as a hex string, so the encoder decodes it
    # one time and does not read the raw bytes as a hex string.
    test "encodes a hash whose raw bytes start with the text 0x" do
      assertion_hash = "0x3078" <> String.duplicate("ab", 30)

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_call", params: [%{data: data}, _]}], _options ->
        "0x" <> assertion_hash_without_prefix = assertion_hash
        assert data == @get_assertion_creation_block_for_log_lookup_selector <> assertion_hash_without_prefix
        {:ok, [%{id: id, jsonrpc: "2.0", result: "0x" <> word(9_401_355)}]}
      end)

      assert Arbitrum.get_assertion_creation_block_number(@rollup_address, assertion_hash, json_rpc_named_arguments()) ==
               {:ok, 9_401_355}
    end
  end

  defp json_rpc_named_arguments do
    [transport: EthereumJSONRPC.Mox, transport_options: []]
  end

  # One 32-byte word of ABI-encoded data with the given integer, in hex.
  defp word(integer), do: integer |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(64, "0")

  # Builds an L2ToL1Tx event map in the shape `l2_to_l1_event_parse/1` expects:
  # ABI-encoded unindexed params in `data`, the left-padded destination in
  # `second_topic`, and the message id (position) in `fourth_topic`.
  defp build_l2_to_l1_event(raw_caller, destination_hex, message_id) do
    data_bin =
      ABI.TypeEncoder.encode_raw(
        [raw_caller, 23_771_343, 7_500_000, 1_752_214_129, 1_000, <<1, 2, 3>>],
        [:address, {:uint, 256}, {:uint, 256}, {:uint, 256}, {:uint, 256}, :bytes],
        :standard
      )

    %{
      data: "0x" <> Base.encode16(data_bin, case: :lower),
      second_topic: "0x" <> String.pad_leading(destination_hex, 64, "0"),
      fourth_topic: "0x" <> String.pad_leading(Integer.to_string(message_id, 16), 64, "0")
    }
  end
end
