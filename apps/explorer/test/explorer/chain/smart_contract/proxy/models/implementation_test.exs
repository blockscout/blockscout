# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.Models.Implementation.Test do
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain
  alias Explorer.Chain.SmartContract
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Explorer.TestHelper

  setup :verify_on_exit!
  setup :set_mox_global

  describe "fetching implementation" do
    test "get_implementation/1 does not re-probe verified non-proxy within empty cache TTL" do
      initial_proxy_config = Application.get_env(:explorer, :proxy)
      on_exit(fn -> Application.put_env(:explorer, :proxy, initial_proxy_config) end)

      smart_contract = insert(:smart_contract)

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(20))
        |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))
        |> Keyword.put(:empty_cached_implementation_data_ttl, :timer.hours(24))

      Application.put_env(:explorer, :proxy, proxy)

      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      assert %Implementation{address_hashes: [], names: [], proxy_type: nil} =
               Implementation.get_implementation(smart_contract)

      verify!(EthereumJSONRPC.Mox)

      # expire the regular TTL: the cached empty result of a verified non-proxy
      # must still be served without re-probing via JSON RPC (no Mox
      # expectations are set, so any request would raise)
      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, 0)

      Application.put_env(:explorer, :proxy, proxy)

      assert %Implementation{address_hashes: [], names: [], proxy_type: nil} =
               Implementation.get_implementation(smart_contract)
    end

    test "get_implementation/1" do
      initial_proxy_config = Application.get_env(:explorer, :proxy)
      on_exit(fn -> Application.put_env(:explorer, :proxy, initial_proxy_config) end)

      smart_contract = insert(:smart_contract)
      implementation_smart_contract = insert(:smart_contract, name: "implementation")

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(20))
        |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

      Application.put_env(:explorer, :proxy, proxy)

      refute_implementations(smart_contract.address_hash)

      # fetch nil implementation
      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      assert %Implementation{address_hashes: [], names: [], proxy_type: nil} =
               Implementation.get_implementation(smart_contract)

      verify!(EthereumJSONRPC.Mox)
      assert_empty_implementation(smart_contract.address_hash)

      # extract proxy info from db
      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, 0)
        |> Keyword.put(:empty_cached_implementation_data_ttl, 0)

      Application.put_env(:explorer, :proxy, proxy)

      implementation_address_hash = implementation_smart_contract.address_hash

      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests(eip1967_oz: implementation_address_hash)

      assert %Implementation{
               address_hashes: [^implementation_address_hash],
               names: ["implementation"],
               proxy_type: :eip1967_oz
             } = Implementation.get_implementation(smart_contract)

      verify!(EthereumJSONRPC.Mox)

      assert_exact_name_and_address(
        smart_contract.address_hash,
        implementation_smart_contract.address_hash,
        implementation_smart_contract.name
      )

      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests(eip1967: :error)

      assert %Implementation{
               address_hashes: [^implementation_address_hash],
               names: ["implementation"],
               proxy_type: :eip1967_oz
             } = Implementation.get_implementation(smart_contract)

      verify!(EthereumJSONRPC.Mox)

      assert_exact_name_and_address(
        smart_contract.address_hash,
        implementation_smart_contract.address_hash,
        implementation_smart_contract.name
      )

      {contract_1, _} = SmartContract.address_hash_to_smart_contract_with_bytecode_twin(smart_contract.address_hash)
      implementation_1 = Implementation.get_proxy_implementations(smart_contract.address_hash)

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(20))

      Application.put_env(:explorer, :proxy, proxy)

      assert %Implementation{
               address_hashes: [^implementation_address_hash],
               names: ["implementation"],
               proxy_type: :eip1967_oz
             } = Implementation.get_implementation(smart_contract)

      {contract_2, _} = SmartContract.address_hash_to_smart_contract_with_bytecode_twin(smart_contract.address_hash)
      implementation_2 = Implementation.get_proxy_implementations(smart_contract.address_hash)

      assert implementation_1.updated_at == implementation_2.updated_at &&
               contract_1.updated_at == contract_2.updated_at

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, 0)

      Application.put_env(:explorer, :proxy, proxy)

      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      assert %Implementation{address_hashes: [], names: [], proxy_type: nil} =
               Implementation.get_implementation(smart_contract)

      verify!(EthereumJSONRPC.Mox)
      assert_empty_implementation(smart_contract.address_hash)

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(20))

      Application.put_env(:explorer, :proxy, proxy)
    end

    test "get_implementation/1 for twins contract" do
      # return nils for nil
      assert is_nil(Implementation.get_implementation(nil))
      smart_contract = insert(:smart_contract)
      twin_address = insert(:contract_address)

      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      {bytecode_twin, _} = SmartContract.address_hash_to_smart_contract_with_bytecode_twin(twin_address.hash)
      implementation_smart_contract = insert(:smart_contract, name: "implementation")

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(20))
        |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

      Application.put_env(:explorer, :proxy, proxy)

      # fetch nil implementation
      assert %Implementation{address_hashes: [], names: [], proxy_type: nil} =
               Implementation.get_implementation(bytecode_twin)

      verify!(EthereumJSONRPC.Mox)
      assert_empty_implementation(bytecode_twin.address_hash)
      refute_implementations(smart_contract.address_hash)

      assert %Implementation{address_hashes: [], names: [], proxy_type: nil} =
               Implementation.get_implementation(bytecode_twin)

      verify!(EthereumJSONRPC.Mox)
      assert_empty_implementation(bytecode_twin.address_hash)
      refute_implementations(smart_contract.address_hash)

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(0))
        |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

      Application.put_env(:explorer, :proxy, proxy)

      implementation_address_hash = implementation_smart_contract.address_hash

      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests(eip1967: implementation_address_hash)

      assert %Implementation{
               address_hashes: [^implementation_address_hash],
               names: ["implementation"],
               proxy_type: :eip1967
             } =
               Implementation.get_implementation(bytecode_twin)

      verify!(EthereumJSONRPC.Mox)

      proxy =
        :explorer
        |> Application.get_env(:proxy)
        |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(20))
        |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

      Application.put_env(:explorer, :proxy, proxy)

      refute_implementations(smart_contract.address_hash)

      assert %Implementation{
               address_hashes: [^implementation_address_hash],
               names: ["implementation"],
               proxy_type: :eip1967
             } =
               Implementation.get_implementation(bytecode_twin)

      verify!(EthereumJSONRPC.Mox)

      refute_implementations(smart_contract.address_hash)

      {:ok, addr} = Chain.hash_to_address(twin_address.hash)
      bytecode_twin = addr.smart_contract

      _implementation_smart_contract = insert(:smart_contract, name: "implementation")

      # fetch nil implementation
      assert is_nil(Implementation.get_implementation(bytecode_twin))
      verify!(EthereumJSONRPC.Mox)
      refute_implementations(smart_contract.address_hash)

      assert is_nil(Implementation.get_implementation(bytecode_twin))
      verify!(EthereumJSONRPC.Mox)
      refute_implementations(smart_contract.address_hash)

      # todo: return this part of test
      # proxy =
      #   :explorer
      #   |> Application.get_env(:proxy)
      #   |> Keyword.replace(:fallback_cached_implementation_data_ttl, 0)
      #   |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

      # Application.put_env(:explorer, :proxy, proxy)

      # string_implementation_address_hash = to_string(implementation_smart_contract.address_hash)

      # expect_address_in_oz_slot_response(string_implementation_address_hash)

      # assert {^string_implementation_address_hash, "implementation", :eip1967} = Implementation.get_implementation(bytecode_twin)

      # verify!(EthereumJSONRPC.Mox)

      # refute_implementations(smart_contract.address_hash)

      # TestHelper.get_eip1967_implementation_error_response()

      # assert {^string_implementation_address_hash, "implementation", :eip1967} = Implementation.get_implementation(bytecode_twin)

      # verify!(EthereumJSONRPC.Mox)

      # refute_implementations(smart_contract.address_hash)

      # EthereumJSONRPC.Mox
      # |> TestHelper.mock_generic_proxy_requests()

      # {:ok, addr} =
      #   Chain.find_contract_address(
      #     twin_address.hash,
      #     [
      #       necessity_by_association: %{
      #         :smart_contract => :optional
      #       }
      #     ]
      #   )

      # bytecode_twin = addr.smart_contract

      # implementation_smart_contract = insert(:smart_contract, name: "implementation")

      # proxy =
      #   :explorer
      #   |> Application.get_env(:proxy)
      #   |> Keyword.replace(:fallback_cached_implementation_data_ttl, 0)
      #   |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

      # Application.put_env(:explorer, :proxy, proxy)

      # # fetch nil implementation
      # EthereumJSONRPC.Mox
      # |> TestHelper.mock_generic_proxy_requests()
      # assert {[], [], nil} = Implementation.get_implementation(bytecode_twin)
      # verify!(EthereumJSONRPC.Mox)
      # refute_implementations(smart_contract.address_hash)

      # EthereumJSONRPC.Mox
      # |> TestHelper.mock_generic_proxy_requests()
      # assert {[], [], nil} = Implementation.get_implementation(bytecode_twin)
      # verify!(EthereumJSONRPC.Mox)
      # refute_implementations(smart_contract.address_hash)

      # string_implementation_address_hash = to_string(implementation_smart_contract.address_hash)

      # expect_address_in_oz_slot_response(string_implementation_address_hash)

      # assert {^string_implementation_address_hash, "implementation", :eip1967} = Implementation.get_implementation(bytecode_twin)

      # verify!(EthereumJSONRPC.Mox)

      # refute_implementations(smart_contract.address_hash)

      # EthereumJSONRPC.Mox
      # |> TestHelper.mock_generic_proxy_requests()

      # assert {[], [], nil} = Implementation.get_implementation(bytecode_twin)

      # verify!(EthereumJSONRPC.Mox)

      # refute_implementations(smart_contract.address_hash)
    end
  end

  describe "save_implementation_data/2" do
    test "takes implementation name from a verified bytecode twin only if bytecodes are equal" do
      {verified_bytecode, colliding_bytecode} = TestHelper.md5_colliding_bytecodes()

      verified_address = insert(:address, contract_code: verified_bytecode)
      twin_address = insert(:address, contract_code: verified_bytecode)
      colliding_address = insert(:address, contract_code: colliding_bytecode)

      insert(:smart_contract,
        address_hash: verified_address.hash,
        name: "Verified",
        contract_code_md5: Explorer.SmartContract.Helper.md5(verified_address.contract_code.bytes)
      )

      proxy_address = insert(:contract_address)

      assert %Implementation{names: ["Verified", "Verified", nil]} =
               Implementation.save_implementation_data(
                 %{
                   proxy_address_hash: proxy_address.hash,
                   address_hashes: [verified_address.hash, twin_address.hash, colliding_address.hash],
                   proxy_type: :eip1967
                 },
                 []
               )
    end
  end

  test "get_implementation/1 with conflicting implementations" do
    smart_contract = insert(:smart_contract)
    implementation_smart_contract1 = insert(:smart_contract, name: "implementation1")
    implementation_smart_contract2 = insert(:smart_contract, name: "implementation2")
    implementation_smart_contract3 = insert(:smart_contract, name: "implementation3")

    implementation_address_hash1 = implementation_smart_contract1.address_hash
    implementation_address_hash2 = implementation_smart_contract2.address_hash
    implementation_address_hash3 = implementation_smart_contract3.address_hash

    EthereumJSONRPC.Mox
    |> TestHelper.mock_generic_proxy_requests(
      eip1967: implementation_address_hash1,
      eip1967_oz: implementation_address_hash1,
      eip1822: implementation_address_hash1
    )

    assert %Implementation{
             address_hashes: [^implementation_address_hash1],
             names: ["implementation1"],
             proxy_type: :eip1967,
             conflicting_proxy_types: nil,
             conflicting_address_hashes: nil
           } = Implementation.get_implementation(smart_contract)

    verify!(EthereumJSONRPC.Mox)

    assert_exact_name_and_address(
      smart_contract.address_hash,
      implementation_address_hash1,
      implementation_smart_contract1.name
    )

    assert %Implementation{
             conflicting_proxy_types: nil,
             conflicting_address_hashes: nil
           } = Implementation.get_proxy_implementations(smart_contract.address_hash)

    proxy =
      :explorer
      |> Application.get_env(:proxy)
      |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(0))
      |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

    Application.put_env(:explorer, :proxy, proxy)

    EthereumJSONRPC.Mox
    |> TestHelper.mock_generic_proxy_requests(
      eip1967: implementation_address_hash1,
      eip1967_oz: implementation_address_hash2,
      eip1822: implementation_address_hash3
    )

    assert %Implementation{
             address_hashes: [^implementation_address_hash1],
             names: ["implementation1"],
             proxy_type: :eip1967,
             conflicting_proxy_types: [:eip1822, :eip1967_oz],
             conflicting_address_hashes: [[^implementation_address_hash3], [^implementation_address_hash2]]
           } = Implementation.get_implementation(smart_contract)

    verify!(EthereumJSONRPC.Mox)

    proxy =
      :explorer
      |> Application.get_env(:proxy)
      |> Keyword.replace(:fallback_cached_implementation_data_ttl, :timer.seconds(20))
      |> Keyword.replace(:implementation_data_fetching_timeout, :timer.seconds(20))

    Application.put_env(:explorer, :proxy, proxy)

    assert_exact_name_and_address(
      smart_contract.address_hash,
      implementation_address_hash1,
      implementation_smart_contract1.name
    )

    assert %Implementation{
             conflicting_proxy_types: [:eip1822, :eip1967_oz],
             conflicting_address_hashes: [[^implementation_address_hash3], [^implementation_address_hash2]]
           } = Implementation.get_proxy_implementations(smart_contract.address_hash)
  end

  test "get_implementation/1 saves diamond facets of an ERC-1967 proxy with their names" do
    smart_contract = insert(:smart_contract)
    implementation = insert(:smart_contract, name: "implementation").address_hash
    facet_1 = insert(:smart_contract, name: "facet1").address_hash
    unverified_facet = insert(:address, contract_code: "0x6001").hash
    facet_3 = insert(:smart_contract, name: "facet3").address_hash

    TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox,
      eip1967: implementation,
      eip2535: [facet_1, unverified_facet, facet_3]
    )

    assert %Implementation{} = Implementation.get_implementation(smart_contract)

    assert %Implementation{
             proxy_type: :eip1967,
             address_hashes: [^implementation, ^facet_1, ^unverified_facet, ^facet_3],
             names: ["implementation", "facet1", nil, "facet3"],
             conflicting_proxy_types: [:eip2535],
             conflicting_address_hashes: [[^facet_1, ^unverified_facet, ^facet_3]]
           } = Implementation.get_proxy_implementations(smart_contract.address_hash)
  end

  test "get_implementation/1 saves conflicting implementations of different lengths" do
    smart_contract = insert(:smart_contract)
    implementation = insert(:smart_contract, name: "implementation").address_hash
    legacy_implementation = insert(:address).hash
    facet_1 = insert(:address).hash
    facet_2 = insert(:address).hash

    TestHelper.mock_generic_proxy_requests(EthereumJSONRPC.Mox,
      eip1967: implementation,
      eip2535: [facet_1, facet_2],
      eip1967_oz: legacy_implementation
    )

    assert %Implementation{} = Implementation.get_implementation(smart_contract)

    assert %Implementation{
             proxy_type: :eip1967,
             address_hashes: [^implementation, ^facet_1, ^facet_2],
             conflicting_proxy_types: [:eip2535, :eip1967_oz],
             conflicting_address_hashes: [[^facet_1, ^facet_2], [^legacy_implementation, nil]]
           } = Implementation.get_proxy_implementations(smart_contract.address_hash)
  end

  describe "upsert_bytecode_implementations/1" do
    setup do
      implementation = insert(:smart_contract, name: "implementation")

      %{implementation_hash: implementation.address_hash}
    end

    # no Mox expectations are set in this block, so any JSON RPC request would raise
    test "stores implementations of all bytecode-only proxy types", %{implementation_hash: implementation_hash} do
      eip1167 = insert(:address, contract_code: eip1167_code(implementation_hash))
      clone = insert(:address, contract_code: eip1167_code(implementation_hash) <> "000001")

      minimal_proxy =
        insert(:address,
          contract_code: "0x6000" <> "3d3d3d3d363d3d37363d73" <> hex(implementation_hash) <> "5af4"
        )

      assert {3, nil} = Implementation.upsert_bytecode_implementations([eip1167, clone, minimal_proxy])

      for {address, proxy_type} <- [
            {eip1167, :eip1167},
            {clone, :clone_with_immutable_arguments},
            {minimal_proxy, :minimal_proxy}
          ] do
        assert %Implementation{
                 proxy_type: ^proxy_type,
                 address_hashes: [^implementation_hash],
                 names: ["implementation"]
               } = Implementation.get_proxy_implementations(address.hash)
      end
    end

    test "stores a proxy whose implementation is unknown" do
      implementation_hash = build(:address).hash
      proxy = insert(:address, contract_code: eip1167_code(implementation_hash))

      assert {1, nil} = Implementation.upsert_bytecode_implementations([proxy])

      assert %Implementation{address_hashes: [^implementation_hash], names: [nil]} =
               Implementation.get_proxy_implementations(proxy.hash)
    end

    test "skips other addresses", %{implementation_hash: implementation_hash} do
      self_reference = insert(:address)
      self_reference = update_code(self_reference, eip1167_code(self_reference.hash))

      addresses = [
        insert(:address),
        insert(:contract_address),
        insert(:address, contract_code: "0xef0100" <> hex(implementation_hash)),
        self_reference
      ]

      assert {0, nil} = Implementation.upsert_bytecode_implementations(addresses)
      assert {0, nil} = Implementation.upsert_bytecode_implementations([])
      assert {0, nil} = Implementation.upsert_bytecode_implementations(nil)

      for address <- addresses, do: refute_implementations(address.hash)
    end

    test "rewrites only outdated records", %{implementation_hash: implementation_hash} do
      proxy = insert(:address, contract_code: eip1167_code(implementation_hash))

      assert {1, nil} = Implementation.upsert_bytecode_implementations([proxy])
      stored = Implementation.get_proxy_implementations(proxy.hash)

      assert {0, nil} = Implementation.upsert_bytecode_implementations([proxy])
      assert Implementation.get_proxy_implementations(proxy.hash) == stored

      # "not a proxy" record
      Repo.update_all(Implementation, set: [proxy_type: nil, address_hashes: [], names: []])

      assert {1, nil} = Implementation.upsert_bytecode_implementations([proxy])

      assert %Implementation{proxy_type: :eip1167, address_hashes: [^implementation_hash], names: ["implementation"]} =
               Implementation.get_proxy_implementations(proxy.hash)

      # the contract is re-created with another implementation
      new_implementation_hash = insert(:address).hash
      proxy = update_code(proxy, eip1167_code(new_implementation_hash))

      assert {1, nil} = Implementation.upsert_bytecode_implementations([proxy])

      assert %Implementation{address_hashes: [^new_implementation_hash], names: [nil]} =
               Implementation.get_proxy_implementations(proxy.hash)
    end

    test "ignores the given bytecode when it is outdated", %{implementation_hash: implementation_hash} do
      proxy = insert(:address, contract_code: eip1167_code(implementation_hash))
      other_contract = insert(:address, contract_code: eip1167_code(implementation_hash))

      # another import replaces the bytecode and stores the new implementation
      new_implementation_hash = insert(:address).hash
      updated_proxy = update_code(proxy, eip1167_code(new_implementation_hash))
      update_code(other_contract, "0x6080")

      assert {1, nil} = Implementation.upsert_bytecode_implementations([updated_proxy])

      # the import of the previous bytecode finishes later
      assert {0, nil} = Implementation.upsert_bytecode_implementations([proxy, other_contract])

      assert %Implementation{address_hashes: [^new_implementation_hash]} =
               Implementation.get_proxy_implementations(proxy.hash)

      refute_implementations(other_contract.hash)
    end

    test "deletes the record when the bytecode is not a proxy anymore", %{implementation_hash: implementation_hash} do
      recreated = insert(:address, contract_code: eip1167_code(implementation_hash))
      self_reference = insert(:address, contract_code: eip1167_code(implementation_hash))
      other_type = insert(:address, contract_code: eip1167_code(implementation_hash))

      assert {3, nil} = Implementation.upsert_bytecode_implementations([recreated, self_reference, other_type])

      # a record of a proxy type which isn't resolved by the bytecode is kept
      Implementation
      |> where([implementation], implementation.proxy_address_hash == ^other_type.hash)
      |> Repo.update_all(set: [proxy_type: :eip1967])

      recreated = update_code(recreated, "0x6080")
      self_reference = update_code(self_reference, eip1167_code(self_reference.hash))
      other_type = update_code(other_type, "0x6080")

      assert {0, nil} = Implementation.upsert_bytecode_implementations([recreated, self_reference, other_type])

      refute_implementations(recreated.hash)
      refute_implementations(self_reference.hash)

      assert %Implementation{proxy_type: :eip1967} = Implementation.get_proxy_implementations(other_type.hash)
    end

    test "leaves an ERC-7760 proxy followed by the minimal proxy sequence on demand", %{
      implementation_hash: implementation_hash
    } do
      # the UUPS variant with immutable arguments, which contain the sequence of a minimal proxy
      erc7760_code =
        "0x363d3d373d3d363d7f360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc545af43d6000803e6038573d6000fd5b3d6000f3" <>
          "3d3d3d3d363d3d37363d73" <> hex(implementation_hash)

      proxy = insert(:address, contract_code: erc7760_code)

      assert {0, nil} = Implementation.upsert_bytecode_implementations([proxy])

      refute_implementations(proxy.hash)
    end

    defp eip1167_code(implementation_hash),
      do: "0x363d3d373d3d3d363d73" <> hex(implementation_hash) <> "5af43d82803e903d91602b57fd5bf3"

    defp hex(address_hash), do: address_hash |> to_string() |> String.trim_leading("0x")

    defp update_code(address, code) do
      {:ok, data} = Chain.Data.cast(code)

      address
      |> Ecto.Changeset.change(contract_code: data)
      |> Repo.update!()
    end
  end

  def assert_exact_name_and_address(address_hash, implementation_address_hash, implementation_name) do
    implementation = Implementation.get_proxy_implementations(address_hash)
    assert implementation.proxy_type
    assert implementation.updated_at
    assert implementation.names == [implementation_name]

    assert to_string(implementation.address_hashes |> Enum.at(0)) ==
             to_string(implementation_address_hash)
  end

  def assert_implementation_name(address_hash) do
    implementation = Implementation.get_proxy_implementations(address_hash)
    assert implementation.proxy_type
    assert implementation.updated_at
    assert implementation.names
  end

  def refute_implementations(address_hash) do
    implementations = Implementation.get_proxy_implementations(address_hash)
    refute implementations
  end

  def assert_empty_implementation(address_hash) do
    implementation = Implementation.get_proxy_implementations(address_hash)
    assert is_nil(implementation.proxy_type)
    assert implementation.updated_at
    assert implementation.names == []
    assert implementation.address_hashes == []
    assert is_nil(implementation.conflicting_proxy_types)
    assert is_nil(implementation.conflicting_address_hashes)
  end
end
