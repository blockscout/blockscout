# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.ERC20 do
  @moduledoc """
    Provides ability to interact with ERC20 token contracts directly.
    This module is primarily used in the Arbitrum claiming process to fetch
    L1 token information for withdrawal transactions.

    Currently supports fetching token properties like name, symbol and decimals
    through direct contract calls.

    Some older tokens (for example Maker/MKR) return `bytes32` for `name()` /
    `symbol()` instead of `string`. The ABI below includes both return types so
    decoding can fall back to `bytes32` when the dynamic-string decode fails.

    ## Examples

        iex> EthereumJSONRPC.ERC20.fetch_token_properties(
        ...>   "0xdAC17F958D2ee523a2206206994597C13D831ec7",
        ...>   [:name, :symbol],
        ...>   json_rpc_named_arguments
        ...> )
        %{
          name: "Tether USD",
          symbol: "USDT"
        }

    For more information about the ERC20 standard, see:
    https://eips.ethereum.org/EIPS/eip-20
  """

  alias EthereumJSONRPC.Bytes

  require Logger

  # decimals()
  @selector_decimals "313ce567"
  # name()
  @selector_name "06fdde03"
  # symbol()
  @selector_symbol "95d89b41"
  # `string` variants must come before `bytes32` so `Encoder.decode_result/3`
  # prefers the standard ERC-20 return type when both decode successfully.
  @erc20_contract_abi [
    %{
      "inputs" => [],
      "name" => "decimals",
      "outputs" => [
        %{
          "internalType" => "uint8",
          "name" => "",
          "type" => "uint8"
        }
      ],
      "stateMutability" => "view",
      "type" => "function"
    },
    %{
      "inputs" => [],
      "name" => "name",
      "outputs" => [
        %{
          "internalType" => "string",
          "name" => "",
          "type" => "string"
        }
      ],
      "stateMutability" => "view",
      "type" => "function"
    },
    %{
      "inputs" => [],
      "name" => "name",
      "outputs" => [
        %{
          "internalType" => "bytes32",
          "name" => "",
          "type" => "bytes32"
        }
      ],
      "stateMutability" => "view",
      "type" => "function"
    },
    %{
      "inputs" => [],
      "name" => "symbol",
      "outputs" => [
        %{
          "internalType" => "string",
          "name" => "",
          "type" => "string"
        }
      ],
      "stateMutability" => "view",
      "type" => "function"
    },
    %{
      "inputs" => [],
      "name" => "symbol",
      "outputs" => [
        %{
          "internalType" => "bytes32",
          "name" => "",
          "type" => "bytes32"
        }
      ],
      "stateMutability" => "view",
      "type" => "function"
    }
  ]

  @doc """
    Retrieve minimal ERC20 token properties (name, symbol, decimals) from the contract needed
    for display purposes.

    ## Parameters
    - `token_address`: The address of the token's smart contract.
    - `properties`: A list of token properties to be requested.
    - `json_rpc_named_arguments`: Configuration parameters for the JSON RPC connection.

    ## Returns
    A map with the requested fields containing associated values or nil in case of error.
  """
  @spec fetch_token_properties(
          EthereumJSONRPC.address(),
          [:decimals | :name | :symbol],
          EthereumJSONRPC.json_rpc_named_arguments()
        ) ::
          %{
            optional(:decimals) => non_neg_integer() | nil,
            optional(:name) => binary() | nil,
            optional(:symbol) => binary() | nil
          }
  def fetch_token_properties(
        token_address,
        properties \\ [:decimals, :name, :symbol],
        json_rpc_named_arguments
      ) do
    method_ids =
      properties
      |> map_properties_to_methods()

    method_ids
    |> Enum.map(fn method_id ->
      %{
        contract_address: token_address,
        method_id: method_id,
        args: []
      }
    end)
    |> EthereumJSONRPC.execute_contract_functions(@erc20_contract_abi, json_rpc_named_arguments)
    |> Enum.zip(method_ids)
    |> Enum.reduce(%{}, fn
      {{:ok, [response]}, method_id}, retval ->
        property = atomized_erc20_selector(method_id)
        Map.put(retval, property, normalize_property(property, response))

      {{:error, reason}, method_id}, retval ->
        Logger.error("[EthereumJSONRPC.ERC20] Failed to fetch token property! \
          token_address: #{inspect(token_address)}, \
          method_id: #{inspect(method_id)}, \
          error: #{inspect(reason)}")

        Map.put(retval, atomized_erc20_selector(method_id), nil)
    end)
  end

  # Maps the token properties to the corresponding method selectors in the ERC20 contract
  @spec map_properties_to_methods([:decimals | :name | :symbol]) :: [String.t()]
  defp map_properties_to_methods(properties) do
    Enum.map(properties, fn
      :decimals -> @selector_decimals
      :name -> @selector_name
      :symbol -> @selector_symbol
    end)
  end

  # Converts the selector to the associated token property atom
  @spec atomized_erc20_selector(<<_::64>>) :: atom()
  defp atomized_erc20_selector(@selector_decimals), do: :decimals
  defp atomized_erc20_selector(@selector_name), do: :name
  defp atomized_erc20_selector(@selector_symbol), do: :symbol

  # `bytes32` name/symbol values are null-padded; strip padding to a display string.
  defp normalize_property(property, %Bytes{bytes: bytes}), do: normalize_property(property, bytes)

  defp normalize_property(property, value) when property in [:name, :symbol] and is_binary(value) do
    cleaned = String.replace(value, <<0>>, "")

    if cleaned != "" and String.valid?(cleaned) do
      cleaned
    else
      nil
    end
  end

  defp normalize_property(_property, value), do: value
end
