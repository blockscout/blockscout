# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.ERC8167Test do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.Hash
  alias Explorer.Chain.SmartContract.Proxy
  alias Explorer.Chain.SmartContract.Proxy.ERC8167

  setup :verify_on_exit!
  setup :set_mox_global

  @selectors_signature "0x6e25b978"
  @implementation_signature "0x0d741577"
  @facet_addresses_signature "0x52ef6b2c"
  @eip1967_slot "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"

  @selector_1 <<0xA9059CBB::32>>
  @selector_2 <<0x70A08231::32>>
  @selector_3 <<0x18160DDD::32>>
  @selector_4 <<0x095EA7B3::32>>

  @revert %{code: 3, message: "execution reverted"}

  setup do
    proxy_address = insert(:address, contract_code: "0x60806040")

    %{
      proxy_address: proxy_address,
      delegate_1: insert(:address, contract_code: "0x6001").hash,
      delegate_2: insert(:address, contract_code: "0x6002").hash
    }
  end

  describe "quick_resolve_implementations/2" do
    test "requires the selectors() call", %{proxy_address: proxy_address} do
      assert ERC8167.quick_resolve_implementations(proxy_address, :erc8167) ==
               {:cont, %{selectors_getter: {:call, @selectors_signature}}}
    end
  end

  describe "resolve_implementations/3" do
    test "resolves unique delegates of the installed selectors", %{
      proxy_address: proxy_address,
      delegate_1: delegate_1,
      delegate_2: delegate_2
    } do
      # the repeated selector is requested once, the removed selector has the zero delegate
      # and the reverted call has none
      expect_implementation_calls(proxy_address, [
        {@selector_1, {:ok, delegate_1}},
        {@selector_2, {:ok, delegate_2}},
        {@selector_3, {:ok, delegate_1}},
        {@selector_4, {:ok, zero_address_hash()}},
        {<<0xDEADBEEF::32>>, {:error, @revert}}
      ])

      prefetched_values = %{
        selectors_getter:
          encode_selectors([@selector_1, @selector_2, @selector_1, @selector_3, @selector_4, <<0xDEADBEEF::32>>])
      }

      assert ERC8167.resolve_implementations(proxy_address, :erc8167, prefetched_values) ==
               {:ok, [delegate_1, delegate_2]}
    end

    test "doesn't match when selectors() reverts", %{proxy_address: proxy_address} do
      assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{selectors_getter: nil}) == nil
    end

    test "doesn't match when no selector has a delegate", %{proxy_address: proxy_address} do
      expect_implementation_calls(proxy_address, [{@selector_1, {:ok, zero_address_hash()}}])

      assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{
               selectors_getter: encode_selectors([@selector_1])
             }) == nil
    end

    test "doesn't match a response which is not exactly an encoded bytes4[]", %{proxy_address: proxy_address} do
      valid = encode_selectors([@selector_1])

      malformed_values = [
        "0x",
        # empty array
        encode_selectors([]),
        # a single word, e.g. an address returned by a catch-all fallback
        "0x" <> String.duplicate("00", 12) <> String.duplicate("11", 20),
        # trailing data
        valid <> String.duplicate("00", 32),
        # truncated data
        String.slice(valid, 0, String.length(valid) - 2),
        # the declared length doesn't match the data
        "0x" <> Base.encode16(<<32::256, 2::256, @selector_1::binary, 0::224>>, case: :lower),
        # wrong offset
        "0x" <> Base.encode16(<<64::256, 1::256, @selector_1::binary, 0::224>>, case: :lower),
        # the element is not a right-padded bytes4, e.g. an address
        "0x" <> Base.encode16(<<32::256, 1::256, 0::96, 1::160>>, case: :lower)
      ]

      for value <- malformed_values do
        assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{selectors_getter: value}) == nil
      end
    end

    test "fails when the selectors() value wasn't fetched", %{proxy_address: proxy_address} do
      assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{}) == :error
    end

    test "fails when an implementation(bytes4) call fails with a non-revert error", %{
      proxy_address: proxy_address,
      delegate_1: delegate_1
    } do
      expect_implementation_calls(proxy_address, [
        {@selector_1, {:ok, delegate_1}},
        {@selector_2, {:error, %{code: -32000, message: "header not found"}}}
      ])

      assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{
               selectors_getter: encode_selectors([@selector_1, @selector_2])
             }) == :error
    end

    test "fails when the node leaves an implementation(bytes4) call unanswered", %{
      proxy_address: proxy_address,
      delegate_1: delegate_1
    } do
      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id}, _unanswered], _options ->
        {:ok, [%{id: id, result: encode_address(delegate_1)}]}
      end)

      assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{
               selectors_getter: encode_selectors([@selector_1, @selector_2])
             }) == :error
    end

    test "takes only canonical ABI-encoded non-zero addresses for delegates", %{
      proxy_address: proxy_address,
      delegate_1: delegate_1,
      delegate_2: delegate_2
    } do
      # the malformed results carry another address than the valid one, so that
      # an accepted malformed result is not hidden by the deduplication
      %Hash{bytes: delegate_bytes} = delegate_2

      non_canonical_results = [
        # dirty upper bytes
        "0x" <> Base.encode16(<<1::96, delegate_bytes::binary>>, case: :lower),
        # a bare 20-byte address
        "0x" <> Base.encode16(delegate_bytes, case: :lower),
        # more than one word
        encode_address(delegate_2) <> String.duplicate("00", 32),
        # short zero value
        "0x" <> String.duplicate("00", 31),
        "0x"
      ]

      selectors = Enum.map(1..Enum.count(non_canonical_results), &<<&1::32>>)

      expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options when is_list(requests) ->
        results_by_call_data =
          selectors
          |> Enum.zip(non_canonical_results)
          |> Map.new(fn {selector, result} ->
            {@implementation_signature <> Base.encode16(selector <> <<0::224>>, case: :lower), result}
          end)

        {:ok,
         Enum.map(requests, fn %{id: id, params: [%{data: data}, _]} ->
           %{id: id, result: Map.get(results_by_call_data, data, encode_address(delegate_1))}
         end)}
      end)

      assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{
               selectors_getter: encode_selectors(selectors ++ [@selector_1])
             }) == {:ok, [delegate_1]}
    end

    test "requests the delegates in batches of 100 selectors", %{proxy_address: proxy_address, delegate_1: delegate_1} do
      selectors = Enum.map(1..150, &<<&1::32>>)

      expect_implementation_calls(proxy_address, selectors |> Enum.take(100) |> Enum.map(&{&1, {:ok, delegate_1}}))
      expect_implementation_calls(proxy_address, selectors |> Enum.drop(100) |> Enum.map(&{&1, {:ok, delegate_1}}))

      assert ERC8167.resolve_implementations(proxy_address, :erc8167, %{
               selectors_getter: encode_selectors(selectors)
             }) == {:ok, [delegate_1]}
    end
  end

  describe "proxy type resolution" do
    test "modular dispatch proxy is resolved as :erc8167", %{
      proxy_address: proxy_address,
      delegate_1: delegate_1,
      delegate_2: delegate_2
    } do
      expect_prefetch(%{@selectors_signature => encode_selectors([@selector_1, @selector_2])})
      expect_implementation_calls(proxy_address, [{@selector_1, {:ok, delegate_1}}, {@selector_2, {:ok, delegate_2}}])

      proxy_address_hash = proxy_address.hash

      assert %{
               proxy_address_hash: ^proxy_address_hash,
               proxy_type: :erc8167,
               address_hashes: [^delegate_1, ^delegate_2],
               conflicting_proxy_types: nil,
               conflicting_address_hashes: nil
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "Diamond proxy with ERC-8167 introspection keeps the :eip2535 type", %{
      proxy_address: proxy_address,
      delegate_1: delegate_1,
      delegate_2: delegate_2
    } do
      expect_prefetch(%{
        @facet_addresses_signature => encode_addresses([delegate_2, delegate_1]),
        @selectors_signature => encode_selectors([@selector_1, @selector_2])
      })

      expect_implementation_calls(proxy_address, [{@selector_1, {:ok, delegate_1}}, {@selector_2, {:ok, delegate_2}}])

      assert %{
               proxy_type: :eip2535,
               address_hashes: [^delegate_2, ^delegate_1],
               conflicting_proxy_types: nil,
               conflicting_address_hashes: nil
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "leftover EIP-1967 slot is reported as a conflict", %{
      proxy_address: proxy_address,
      delegate_1: delegate_1,
      delegate_2: delegate_2
    } do
      dispatcher = insert(:address, contract_code: "0x6003").hash

      expect_prefetch(%{
        @eip1967_slot => encode_address(dispatcher),
        @selectors_signature => encode_selectors([@selector_1, @selector_2])
      })

      expect_implementation_calls(proxy_address, [{@selector_1, {:ok, delegate_1}}, {@selector_2, {:ok, delegate_2}}])

      assert %{
               proxy_type: :eip1967,
               address_hashes: [^dispatcher],
               conflicting_proxy_types: [:erc8167],
               conflicting_address_hashes: [[^delegate_1, ^delegate_2]]
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "contract without selectors() is not a proxy", %{proxy_address: proxy_address} do
      expect_prefetch(%{})

      assert %{proxy_type: nil, address_hashes: []} =
               Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end
  end

  # Answers the batch of requests made for all generic proxy types: storage
  # slots are empty and calls are reverted unless a result is given, by the
  # storage slot or by the call data.
  defp expect_prefetch(results) do
    expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options when is_list(requests) ->
      {:ok,
       Enum.map(requests, fn
         %{id: id, method: "eth_getStorageAt", params: [_, slot, "latest"]} ->
           %{id: id, result: Map.get(results, slot, encode_address(zero_address_hash()))}

         %{id: id, method: "eth_call", params: [%{data: data}, "latest"]} ->
           case Map.fetch(results, data) do
             {:ok, result} -> %{id: id, result: result}
             :error -> %{id: id, error: @revert}
           end
       end)}
    end)
  end

  # Expects exactly one batch of `implementation(bytes4)` calls to the proxy,
  # for exactly the given selectors. The order of the requests in a batch is
  # not checked: a large batch is not sent in the order of the selectors.
  defp expect_implementation_calls(proxy_address, selectors_and_results) do
    proxy_address_hash_string = to_string(proxy_address.hash)

    results_by_call_data =
      Map.new(selectors_and_results, fn {selector, result} ->
        {@implementation_signature <> Base.encode16(selector <> <<0::224>>, case: :lower), result}
      end)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options when is_list(requests) ->
      assert requests |> Enum.map(fn %{params: [%{data: data}, _]} -> data end) |> Enum.sort() ==
               results_by_call_data |> Map.keys() |> Enum.sort()

      {:ok,
       Enum.map(requests, fn %{id: id, method: "eth_call", params: [%{data: data, to: to}, "latest"]} ->
         assert to == proxy_address_hash_string

         case Map.fetch!(results_by_call_data, data) do
           {:ok, address_hash} -> %{id: id, result: encode_address(address_hash)}
           {:error, error} -> %{id: id, error: error}
         end
       end)}
    end)
  end

  defp zero_address_hash, do: %Hash{byte_count: 20, bytes: <<0::160>>}

  defp encode_address(%Hash{bytes: bytes}), do: "0x" <> Base.encode16(<<0::96, bytes::binary>>, case: :lower)

  defp encode_addresses(address_hashes) do
    encode_array(Enum.map(address_hashes, fn %Hash{bytes: bytes} -> <<0::96, bytes::binary>> end))
  end

  defp encode_selectors(selectors), do: encode_array(Enum.map(selectors, &(&1 <> <<0::224>>)))

  defp encode_array(words) do
    "0x" <> Base.encode16(IO.iodata_to_binary([<<32::256, Enum.count(words)::256>> | words]), case: :lower)
  end
end
