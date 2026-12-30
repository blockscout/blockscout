# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SmartContract.VerifiedContractAddressesQueryTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.SmartContract.VerifiedContractAddressesQuery
  alias Explorer.PagingOptions

  describe "list/1" do
    test "orders by smart_contract id desc when sorting is absent" do
      contracts = insert_list(4, :smart_contract)

      addresses = VerifiedContractAddressesQuery.list()

      assert Enum.map(addresses, & &1.smart_contract.id) ==
               contracts |> Enum.map(& &1.id) |> Enum.sort(:desc)
    end

    test "loads smart contracts without the source code, the ABI and other large fields" do
      contract =
        insert(:smart_contract,
          compiler_settings: %{"optimizer" => %{"enabled" => true}},
          external_libraries: [%{name: "Library", address_hash: "0x0000000000000000000000000000000000000001"}]
        )

      for options <- [[], [sorting: [{:desc_nulls_last, :transactions_count}]]] do
        assert [%{smart_contract: smart_contract}] = VerifiedContractAddressesQuery.list(options)

        assert smart_contract.name == contract.name
        assert smart_contract.compiler_version == contract.compiler_version
        assert smart_contract.abi == nil
        assert smart_contract.contract_source_code == nil
        assert smart_contract.compiler_settings == nil
        assert smart_contract.external_libraries == []
      end
    end

    test "pages with cursor key when sorting is present" do
      for balance <- 0..5 do
        address = insert(:address, fetched_coin_balance: balance, verified: true)
        insert(:smart_contract, address_hash: address.hash, address: address)
      end

      sorting = [{:asc_nulls_first, :fetched_coin_balance}]
      page_size = 3

      first_page =
        VerifiedContractAddressesQuery.list(
          sorting: sorting,
          paging_options: %PagingOptions{page_size: page_size}
        )

      cursor = List.last(first_page)

      second_page =
        VerifiedContractAddressesQuery.list(
          sorting: sorting,
          paging_options: %PagingOptions{
            page_size: page_size,
            key: %{
              fetched_coin_balance: cursor.fetched_coin_balance,
              hash: cursor.hash
            }
          }
        )

      assert Enum.map(first_page, &Decimal.to_integer(&1.fetched_coin_balance.value)) == [0, 1, 2]
      assert Enum.map(second_page, &Decimal.to_integer(&1.fetched_coin_balance.value)) == [3, 4, 5]
    end

    test "searches by contract name and address hash" do
      insert_list(3, :smart_contract)

      # cspell:disable
      target_name = "very-unique-smart-contract-name-1"
      # cspell:enable

      name_contract = insert(:smart_contract, name: target_name)
      hash_contract = insert(:smart_contract)

      [name_result] = VerifiedContractAddressesQuery.list(search: target_name)

      [hash_result] =
        VerifiedContractAddressesQuery.list(search: String.downcase(to_string(hash_contract.address_hash)))

      assert name_result.smart_contract.id == name_contract.id
      assert name_result.smart_contract.name == target_name

      assert hash_result.smart_contract.id == hash_contract.id
      assert hash_result.hash == hash_contract.address_hash
    end

    test "treats %, _ and \\ literally in search when sorting is absent" do
      # cspell:disable
      fixtures = [
        %{target: "literal%percent-contract", decoy: "literalXpercent-contract"},
        %{target: "literal_under_contract", decoy: "literalXunder_contract"},
        %{target: "literal\\backslash-contract", decoy: "literalbackslash-contract"}
      ]

      # cspell:enable

      for %{target: target_name, decoy: decoy_name} <- fixtures do
        target_contract = insert(:smart_contract, name: target_name)
        decoy_contract = insert(:smart_contract, name: decoy_name)

        assert_search_matches_only(target_name, target_contract.id, decoy_contract.id)
      end
    end

    test "treats %, _ and \\ literally in search when sorting is present" do
      options = [sorting: []]

      # cspell:disable
      fixtures = [
        %{target: "sorted-literal%percent-contract", decoy: "sorted-literalXpercent-contract"},
        %{target: "sorted-literal_under_contract", decoy: "sorted-literalXunder_contract"},
        %{target: "sorted-literal\\backslash-contract", decoy: "sorted-literalbackslash-contract"}
      ]

      # cspell:enable

      for %{target: target_name, decoy: decoy_name} <- fixtures do
        target_contract = insert(:smart_contract, name: target_name)
        decoy_contract = insert(:smart_contract, name: decoy_name)

        assert_search_matches_only(target_name, target_contract.id, decoy_contract.id, options)
      end
    end
  end

  describe "list/1 with sorting, verified flag reliable" do
    setup do
      BackgroundMigrations.set_sanitize_verified_addresses_finished(true)
      on_exit(fn -> BackgroundMigrations.set_sanitize_verified_addresses_finished(nil) end)
    end

    test "ascending order puts nulls first and breaks ties by hash descending, across pages" do
      addresses = insert_verified_contract_addresses([nil, nil, 0, 1, 1, 1, 5, 5, 7])

      expected =
        addresses
        |> Enum.sort_by(&{&1.transactions_count || -1, &1.hash.bytes}, fn {count_a, hash_a}, {count_b, hash_b} ->
          count_a < count_b or (count_a == count_b and hash_a >= hash_b)
        end)
        |> Enum.map(& &1.hash)

      assert all_pages([{:asc_nulls_first, :transactions_count}], 2) == expected
    end

    test "descending order puts nulls last and breaks ties by hash ascending, across pages" do
      addresses = insert_verified_contract_addresses([nil, nil, 0, 1, 1, 1, 5, 5, 7])

      expected =
        addresses
        |> Enum.sort_by(&{&1.transactions_count || -1, &1.hash.bytes}, fn {count_a, hash_a}, {count_b, hash_b} ->
          count_a > count_b or (count_a == count_b and hash_a <= hash_b)
        end)
        |> Enum.map(& &1.hash)

      assert all_pages([{:desc_nulls_last, :transactions_count}], 2) == expected
    end

    test "applies language filter and search together with sorting" do
      [first, second] =
        for count <- [1, 2] do
          address = insert(:address, transactions_count: count, verified: true)
          insert(:smart_contract, address_hash: address.hash, address: address, language: :vyper, name: "SortedVault")
          address
        end

      other = insert(:address, transactions_count: 3, verified: true)
      insert(:smart_contract, address_hash: other.hash, address: other, language: :solidity, name: "Other")

      sorting = [{:desc_nulls_last, :transactions_count}]

      assert [second.hash, first.hash] ==
               [sorting: sorting, filter: :vyper] |> VerifiedContractAddressesQuery.list() |> Enum.map(& &1.hash)

      assert [second.hash, first.hash] ==
               [sorting: sorting, search: "sortedvault"] |> VerifiedContractAddressesQuery.list() |> Enum.map(& &1.hash)
    end
  end

  describe "list/1 with sorting, verified flag not reliable" do
    setup do
      BackgroundMigrations.set_sanitize_verified_addresses_finished(false)
      on_exit(fn -> BackgroundMigrations.set_sanitize_verified_addresses_finished(nil) end)
    end

    test "lists contracts whose address is not marked as verified yet" do
      [marked] = insert_verified_contract_addresses([1])

      not_marked = insert(:address, transactions_count: 2, verified: false)
      insert(:smart_contract, address_hash: not_marked.hash, address: not_marked)

      assert all_pages([{:desc_nulls_last, :transactions_count}], 1) == [not_marked.hash, marked.hash]
      assert all_pages([{:asc_nulls_first, :transactions_count}], 1) == [marked.hash, not_marked.hash]

      assert VerifiedContractAddressesQuery.list() |> Enum.map(& &1.hash) |> Enum.sort() ==
               Enum.sort([marked.hash, not_marked.hash])
    end
  end

  defp insert_verified_contract_addresses(transactions_counts) do
    for transactions_count <- transactions_counts do
      address = insert(:address, transactions_count: transactions_count, verified: true)
      insert(:smart_contract, address_hash: address.hash, address: address)
      address
    end
  end

  # Walks the whole list page by page the way the API does, passing the last
  # item of a page as the key of the next one.
  defp all_pages(sorting, page_size, key \\ nil, acc \\ []) do
    page =
      VerifiedContractAddressesQuery.list(
        sorting: sorting,
        paging_options: %PagingOptions{page_size: page_size, key: key}
      )

    hashes = acc ++ Enum.map(page, & &1.hash)

    case List.last(page) do
      nil ->
        hashes

      %{hash: hash, transactions_count: transactions_count} when length(page) == page_size ->
        all_pages(sorting, page_size, %{hash: hash, transactions_count: transactions_count}, hashes)

      _ ->
        hashes
    end
  end

  defp assert_search_matches_only(
         search_string,
         expected_contract_id,
         unexpected_contract_id,
         options \\ []
       ) do
    [result] = VerifiedContractAddressesQuery.list(Keyword.merge(options, search: search_string))

    assert result.smart_contract.id == expected_contract_id
    refute result.smart_contract.id == unexpected_contract_id
  end
end
