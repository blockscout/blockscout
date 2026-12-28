# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Transform.AddressTokenBalances do
  @moduledoc """
  Extracts `Explorer.Address.TokenBalance` params from other schema's params.
  """

  import Explorer.Chain.SmartContract, only: [burn_address_hash_string: 0]

  alias Explorer.Chain.Address.CurrentTokenBalance

  @fungible_token_types CurrentTokenBalance.fungible_token_types()

  def params_set(%{} = import_options) do
    Enum.reduce(import_options, MapSet.new(), &reducer/2)
  end

  defp reducer({:token_transfers_params, token_transfers_params}, initial) when is_list(token_transfers_params) do
    token_transfers_params
    |> Enum.reduce(initial, fn
      # ERC-1155 balances are tracked per token id only, so `Transfer` events
      # without ids emitted by ERC-1155 contracts can't produce a balance
      %{token_ids: token_ids, token: %{type: "ERC-1155"}}, acc when token_ids in [nil, []] ->
        acc

      %{
        block_number: block_number,
        from_address_hash: from_address_hash,
        to_address_hash: to_address_hash,
        token_contract_address_hash: token_contract_address_hash,
        token_ids: token_ids,
        token: %{type: token_type}
      },
      acc
      when is_integer(block_number) and is_binary(from_address_hash) and
             is_binary(to_address_hash) and is_binary(token_contract_address_hash) ->
        sanitized_token_ids =
          if is_nil(token_ids) || (is_list(token_ids) && Enum.empty?(token_ids)), do: [nil], else: token_ids

        Enum.reduce(sanitized_token_ids, acc, fn id, sub_acc ->
          sub_acc
          |> add_token_balance_address(from_address_hash, token_contract_address_hash, id, token_type, block_number)
          |> add_token_balance_address(to_address_hash, token_contract_address_hash, id, token_type, block_number)
        end)
    end)
  end

  # The zero address balance of a fungible token is the amount sent there without
  # lowering `totalSupply()`, so it is indexed to report burned supply. NFT
  # contracts usually revert on `balanceOf(0x0)`, so the zero address is skipped
  # for them.
  defp add_token_balance_address(map_set, unquote(burn_address_hash_string()), _, _, token_type, _)
       when token_type not in @fungible_token_types,
       do: map_set

  defp add_token_balance_address(map_set, address, token_contract_address, token_id, token_type, block_number) do
    MapSet.put(map_set, %{
      address_hash: address,
      token_contract_address_hash: token_contract_address,
      block_number: block_number,
      token_id: token_id,
      token_type: token_type
    })
  end
end
