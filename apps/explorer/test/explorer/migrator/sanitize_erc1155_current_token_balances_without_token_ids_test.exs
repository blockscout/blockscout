# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeErc1155CurrentTokenBalancesWithoutTokenIdsTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.Address.CurrentTokenBalance
  alias Explorer.Chain.Token

  alias Explorer.Migrator.{
    AddressCurrentTokenBalanceTokenType,
    MigrationStatus,
    SanitizeErc1155CurrentTokenBalancesWithoutTokenIds
  }

  @migration_name "sanitize_erc_1155_current_token_balances_without_token_ids"

  setup do
    MigrationStatus.set_status(AddressCurrentTokenBalanceTokenType.migration_name(), "completed")
    :ok
  end

  describe "SanitizeErc1155CurrentTokenBalancesWithoutTokenIds" do
    test "deletes ERC-1155 balances without token id and updates holder counts" do
      insert(:block)
      token = insert(:token, type: "ERC-1155", holder_count: 10)

      # the only positive balance of the address: it stops being a holder
      only_balance = insert_balance(token, nil, 5)
      # the address keeps being a holder thanks to the balance with token id
      address = insert(:address)
      insert_balance(token, nil, 5, address)
      with_token_id = insert_balance(token, 1, 5, address)
      # not a holder before
      not_fetched = insert_balance(token, nil, nil)

      fungible_token = insert(:token, type: "ERC-20", holder_count: 10)
      fungible = insert_balance(fungible_token, nil, 5, insert(:address), "ERC-20")
      # the type of the balance doesn't match the type of the token
      mismatched_type = insert_balance(fungible_token, nil, 5)

      run_migration()

      assert [with_token_id.id, fungible.id, mismatched_type.id] |> Enum.sort() ==
               CurrentTokenBalance |> Repo.all() |> Enum.map(& &1.id) |> Enum.sort()

      refute Repo.get(CurrentTokenBalance, only_balance.id)
      refute Repo.get(CurrentTokenBalance, not_fetched.id)

      assert %Token{holder_count: 9} = Repo.get(Token, token.contract_address_hash)
      assert %Token{holder_count: 10} = Repo.get(Token, fungible_token.contract_address_hash)
    end

    test "scans the table page by page" do
      initial_config = Application.get_env(:explorer, SanitizeErc1155CurrentTokenBalancesWithoutTokenIds)

      Application.put_env(
        :explorer,
        SanitizeErc1155CurrentTokenBalancesWithoutTokenIds,
        Keyword.merge(initial_config || [], batch_size: 1)
      )

      on_exit(fn ->
        Application.put_env(:explorer, SanitizeErc1155CurrentTokenBalancesWithoutTokenIds, initial_config)
      end)

      insert(:block)
      token = insert(:token, type: "ERC-1155", holder_count: 3)
      fungible_token = insert(:token, type: "ERC-20")

      # the balances to delete are spread over several pages by other balances
      balances =
        for _ <- 1..3 do
          balance = insert_balance(token, nil, 5)
          insert_page_of_other_balances(fungible_token)
          balance
        end

      assert balances |> Enum.map(&page/1) |> Enum.uniq() |> Enum.count() == 3

      run_migration()

      refute Enum.any?(balances, &Repo.get(CurrentTokenBalance, &1.id))
      assert %Token{holder_count: 0} = Repo.get(Token, token.contract_address_hash)
    end

    test "continues from the saved page" do
      insert(:block)
      token = insert(:token, type: "ERC-1155", holder_count: 2)

      processed = insert_balance(token, nil, 5)
      insert_page_of_other_balances(insert(:token, type: "ERC-20"))
      not_processed = insert_balance(token, nil, 5)

      assert page(processed) < page(not_processed)

      MigrationStatus.set_status(@migration_name, "started")

      MigrationStatus.update_meta(@migration_name, %{
        "page" => page(not_processed),
        "max_page" => page(not_processed) + 1
      })

      SanitizeErc1155CurrentTokenBalancesWithoutTokenIds.start_link([])
      wait_for_migration_completion()

      assert Repo.get(CurrentTokenBalance, processed.id)
      refute Repo.get(CurrentTokenBalance, not_processed.id)
      assert %Token{holder_count: 1} = Repo.get(Token, token.contract_address_hash)
    end
  end

  defp insert_page_of_other_balances(token) do
    for _ <- 1..100, do: insert_balance(token, nil, 5, insert(:address), "ERC-20")
  end

  defp page(%CurrentTokenBalance{id: id}) do
    %{rows: [[page]]} =
      Repo.query!("SELECT (ctid::text::point)[0]::bigint FROM address_current_token_balances WHERE id = $1", [id])

    page
  end

  defp insert_balance(token, token_id, value, address \\ insert(:address), token_type \\ "ERC-1155") do
    insert(:address_current_token_balance,
      address: address,
      token_contract_address_hash: token.contract_address_hash,
      token_id: token_id,
      token_type: token_type,
      value: value
    )
  end

  defp run_migration do
    assert MigrationStatus.get_status(@migration_name) == nil

    SanitizeErc1155CurrentTokenBalancesWithoutTokenIds.start_link([])
    wait_for_migration_completion()
  end

  defp wait_for_migration_completion(retries \\ 100) do
    cond do
      MigrationStatus.get_status(@migration_name) == "completed" ->
        :ok

      retries == 0 ->
        flunk("#{@migration_name} migration did not complete in time")

      true ->
        Process.sleep(50)
        wait_for_migration_completion(retries - 1)
    end
  end
end
