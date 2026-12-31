# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.EIP2535Test do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.SmartContract
  alias Explorer.Chain.SmartContract.Proxy
  alias Explorer.SmartContract.Reader
  alias Explorer.TestHelper

  setup :verify_on_exit!
  setup :set_mox_global

  setup do
    %{
      proxy_address: insert(:address, contract_code: "0x60806040"),
      implementation: insert(:address, contract_code: "0x6001").hash,
      facet_1: insert(:address, contract_code: "0x6002").hash,
      facet_2: insert(:address, contract_code: "0x6003").hash
    }
  end

  describe "proxy type resolution" do
    test "standalone diamond is resolved to its facets", %{
      proxy_address: proxy_address,
      facet_1: facet_1,
      facet_2: facet_2
    } do
      TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox, eip2535: [facet_1, facet_2])

      assert %{
               proxy_type: :eip2535,
               address_hashes: [^facet_1, ^facet_2],
               conflicting_proxy_types: nil,
               conflicting_address_hashes: nil
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "standalone ERC-1967 proxy is resolved to its implementation", %{
      proxy_address: proxy_address,
      implementation: implementation
    } do
      TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox, eip1967: implementation)

      assert %{
               proxy_type: :eip1967,
               address_hashes: [^implementation],
               conflicting_proxy_types: nil,
               conflicting_address_hashes: nil
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "facets follow the implementation of an ERC-1967 proxy", %{
      proxy_address: proxy_address,
      implementation: implementation,
      facet_1: facet_1,
      facet_2: facet_2
    } do
      TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox, eip1967: implementation, eip2535: [facet_1, facet_2])

      assert %{
               proxy_type: :eip1967,
               address_hashes: [^implementation, ^facet_1, ^facet_2],
               conflicting_proxy_types: [:eip2535],
               conflicting_address_hashes: [[^facet_1, ^facet_2]]
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "facets follow the implementation of an ERC-1967 beacon proxy", %{
      proxy_address: proxy_address,
      implementation: implementation,
      facet_1: facet_1,
      facet_2: facet_2
    } do
      TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox,
        eip1967_beacon: insert(:address).hash,
        eip1967_beacon_implementation: implementation,
        eip2535: [facet_1, facet_2]
      )

      assert %{
               proxy_type: :eip1967_beacon,
               address_hashes: [^implementation, ^facet_1, ^facet_2],
               conflicting_proxy_types: [:eip2535],
               conflicting_address_hashes: [[^facet_1, ^facet_2]]
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "ERC-1967 implementation which is also a facet is not repeated", %{
      proxy_address: proxy_address,
      implementation: implementation,
      facet_1: facet_1
    } do
      TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox,
        eip1967: implementation,
        eip2535: [facet_1, implementation]
      )

      assert %{
               proxy_type: :eip1967,
               address_hashes: [^implementation, ^facet_1],
               conflicting_proxy_types: [:eip2535],
               conflicting_address_hashes: [[^facet_1, ^implementation]]
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "facets are not added to the implementation of another proxy type", %{
      proxy_address: proxy_address,
      implementation: implementation,
      facet_1: facet_1
    } do
      TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox, eip1822: implementation, eip2535: [facet_1])

      assert %{
               proxy_type: :eip1822,
               address_hashes: [^implementation],
               conflicting_proxy_types: [:eip2535],
               conflicting_address_hashes: [[^facet_1]]
             } = Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end
  end

  describe "unverified ERC-1967 proxy with diamond facets" do
    setup %{proxy_address: proxy_address} do
      initial_proxy_config = Application.get_env(:explorer, :proxy)
      on_exit(fn -> Application.put_env(:explorer, :proxy, initial_proxy_config) end)

      Application.put_env(
        :explorer,
        :proxy,
        Keyword.merge(initial_proxy_config || [],
          fallback_cached_implementation_data_ttl: :timer.seconds(20),
          implementation_data_fetching_timeout: :timer.seconds(20)
        )
      )

      implementation = insert(:smart_contract, name: "implementation", abi: [getter_abi("implementationValue")])
      facet = insert(:smart_contract, name: "facet", abi: [getter_abi("facetValue")])
      another_facet = insert(:smart_contract, name: "another_facet", abi: [getter_abi("anotherFacetValue")])

      TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox,
        eip1967: implementation.address_hash,
        eip2535: [facet.address_hash, another_facet.address_hash]
      )

      %{proxy_address_hash: proxy_address.hash, implementation_contract: implementation}
    end

    test "is represented by the smart contract of its ERC-1967 implementation", %{
      proxy_address_hash: proxy_address_hash,
      implementation_contract: implementation
    } do
      assert {%SmartContract{} = smart_contract, true} =
               SmartContract.address_hash_to_smart_contract_with_bytecode_twin(proxy_address_hash)

      assert smart_contract.address_hash == proxy_address_hash
      assert smart_contract.name == implementation.name
      assert smart_contract.abi == implementation.abi
    end

    test "methods of the implementation and of the facets can be called", %{proxy_address_hash: proxy_address_hash} do
      proxy_address_hash_string = to_string(proxy_address_hash)

      for {name, value} <- [{"implementationValue", 1}, {"facetValue", 2}, {"anotherFacetValue", 3}] do
        method_id = name |> method_id()
        call_data = "0x" <> method_id

        expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options ->
          assert [%{id: id, method: "eth_call", params: [%{data: ^call_data, to: ^proxy_address_hash_string} | _]}] =
                   requests

          {:ok, [%{id: id, jsonrpc: "2.0", result: "0x" <> Base.encode16(<<value::256>>, case: :lower)}]}
        end)

        assert %{output: [%{"type" => "uint256", "value" => ^value}]} =
                 Reader.query_function_with_names(
                   proxy_address_hash,
                   %{method_id: method_id, args: []},
                   :proxy,
                   nil,
                   nil,
                   true
                 )
      end
    end
  end

  defp getter_abi(name) do
    %{
      "type" => "function",
      "name" => name,
      "inputs" => [],
      "outputs" => [%{"name" => "", "type" => "uint256"}],
      "stateMutability" => "view"
    }
  end

  defp method_id(name) do
    [%{"method_id" => method_id}] = Reader.get_abi_with_method_id([getter_abi(name)])
    method_id
  end
end
