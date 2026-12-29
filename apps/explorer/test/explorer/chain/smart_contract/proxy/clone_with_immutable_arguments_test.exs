# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.Proxy.CloneWithImmutableArgumentsTest do
  use Explorer.DataCase

  alias Explorer.Chain.SmartContract.Proxy
  alias Explorer.Chain.SmartContract.Proxy.CloneWithImmutableArguments

  # Test address hex (20 bytes = 40 hex chars)
  @test_impl_address "1234567890123456789012345678901234567890"
  @test_impl_address_2 "AABBCCDDEE11223344556677889900112233AABB"

  describe "quick_resolve_implementations/2 with wighawag variant" do
    test "returns implementation address hash for valid wighawag proxy address" do
      # wighawag variant bytecode pattern
      # 0x3D3D3D3D363D3D3761 (9 bytes) + extra length (2 bytes) + 0x603736393661 (6 bytes) + extra length (2 bytes) +
      # 0x013D73 (3 bytes) + implementation address (20 bytes) + 0x5AF43D3D93803E603557FD5BF3 (13 bytes) +
      # immutable arguments data followed by its 2-byte length (extra length = data length + 2)
      bytecode =
        "0x3D3D3D3D363D3D3761" <>
          "0002" <>
          "603736393661" <>
          "0002" <>
          "013D73" <>
          @test_impl_address <>
          "5AF43D3D93803E603557FD5BF3" <>
          "0000"

      proxy_address = insert(:address, contract_code: bytecode)
      {:ok, impl_hash} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash]}
    end

    test "returns implementation address hash for valid wighawag proxy with immutable arguments" do
      bytecode =
        "0x3D3D3D3D363D3D3761" <>
          "000B" <>
          "603736393661" <>
          "000B" <>
          "013D73" <>
          @test_impl_address <>
          "5AF43D3D93803E603557FD5BF3" <>
          "DEADBEEF1234567890" <>
          "0009"

      proxy_address = insert(:address, contract_code: bytecode)
      {:ok, impl_hash} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash]}
    end

    test "returns nil for wighawag prefix followed by code delegating to another address" do
      # the template address is popped from the stack and replaced with another one before DELEGATECALL
      bytecode =
        "0x3D3D3D3D363D3D3761" <>
          "0000" <>
          "603736393661" <>
          "0000" <>
          "013D73" <>
          @test_impl_address <>
          "5073" <>
          @test_impl_address_2 <>
          "5AF43D3D93803E604B57FD5BF3"

      proxy_address = insert(:address, contract_code: bytecode)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "returns nil for wighawag proxy with non-wighawag tail" do
      bytecode =
        "0x3D3D3D3D363D3D3761" <>
          "0002" <>
          "603736393661" <>
          "0002" <>
          "013D73" <>
          @test_impl_address <>
          "5AF43D82803E903D91602B57FD5BF3"

      proxy_address = insert(:address, contract_code: bytecode)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "returns nil for wighawag proxy with mismatching extra lengths" do
      bytecode =
        "0x3D3D3D3D363D3D3761" <>
          "AABB" <>
          "603736393661" <>
          "CCDD" <>
          "013D73" <>
          @test_impl_address <>
          "5AF43D3D93803E603557FD5BF3"

      proxy_address = insert(:address, contract_code: bytecode)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "returns nil for invalid wighawag proxy address" do
      proxy_address = insert(:address, contract_code: "0x60806040")

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "returns nil for proxy address without contract code" do
      proxy_address = insert(:address, contract_code: nil)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end
  end

  describe "quick_resolve_implementations/2 with solady variant" do
    test "returns implementation address hash for valid solady proxy address" do
      # solady variant bytecode pattern
      # 0x363d3d373d3d3d363d73 (10 bytes) + implementation address (20 bytes) + 0x5af43d3d93803e602a57fd5bf3 (13 bytes) + rest
      bytecode =
        "0x363d3d373d3d3d363d73" <>
          @test_impl_address <>
          "5af43d3d93803e602a57fd5bf3"

      proxy_address = insert(:address, contract_code: bytecode)
      {:ok, impl_hash} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash]}
    end

    test "returns implementation address hash for valid solady proxy with immutable arguments" do
      bytecode =
        "0x363d3d373d3d3d363d73" <>
          @test_impl_address <>
          "5af43d3d93803e602a57fd5bf3" <>
          "AABBCCDDEE11223344556677" <>
          "8899"

      proxy_address = insert(:address, contract_code: bytecode)
      {:ok, impl_hash} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash]}
    end

    test "returns nil for invalid solady proxy address" do
      proxy_address = insert(:address, contract_code: "0x60806040")

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end
  end

  describe "quick_resolve_implementations/2 with OpenZeppelin variant" do
    test "returns implementation address hash for valid OpenZeppelin proxy with immutable arguments" do
      # OpenZeppelin Clones.cloneWithImmutableArgs: the EIP-1167 runtime code followed by the arguments
      bytecode =
        "0x363d3d373d3d3d363d73" <>
          @test_impl_address <>
          "5af43d82803e903d91602b57fd5bf3" <>
          "AABBCCDDEE11223344556677"

      proxy_address = insert(:address, contract_code: bytecode)
      {:ok, impl_hash} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash]}
    end

    test "returns implementation address hash for a deployed OpenZeppelin clone" do
      # The whole runtime code of an ERC-20 token clone on Robinhood Chain
      # (0x02a5daFdBF51a7589C5eE45a6F1C00c5C51C7016), its arguments ABI-encoded
      bytecode =
        "0x363d3d373d3d3d363d733d1b11a106c6235704aa1b27f70683dfec4fa2435af43d82803e903d91602b57fd5bf3" <>
          "0000000000000000000000000000000000000000000000000000000000000001" <>
          "0000000000000000000000000000000000000000000000000000000000000080" <>
          "00000000000000000000000000000000000000000000000000000000000000c0" <>
          "0000000000000000000000000000000000000000000000000000000000000100" <>
          "000000000000000000000000000000000000000000000000000000000000000a" <>
          "6d617878696e672e616400000000000000000000000000000000000000000000" <>
          "0000000000000000000000000000000000000000000000000000000000000004" <>
          "4d41585800000000000000000000000000000000000000000000000000000000" <>
          "0000000000000000000000000000000000000000000000000000000000000061" <>
          "68747470733a2f2f6d617878696e672e61642f76312f6d657461646174612f30" <>
          "7864643336626230623964656236323634666361303461633964623437303633" <>
          "6438366165663161383137353765323566386161613030373366636235373231" <>
          "6500000000000000000000000000000000000000000000000000000000000000"

      proxy_address = insert(:address, contract_code: bytecode)
      {:ok, impl_hash} = Explorer.Chain.Hash.Address.cast("0x3d1b11a106c6235704aa1b27f70683dfec4fa243")

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash]}
    end

    test "returns nil for a plain EIP-1167 clone without arguments" do
      bytecode =
        "0x363d3d373d3d3d363d73" <>
          @test_impl_address <>
          "5af43d82803e903d91602b57fd5bf3"

      proxy_address = insert(:address, contract_code: bytecode)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "returns nil when the code after the implementation address differs from the EIP-1167 runtime code" do
      # each bytecode deviates from the 15-byte tail by a single byte and is followed by arguments
      for altered_tail <- [
            # CALL instead of DELEGATECALL
            "5af13d82803e903d91602b57fd5bf3",
            # another jump destination
            "5af43d82803e903d91602c57fd5bf3",
            # STOP instead of RETURN
            "5af43d82803e903d91602b57fd5b00"
          ] do
        bytecode =
          "0x363d3d373d3d3d363d73" <>
            @test_impl_address <>
            altered_tail <>
            "AABBCCDDEE11223344556677"

        proxy_address = insert(:address, contract_code: bytecode)

        assert CloneWithImmutableArguments.quick_resolve_implementations(
                 proxy_address,
                 :clone_with_immutable_arguments
               ) == nil
      end
    end

    test "returns nil when the code before the implementation address differs from the EIP-1167 runtime code" do
      bytecode =
        "0x363d3d373d3d3d363d74" <>
          @test_impl_address <>
          "5af43d82803e903d91602b57fd5bf3" <>
          "AABBCCDDEE11223344556677"

      proxy_address = insert(:address, contract_code: bytecode)

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end
  end

  describe "proxy type resolution" do
    setup do
      {:ok, impl_hash} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address)

      %{impl_hash: impl_hash}
    end

    test "OpenZeppelin clone with immutable arguments is resolved as :clone_with_immutable_arguments",
         %{impl_hash: impl_hash} do
      bytecode =
        "0x363d3d373d3d3d363d73" <>
          @test_impl_address <>
          "5af43d82803e903d91602b57fd5bf3" <>
          "AA"

      proxy_address = insert(:address, contract_code: bytecode)

      assert %{proxy_type: :clone_with_immutable_arguments, address_hashes: [^impl_hash]} =
               Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end

    test "plain EIP-1167 clone without arguments is resolved as :eip1167", %{impl_hash: impl_hash} do
      bytecode =
        "0x363d3d373d3d3d363d73" <>
          @test_impl_address <>
          "5af43d82803e903d91602b57fd5bf3"

      proxy_address = insert(:address, contract_code: bytecode)

      assert %{proxy_type: :eip1167, address_hashes: [^impl_hash]} =
               Proxy.try_to_get_implementation_from_known_proxy_patterns(proxy_address)
    end
  end

  describe "quick_resolve_implementations/2 edge cases" do
    test "returns nil for empty contract code" do
      proxy_address = insert(:address, contract_code: "0x")

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "returns nil for bytecode matching wighawag prefix but too short" do
      proxy_address = insert(:address, contract_code: "0x3D3D3D3D363D3D3761AABB")

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "returns nil for bytecode matching solady prefix but too short" do
      proxy_address = insert(:address, contract_code: "0x363d3d373d3d3d363d73")

      assert CloneWithImmutableArguments.quick_resolve_implementations(proxy_address, :clone_with_immutable_arguments) ==
               nil
    end

    test "correctly distinguishes between wighawag and solady variants" do
      # Wighawag variant
      wighawag_bytecode =
        "0x3D3D3D3D363D3D3761" <>
          "0002" <>
          "603736393661" <>
          "0002" <>
          "013D73" <>
          @test_impl_address <>
          "5AF43D3D93803E603557FD5BF3" <>
          "0000"

      wighawag_proxy = insert(:address, contract_code: wighawag_bytecode)

      # Solady variant - use different address for distinction
      solady_bytecode =
        "0x363d3d373d3d3d363d73" <>
          @test_impl_address_2 <>
          "5af43d3d93803e602a57fd5bf3"

      solady_proxy = insert(:address, contract_code: solady_bytecode)

      {:ok, impl_hash_1} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address)
      {:ok, impl_hash_2} = Explorer.Chain.Hash.Address.cast("0x" <> @test_impl_address_2)

      assert CloneWithImmutableArguments.quick_resolve_implementations(wighawag_proxy, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash_1]}

      assert CloneWithImmutableArguments.quick_resolve_implementations(solady_proxy, :clone_with_immutable_arguments) ==
               {:ok, [impl_hash_2]}
    end
  end
end
