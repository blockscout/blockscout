# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Transform.AddressTokenBalancesTest do
  use ExUnit.Case, async: true

  alias Explorer.Factory
  alias Indexer.Transform.AddressTokenBalances

  describe "params_set/1" do
    test "with token transfer extract from_address, to_address, and token_contract_address_hash" do
      block_number = 1

      from_address_hash =
        Factory.address_hash()
        |> to_string()

      to_address_hash =
        Factory.address_hash()
        |> to_string()

      token_contract_address_hash =
        Factory.address_hash()
        |> to_string()

      token_transfer_params = %{
        block_number: block_number,
        from_address_hash: from_address_hash,
        to_address_hash: to_address_hash,
        token_contract_address_hash: token_contract_address_hash,
        token_ids: nil,
        token_type: "ERC-20",
        token: %{type: "ERC-20"}
      }

      params_set = AddressTokenBalances.params_set(%{token_transfers_params: [token_transfer_params]})

      assert MapSet.size(params_set) == 2
      assert %{address_hash: from_address_hash, block_number: block_number}
      assert %{address_hash: to_address_hash, block_number: block_number}
      assert %{address_hash: token_contract_address_hash, block_number: block_number}
    end

    test "does set params when the from_address_hash is the burn address for the Token ERC-721" do
      block_number = 1
      from_address_hash = "0x0000000000000000000000000000000000000000"
      to_address_hash = "0x5b8410f67eb8040bb1cd1e8a4ff9d5f6ce678a15"
      token_contract_address_hash = "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc"

      token_transfer_params = %{
        block_number: block_number,
        from_address_hash: from_address_hash,
        to_address_hash: to_address_hash,
        token_contract_address_hash: token_contract_address_hash,
        token_type: "ERC-721",
        token: %{type: "ERC-721"},
        token_ids: nil
      }

      params_set = AddressTokenBalances.params_set(%{token_transfers_params: [token_transfer_params]})

      assert params_set ==
               MapSet.new([
                 %{
                   address_hash: "0x5b8410f67eb8040bb1cd1e8a4ff9d5f6ce678a15",
                   block_number: 1,
                   token_contract_address_hash: "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc",
                   token_id: nil,
                   token_type: "ERC-721"
                 }
               ])
    end

    test "does set params when the to_address_hash is the burn address for the Token ERC-721" do
      block_number = 1
      from_address_hash = "0x5b8410f67eb8040bb1cd1e8a4ff9d5f6ce678a15"
      to_address_hash = "0x0000000000000000000000000000000000000000"
      token_contract_address_hash = "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc"

      token_transfer_params = %{
        block_number: block_number,
        from_address_hash: from_address_hash,
        to_address_hash: to_address_hash,
        token_contract_address_hash: token_contract_address_hash,
        token_type: "ERC-721",
        token: %{type: "ERC-1155"},
        token_ids: [1]
      }

      params_set = AddressTokenBalances.params_set(%{token_transfers_params: [token_transfer_params]})

      assert params_set ==
               MapSet.new([
                 %{
                   address_hash: "0x5b8410f67eb8040bb1cd1e8a4ff9d5f6ce678a15",
                   block_number: 1,
                   token_contract_address_hash: "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc",
                   token_id: 1,
                   token_type: "ERC-1155"
                 }
               ])
    end

    for token_type <- ["ERC-20", "ERC-8056"] do
      test "keeps the burn address for the fungible token #{token_type}" do
        token_transfer_params = %{
          block_number: 1,
          from_address_hash: "0x5b8410f67eb8040bb1cd1e8a4ff9d5f6ce678a15",
          to_address_hash: "0x0000000000000000000000000000000000000000",
          token_contract_address_hash: "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc",
          token_type: unquote(token_type),
          token: %{type: unquote(token_type)},
          token_ids: nil
        }

        params_set = AddressTokenBalances.params_set(%{token_transfers_params: [token_transfer_params]})

        assert params_set ==
                 MapSet.new([
                   %{
                     address_hash: "0x5b8410f67eb8040bb1cd1e8a4ff9d5f6ce678a15",
                     block_number: 1,
                     token_contract_address_hash: "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc",
                     token_id: nil,
                     token_type: unquote(token_type)
                   },
                   %{
                     address_hash: "0x0000000000000000000000000000000000000000",
                     block_number: 1,
                     token_contract_address_hash: "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc",
                     token_id: nil,
                     token_type: unquote(token_type)
                   }
                 ])
      end
    end

    test "skips transfers without token ids for the Token ERC-1155" do
      token_transfer_params = %{
        block_number: 1,
        from_address_hash: "0x5b8410f67eb8040bb1cd1e8a4ff9d5f6ce678a15",
        to_address_hash: "0x9a2ab4c5f4b9f0f9d6c5e4b3a2918273645f0e1d",
        token_contract_address_hash: "0xe18035bf8712672935fdb4e5e431b1a0183d2dfc",
        token_type: "ERC-20",
        token: %{type: "ERC-1155"}
      }

      other_token_types = ["ERC-20", "ERC-404"]

      other_token_transfers_params =
        for type <- other_token_types, do: Map.merge(token_transfer_params, %{token_ids: nil, token: %{type: type}})

      params_set =
        AddressTokenBalances.params_set(%{
          token_transfers_params:
            other_token_transfers_params ++
              [
                Map.put(token_transfer_params, :token_ids, nil),
                Map.put(token_transfer_params, :token_ids, [])
              ]
        })

      assert MapSet.new(params_set, &{&1.token_type, &1.address_hash}) ==
               MapSet.new(
                 for type <- other_token_types,
                     address_hash <- [token_transfer_params.from_address_hash, token_transfer_params.to_address_hash],
                     do: {type, address_hash}
               )
    end
  end
end
