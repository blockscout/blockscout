# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.BridgedTokenTest do
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper,
    bridged_tokens_enabled: [:explorer, [Explorer.Chain.BridgedToken, :enabled]]

  import Mox

  alias Explorer.Chain.BridgedToken

  setup :verify_on_exit!
  setup :set_mox_global

  describe "decode_contract_integer_response/1" do
    test "decodes a well-formed hex-encoded integer response" do
      assert BridgedToken.decode_contract_integer_response("0x64") == 100
    end

    test "decodes a full 32-byte ABI-encoded word" do
      assert BridgedToken.decode_contract_integer_response(
               "0x" <> String.pad_leading("2a", 64, "0")
             ) == 42
    end

    test "decodes uppercase hex digits" do
      assert BridgedToken.decode_contract_integer_response("0xFF") == 255
    end

    test "returns nil for a non-0x response" do
      assert BridgedToken.decode_contract_integer_response("garbage") == nil
    end

    test "returns nil for a non-binary response" do
      assert BridgedToken.decode_contract_integer_response(nil) == nil
    end

    test "returns nil for an empty 0x response instead of raising" do
      assert BridgedToken.decode_contract_integer_response("0x") == nil
    end

    test "returns nil for a 0x response with non-hex payload instead of raising" do
      assert BridgedToken.decode_contract_integer_response("0xzz") == nil
    end

    test "returns nil for a partially-hex response instead of accepting the valid-looking prefix" do
      assert BridgedToken.decode_contract_integer_response("0x64garbage") == nil
    end

    test "returns nil for a signed hex payload instead of a negative integer" do
      assert BridgedToken.decode_contract_integer_response("0x-1f") == nil
    end
  end

  # the flow tests insert into `bridged_tokens`, which is created by the
  # `Explorer.Repo.BridgedTokens` migrations only when BRIDGED_TOKENS_ENABLED
  # is set at compile time; in the default build the table does not exist, so
  # the whole block is compiled out
  if @bridged_tokens_enabled do
    import ExUnit.CaptureLog

    alias Explorer.Chain.Token
    alias Explorer.Repo

    # keccak 256 from bridgeContract()
    @bridge_contract_signature "0xcd596583"
    # keccak 256 from destinationChainId()
    @destination_chain_id_signature "0xb0750611"
    # keccak 256 from erc677token()
    @erc677_token_signature "0x18d8f9c9"
    # keccak 256 from mediatorContractOnOtherSide()
    @foreign_mediator_signature "0x871c0760"

    describe "process_amb_tokens/0" do
      setup do
        initial_bridged_token_config = Application.get_env(:explorer, BridgedToken)

        initial_json_rpc_named_arguments =
          Application.get_env(:explorer, :json_rpc_named_arguments)

        Application.put_env(
          :explorer,
          :json_rpc_named_arguments,
          Keyword.merge(initial_json_rpc_named_arguments || [],
            transport: EthereumJSONRPC.Mox,
            transport_options: [method_to_url: []]
          )
        )

        on_exit(fn ->
          restore_env(:explorer, BridgedToken, initial_bridged_token_config)
          restore_env(:explorer, :json_rpc_named_arguments, initial_json_rpc_named_arguments)
        end)

        %{initial_bridged_token_config: initial_bridged_token_config}
      end

      test "skips a mediator whose bridge returns an undecodable destinationChainId instead of crashing",
           %{
             initial_bridged_token_config: initial_bridged_token_config
           } do
        bad_mediator = "0x1000000000000000000000000000000000000001"
        bad_bridge = "0x3000000000000000000000000000000000000003"

        put_bridged_token_env(initial_bridged_token_config, bad_mediator)

        responses = %{
          {@bridge_contract_signature, bad_mediator} => padded_address_response(bad_bridge),
          # empty return data: the bridge contract does not implement destinationChainId()
          {@destination_chain_id_signature, bad_bridge} => "0x"
        }

        expect_eth_calls(responses, 2)

        # `process_amb_tokens/0` always returns `:ok` and rescues any exception
        # silently, so assert the skip warning to tell the clean skip path apart
        # from a rescued crash
        log =
          capture_log(fn ->
            assert BridgedToken.process_amb_tokens() == :ok
          end)

        assert log =~
                 "could not decode destinationChainId() for AMB mediator #{bad_mediator}, skipping it"

        assert Repo.all(BridgedToken) == []
      end

      test "processes the remaining mediators after one with an undecodable destinationChainId",
           %{
             initial_bridged_token_config: initial_bridged_token_config
           } do
        token = insert(:token)
        home_token = to_string(token.contract_address_hash)

        bad_mediator = "0x1000000000000000000000000000000000000001"
        bad_bridge = "0x3000000000000000000000000000000000000003"
        good_mediator = "0x2000000000000000000000000000000000000002"
        good_bridge = "0x4000000000000000000000000000000000000004"
        foreign_mediator = "0x5000000000000000000000000000000000000005"
        foreign_token = "0x6000000000000000000000000000000000000006"

        put_bridged_token_env(initial_bridged_token_config, "#{bad_mediator},#{good_mediator}")

        responses = %{
          {@bridge_contract_signature, bad_mediator} => padded_address_response(bad_bridge),
          {@destination_chain_id_signature, bad_bridge} => "0x",
          {@bridge_contract_signature, good_mediator} => padded_address_response(good_bridge),
          {@destination_chain_id_signature, good_bridge} =>
            "0x" <> String.pad_leading("2a", 64, "0"),
          {@erc677_token_signature, good_mediator} => padded_address_response(home_token),
          {@foreign_mediator_signature, good_mediator} =>
            padded_address_response(foreign_mediator),
          {@erc677_token_signature, foreign_mediator} => padded_address_response(foreign_token)
        }

        expect_eth_calls(responses, 7)

        assert BridgedToken.process_amb_tokens() == :ok

        assert [bridged_token] = Repo.all(BridgedToken)
        assert bridged_token.home_token_contract_address_hash == token.contract_address_hash
        assert Decimal.compare(bridged_token.foreign_chain_id, 42) == :eq
        assert to_string(bridged_token.foreign_token_contract_address_hash) == foreign_token
        assert bridged_token.type == "amb"

        assert Repo.get(Token, token.contract_address_hash).bridged == true
      end
    end

    defp put_bridged_token_env(initial_config, amb_bridge_mediators) do
      Application.put_env(
        :explorer,
        BridgedToken,
        Keyword.merge(initial_config || [],
          amb_bridge_mediators: amb_bridge_mediators,
          foreign_json_rpc: "http://foreign.test"
        )
      )
    end

    defp expect_eth_calls(responses, count) do
      expect(EthereumJSONRPC.Mox, :json_rpc, count, fn %{
                                                         method: "eth_call",
                                                         params: [%{data: data, to: to}, _block]
                                                       },
                                                       _options ->
        {:ok, Map.fetch!(responses, {data, to})}
      end)
    end

    defp padded_address_response("0x" <> address), do: "0x000000000000000000000000" <> address

    defp restore_env(app, key, nil), do: Application.delete_env(app, key)
    defp restore_env(app, key, value), do: Application.put_env(app, key, value)
  end
end
