# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.ERC8167 do
  @moduledoc """
  Module for fetching proxy implementations from https://eips.ethereum.org/EIPS/eip-8167 (Modular Dispatch Proxies)

  A modular dispatch proxy relays a call to the delegate assigned to the function
  selector. Unlike the Diamond proxy, it has no getter returning all delegates at
  once, so they are resolved in two steps: `selectors()` returns the installed
  selectors, then `implementation(bytes4)` is called for each of them.
  """

  alias Explorer.Chain.{Data, Hash}
  alias Explorer.Chain.SmartContract.Proxy
  alias Explorer.Chain.SmartContract.Proxy.ResolverBehaviour

  @behaviour ResolverBehaviour

  # 0x6e25b978 = keccak256(selectors())
  @selectors_signature "0x6e25b978"

  # 0x0d741577 = keccak256(implementation(bytes4))
  @implementation_signature "0x0d741577"

  # 0x7c86091f... = keccak256(SelectorDelegated(bytes4,address))
  @selector_delegated_event "0x7c86091fe23e473af4b780c37525ce8cfa74ec05a4a4e7d4d3e7f0551d86a7ce"

  @max_selectors_number_per_proxy 1000
  @max_implementations_number_per_proxy 100
  @implementation_calls_batch_size 100

  @doc """
  Returns the first topic of the `SelectorDelegated(bytes4,address)` event, which
  a modular dispatch proxy emits when a delegate is assigned to a selector.
  """
  @spec selector_delegated_event() :: String.t()
  def selector_delegated_event, do: @selector_delegated_event

  @impl true
  def quick_resolve_implementations(_proxy_address, _proxy_type),
    do:
      {:cont,
       %{
         selectors_getter: {:call, @selectors_signature}
       }}

  @impl true
  def resolve_implementations(proxy_address, _proxy_type, prefetched_values) do
    with {:ok, value} <- Map.fetch(prefetched_values, :selectors_getter),
         {:ok, selectors} <- extract_selectors(value),
         {:ok, address_hashes} when address_hashes != [] <- fetch_delegates(selectors, proxy_address.hash) do
      {:ok, address_hashes}
    else
      :error -> :error
      _ -> nil
    end
  end

  # Decodes unique function selectors from the raw `selectors()` response. The
  # response has to be exactly an ABI-encoded non-empty `bytes4[]`, so that
  # arbitrary data returned by a catch-all fallback function is not taken for
  # a list of selectors.
  @spec extract_selectors(String.t() | nil) :: {:ok, [binary()]} | nil
  defp extract_selectors(value) do
    with false <- is_nil(value),
         {:ok, %Data{bytes: <<32::256, selectors_number::256, encoded_selectors::binary>>}} <- Data.cast(value),
         true <- selectors_number > 0,
         true <- byte_size(encoded_selectors) == selectors_number * 32,
         selectors when is_list(selectors) <- decode_selectors(encoded_selectors, []) do
      {:ok,
       selectors
       |> Enum.uniq()
       |> Enum.take(@max_selectors_number_per_proxy)}
    else
      _ -> nil
    end
  end

  defp decode_selectors(<<>>, acc), do: Enum.reverse(acc)

  defp decode_selectors(<<selector::binary-size(4), 0::224, rest::binary>>, acc),
    do: decode_selectors(rest, [selector | acc])

  defp decode_selectors(_, _acc), do: nil

  # Fetches unique non-zero delegate address hashes of the given selectors,
  # keeping the order of the selectors.
  @spec fetch_delegates([binary()], Hash.Address.t()) :: {:ok, [Hash.Address.t()]} | :error
  defp fetch_delegates(selectors, proxy_address_hash) do
    selectors
    |> Enum.map(&{:call, @implementation_signature <> Base.encode16(&1 <> <<0::224>>, case: :lower)})
    |> Enum.chunk_every(@implementation_calls_batch_size)
    |> Enum.reduce_while({:ok, []}, fn requests, {:ok, acc} ->
      with {:ok, fetched_values} <- Proxy.fetch_values(requests, proxy_address_hash),
           values = Enum.map(requests, &Map.get(fetched_values, &1, :error)),
           false <- Enum.member?(values, :error) do
        {:cont, {:ok, [values | acc]}}
      else
        # a request failed or the node left a request of the batch unanswered:
        # an incomplete list of delegates must not be taken for the resolved one
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, values} ->
        {:ok,
         values
         |> Enum.reverse()
         |> Enum.concat()
         |> Enum.flat_map(&extract_delegate_address_hash/1)
         |> Enum.uniq()
         |> Enum.take(@max_implementations_number_per_proxy)}

      :error ->
        :error
    end
  end

  # Only a canonical ABI-encoded non-zero address is a delegate. A reverted
  # call (nil), the zero address of a removed selector or a malformed response
  # mean that the selector has no delegate.
  defp extract_delegate_address_hash(value) do
    with false <- is_nil(value),
         {:ok, %Data{bytes: <<0::96, address_bytes::binary-size(20)>>}} when address_bytes != <<0::160>> <-
           Data.cast(value),
         {:ok, address_hash} <- Hash.Address.cast(address_bytes) do
      [address_hash]
    else
      _ -> []
    end
  end
end
