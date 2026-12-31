# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.EIP2535Test do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.SmartContract.Proxy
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
end
