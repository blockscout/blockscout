# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.CloneWithImmutableArguments do
  @moduledoc """
  Module for fetching proxy implementation from clone contracts with immutable arguments.
  Supports wighawag (https://github.com/wighawag/clones-with-immutable-args),
  solady (https://github.com/Vectorized/solady/blob/main/src/utils/LibClone.sol) and
  OpenZeppelin (https://github.com/OpenZeppelin/openzeppelin-contracts/blob/master/contracts/proxy/Clones.sol) variants.
  """

  alias Explorer.Chain.Hash
  alias Explorer.Chain.SmartContract.Proxy.ResolverBehaviour

  @behaviour ResolverBehaviour

  @impl true
  def quick_resolve_implementations(proxy_address, _proxy_type) do
    case proxy_address.contract_code && proxy_address.contract_code.bytes do
      # wighawag variant: https://github.com/wighawag/clones-with-immutable-args/blob/196f1ecc6485c1bf2d41677fa01d3df4927ff9ce/src/ClonesWithImmutableArgs.sol
      # The whole 55-byte runtime code is matched, including the tail after the template address: everything
      # past it is the immutable arguments data, which is never executed. Matching the prefix only would
      # accept bytecode that discards the template address and delegates to another contract.
      <<0x3D3D3D3D363D3D3761::9-unit(8), extra_length::2-bytes, 0x603736393661::6-unit(8), extra_length::2-bytes,
        0x013D73::3-unit(8), template_address::20-bytes, 0x5AF43D3D93803E603557FD5BF3::13-unit(8), _::binary>> ->
        {:ok, template_address_hash} = Hash.Address.cast(template_address)
        {:ok, [template_address_hash]}

      # solady variant: https://github.com/Vectorized/solady/blob/main/src/utils/LibClone.sol#L620
      <<0x363D3D373D3D3D363D73::10-unit(8), template_address::20-bytes, 0x5AF43D3D93803E602A57FD5BF3::13-unit(8),
        _::binary>> ->
        {:ok, template_address_hash} = Hash.Address.cast(template_address)
        {:ok, [template_address_hash]}

      # OpenZeppelin variant: https://github.com/OpenZeppelin/openzeppelin-contracts/blob/v5.1.0/contracts/proxy/Clones.sol
      # (cloneWithImmutableArgs, cloneDeterministicWithImmutableArgs): the standard EIP-1167 runtime code followed by the
      # immutable arguments, which come after RETURN/REVERT and are never executed. At least one byte of arguments is
      # required, so that a plain EIP-1167 clone keeps resolving as :eip1167.
      <<0x363D3D373D3D3D363D73::10-unit(8), template_address::20-bytes, 0x5AF43D82803E903D91602B57FD5BF3::15-unit(8),
        _::8, _::binary>> ->
        {:ok, template_address_hash} = Hash.Address.cast(template_address)
        {:ok, [template_address_hash]}

      _ ->
        nil
    end
  end
end
