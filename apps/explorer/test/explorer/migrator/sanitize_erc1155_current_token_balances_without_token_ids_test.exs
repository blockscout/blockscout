# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeErc1155CurrentTokenBalancesWithoutTokenIdsTest do
  use Explorer.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox

  alias Explorer.Chain.Address.CurrentTokenBalance
  alias Explorer.Chain.Cache.ChainId
  alias Explorer.Chain.Cache.Counters.Consolidation
  alias Explorer.Chain.MultichainSearchDb.BalancesExportQueue
  alias Explorer.Chain.{Token, Wei}
  alias Explorer.MicroserviceInterfaces.MultichainSearch

  alias Explorer.Migrator.{
    AddressCurrentTokenBalanceTokenType,
    MigrationStatus,
    SanitizeErc1155CurrentTokenBalancesWithoutTokenIds
  }

  alias Explorer.TestHelper

  @migration_name "sanitize_erc_1155_current_token_balances_without_token_ids"

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    MigrationStatus.set_status(AddressCurrentTokenBalanceTokenType.migration_name(), "completed")

    # the tokens with reset counters are recounted at the end up to the safe
    # block, which is the head block here
    initial_consolidation_config = Application.get_env(:explorer, Consolidation)

    Application.put_env(
      :explorer,
      Consolidation,
      Keyword.merge(initial_consolidation_config || [], safe_block_lag: 0)
    )

    on_exit(fn -> Application.put_env(:explorer, Consolidation, initial_consolidation_config) end)

    insert(:block, number: 0)
    insert(:block, number: 100)

    # some tests rely on the order of the table pages, while the free pages left
    # by a vacuum are reused in any order
    Repo.query!("TRUNCATE address_current_token_balances")

    :ok
  end

  describe "SanitizeErc1155CurrentTokenBalancesWithoutTokenIds" do
    test "deletes ERC-1155 balances without token id and updates holder counts" do
      token = insert(:token, type: "ERC-1155", holder_count: 2)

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

      assert %Token{holder_count: 1} = Repo.get(Token, token.contract_address_hash)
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
      token = insert(:token, type: "ERC-1155", holder_count: 2)

      processed = insert_balance(token, nil, 5)
      insert_page_of_other_balances(insert(:token, type: "ERC-20"))
      not_processed = insert_balance(token, nil, 5)

      assert page(processed) < page(not_processed)

      MigrationStatus.set_status(@migration_name, "started")

      MigrationStatus.update_meta(@migration_name, %{
        "page" => page(not_processed),
        "max_page" => page(not_processed) + 1,
        "relation_filenode" => relation_filenode()
      })

      SanitizeErc1155CurrentTokenBalancesWithoutTokenIds.start_link([])
      wait_for_migration_completion()

      assert Repo.get(CurrentTokenBalance, processed.id)
      refute Repo.get(CurrentTokenBalance, not_processed.id)
      assert %Token{holder_count: 1} = Repo.get(Token, token.contract_address_hash)
    end

    test "restarts the scan when the table was rewritten" do
      balance = insert_balance(insert(:token, type: "ERC-1155"), nil, 5)
      scanned_page = page(balance) + 1

      MigrationStatus.set_status(@migration_name, "started")

      # the scan reached the end of a table which was rewritten since its start
      MigrationStatus.update_meta(@migration_name, %{
        "page" => scanned_page,
        "max_page" => scanned_page,
        "relation_filenode" => 0
      })

      SanitizeErc1155CurrentTokenBalancesWithoutTokenIds.start_link([])
      wait_for_migration_completion()

      refute Repo.get(CurrentTokenBalance, balance.id)
    end

    test "recounts the holders of the tokens with deleted holders" do
      # the holder count is off, as if a concurrent import missed a change
      token = insert(:token, type: "ERC-1155", holder_count: 5, counters_updated_at: 10)
      insert_balance(token, nil, 5)
      address = insert(:address)
      insert_balance(token, nil, 5, address)
      insert_balance(token, 1, 5, address)

      not_holders_token = insert(:token, type: "ERC-1155", holder_count: 0, counters_updated_at: 10)
      insert_balance(not_holders_token, nil, nil)

      run_migration()

      safe_block = Consolidation.safe_block()

      assert %Token{holder_count: 1, counters_updated_at: ^safe_block} = Repo.get(Token, token.contract_address_hash)
      assert %Token{counters_updated_at: 10} = Repo.get(Token, not_holders_token.contract_address_hash)
    end

    test "recounts the tokens whose counters were reset before a restart" do
      MigrationStatus.set_status(@migration_name, "started")

      token = insert(:token, type: "ERC-1155", holder_count: 5, counters_updated_at: nil)
      insert_balance(token, 1, 5)

      SanitizeErc1155CurrentTokenBalancesWithoutTokenIds.start_link([])
      wait_for_migration_completion()

      safe_block = Consolidation.safe_block()

      assert %Token{holder_count: 1, counters_updated_at: ^safe_block} = Repo.get(Token, token.contract_address_hash)
    end

    test "leaves the tokens not affected by the deletion to the counters backfill" do
      # never consolidated, e.g. the backfill hasn't reached it or is disabled
      not_affected_token = insert(:token, type: "ERC-1155", holder_count: 5, counters_updated_at: nil)
      insert_balance(not_affected_token, 1, 5)

      token = insert(:token, type: "ERC-1155", holder_count: 5, counters_updated_at: 10)
      insert_balance(token, nil, 5)

      run_migration()

      safe_block = Consolidation.safe_block()

      assert %Token{holder_count: 0, counters_updated_at: ^safe_block} = Repo.get(Token, token.contract_address_hash)

      assert %Token{holder_count: 5, counters_updated_at: nil} =
               Repo.get(Token, not_affected_token.contract_address_hash)
    end

    test "doesn't complete before the tokens with reset counters are recounted" do
      # a lag above any block number leaves no safe block
      Application.put_env(
        :explorer,
        Consolidation,
        Keyword.merge(Application.get_env(:explorer, Consolidation), safe_block_lag: 1_000_000_000)
      )

      token = insert(:token, type: "ERC-1155", holder_count: 1, counters_updated_at: 10)
      balance = insert_balance(token, nil, 5)

      # the migration keeps waiting for a safe block, so the test stops it
      {:ok, pid} = SanitizeErc1155CurrentTokenBalancesWithoutTokenIds.start_link([])
      Process.unlink(pid)
      on_exit(fn -> Process.exit(pid, :kill) end)

      wait_until(fn -> is_nil(Repo.get(CurrentTokenBalance, balance.id)) end)
      Process.sleep(200)

      assert Process.alive?(pid)
      assert MigrationStatus.get_status(@migration_name) == "started"
      assert %Token{holder_count: 0, counters_updated_at: nil} = Repo.get(Token, token.contract_address_hash)
    end

    test "retries a failed recount a limited number of times" do
      token = insert(:token, type: "ERC-1155", holder_count: 1, counters_updated_at: 10)
      insert_balance(token, nil, 5)

      # the transfers can't be counted, so every recount fails
      Repo.query!("ALTER TABLE token_transfers RENAME TO renamed_token_transfers")

      log = capture_log(fn -> run_migration() end)

      # the first pass and 3 extra ones
      assert ~r/Failed to recalculate counters for token/ |> Regex.scan(log) |> Enum.count() == 4
      assert %Token{counters_updated_at: nil} = Repo.get(Token, token.contract_address_hash)
    end

    test "zeroes the deleted positive balances in the Multichain Search export queue" do
      Supervisor.terminate_child(Explorer.Supervisor, ChainId.child_id())
      Supervisor.restart_child(Explorer.Supervisor, ChainId.child_id())
      multichain_configuration = Application.get_env(:explorer, MultichainSearch)

      on_exit(fn ->
        Application.put_env(:explorer, MultichainSearch, multichain_configuration)
      end)

      bypass = Bypass.open()

      Application.put_env(:explorer, MultichainSearch,
        service_url: "http://localhost:#{bypass.port}",
        addresses_chunk_size: 7_000
      )

      TestHelper.get_chain_id_mock()

      token = insert(:token, type: "ERC-1155")
      %CurrentTokenBalance{address_hash: address_hash} = insert_balance(token, nil, 5)
      insert_balance(token, nil, nil)

      run_migration()

      assert [%BalancesExportQueue{address_hash: ^address_hash, token_id: nil, value: %Wei{value: value}}] =
               Repo.all(BalancesExportQueue)

      assert Decimal.equal?(value, 0)
    end
  end

  defp insert_page_of_other_balances(token) do
    for _ <- 1..100, do: insert_balance(token, nil, 5, insert(:address), "ERC-20")
  end

  defp relation_filenode do
    %{rows: [[relation_filenode]]} = Repo.query!("SELECT pg_relation_filenode('address_current_token_balances')")

    relation_filenode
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

  defp wait_until(condition, retries \\ 100) do
    cond do
      condition.() ->
        :ok

      retries == 0 ->
        flunk("the condition was not met in time")

      true ->
        Process.sleep(50)
        wait_until(condition, retries - 1)
    end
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
