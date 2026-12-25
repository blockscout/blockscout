# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeErc721TokenInstanceOwnersTest do
  use Explorer.DataCase, async: false

  import Ecto.Query

  alias Explorer.Chain.Block
  alias Explorer.Chain.Token.Instance
  alias Explorer.Migrator.{MigrationStatus, SanitizeErc721TokenInstanceOwners, TokenTransferBlockConsensus}

  @migration_name "sanitize_erc_721_token_instance_owners"

  setup do
    MigrationStatus.set_status(TokenTransferBlockConsensus.migration_name(), "completed")
    :ok
  end

  describe "SanitizeErc721TokenInstanceOwners" do
    test "moves outdated owners to the latest consensus transfer" do
      token_address = insert_token("ERC-721")

      old_transfer = insert_transfer(token_address, 1)
      latest_transfer = insert_transfer(token_address, 1)
      insert_instance(token_address, 1, old_transfer)

      actual_transfer = insert_transfer(token_address, 2)
      insert_instance(token_address, 2, actual_transfer)

      run_migration()

      assert_owner(token_address, 1, latest_transfer)
      assert_owner(token_address, 2, actual_transfer)
    end

    test "moves outdated owners to the latest of several newer transfers" do
      token_address = insert_token("ERC-721")

      old_transfer = insert_transfer(token_address, 1)
      insert_transfer(token_address, 1)
      newer_transfer = insert_transfer(token_address, 1)
      latest_transfer = insert_next_transfer_in_block(token_address, 1, newer_transfer)
      insert_instance(token_address, 1, old_transfer)

      run_migration()

      assert_owner(token_address, 1, latest_transfer)
    end

    test "moves outdated owners to a later transfer of the same block" do
      token_address = insert_token("ERC-721")

      old_transfer = insert_transfer(token_address, 1)
      latest_transfer = insert_next_transfer_in_block(token_address, 1, old_transfer)
      insert_instance(token_address, 1, old_transfer)

      run_migration()

      assert_owner(token_address, 1, latest_transfer)
    end

    test "fills not set owners" do
      token_address = insert_token("ERC-721")

      transfer = insert_transfer(token_address, 1)
      insert(:token_instance, token_contract_address_hash: token_address.hash, token_id: 1, owner_address_hash: nil)

      run_migration()

      assert_owner(token_address, 1, transfer)
    end

    test "doesn't move owners back" do
      token_address = insert_token("ERC-721")

      insert_transfer(token_address, 1)
      non_consensus_transfer = insert_transfer(token_address, 1, block_consensus: false)
      insert_instance(token_address, 1, non_consensus_transfer)

      run_migration()

      assert_owner(token_address, 1, non_consensus_transfer)
    end

    test "skips transfers of blocks that lost consensus" do
      token_address = insert_token("ERC-721")

      old_transfer = insert_transfer(token_address, 1)
      previous_transfer = insert_transfer(token_address, 1)
      orphaned_transfer = insert_transfer(token_address, 1)
      insert_instance(token_address, 1, old_transfer)

      # the transfer is still marked consensus, as if it was selected right
      # before a reorg took its block out of consensus
      Repo.update_all(from(block in Block, where: block.hash == ^orphaned_transfer.block_hash), set: [consensus: false])

      run_migration()

      assert_owner(token_address, 1, previous_transfer)
    end

    test "loads a limited number of the latest transfers" do
      token_address = insert_token("ERC-721")

      old_transfer = insert_transfer(token_address, 1)
      insert_instance(token_address, 1, old_transfer)
      latest_transfer = 1..12 |> Enum.map(fn _ -> insert_transfer(token_address, 1) end) |> List.last()

      # the 10 latest transfers are orphaned, the consensus one before them isn't loaded
      orphaned_old_transfer = insert_transfer(token_address, 2)
      insert_instance(token_address, 2, orphaned_old_transfer)
      insert_transfer(token_address, 2)
      orphaned_block_hashes = for _ <- 1..10, do: insert_transfer(token_address, 2).block_hash
      Repo.update_all(from(block in Block, where: block.hash in ^orphaned_block_hashes), set: [consensus: false])

      run_migration()

      assert_owner(token_address, 1, latest_transfer)
      assert_owner(token_address, 2, orphaned_old_transfer)
    end

    test "skips instances of other token types" do
      token_address = insert_token("ERC-1155")

      insert_transfer(token_address, 1)
      insert(:token_instance, token_contract_address_hash: token_address.hash, token_id: 1, owner_address_hash: nil)

      run_migration()

      assert %Instance{owner_address_hash: nil} = get_instance(token_address, 1)
    end

    test "processes instances of several tokens batch by batch" do
      initial_config = Application.get_env(:explorer, SanitizeErc721TokenInstanceOwners)

      Application.put_env(
        :explorer,
        SanitizeErc721TokenInstanceOwners,
        Keyword.merge(initial_config || [], batch_size: 1, concurrency: 1)
      )

      on_exit(fn -> Application.put_env(:explorer, SanitizeErc721TokenInstanceOwners, initial_config) end)

      latest_transfers =
        for token_address <- [insert_token("ERC-721"), insert_token("ERC-721")], token_id <- [1, 2] do
          old_transfer = insert_transfer(token_address, token_id)
          latest_transfer = insert_transfer(token_address, token_id)
          insert_instance(token_address, token_id, old_transfer)

          {token_address, token_id, latest_transfer}
        end

      run_migration()

      for {token_address, token_id, latest_transfer} <- latest_transfers do
        assert_owner(token_address, token_id, latest_transfer)
      end
    end

    test "continues from the saved position" do
      token_address = insert_token("ERC-721")

      processed_transfer = insert_transfer(token_address, 1)
      insert_transfer(token_address, 1)
      insert_instance(token_address, 1, processed_transfer)

      old_transfer = insert_transfer(token_address, 2)
      latest_transfer = insert_transfer(token_address, 2)
      insert_instance(token_address, 2, old_transfer)

      MigrationStatus.set_status(@migration_name, "started")

      MigrationStatus.update_meta(@migration_name, %{
        "token_contract_address_hash" => to_string(token_address.hash),
        "token_id" => "1"
      })

      SanitizeErc721TokenInstanceOwners.start_link([])
      wait_for_migration_completion()

      assert_owner(token_address, 1, processed_transfer)
      assert_owner(token_address, 2, latest_transfer)
    end

    test "continues from a token id of the maximum size" do
      token_address = insert_token("ERC-721")
      max_token_id = 2 ** 256 - 1

      old_transfer = insert_transfer(token_address, max_token_id)
      latest_transfer = insert_transfer(token_address, max_token_id)
      insert_instance(token_address, max_token_id, old_transfer)

      run_migration()

      assert_owner(token_address, max_token_id, latest_transfer)
    end
  end

  defp insert_token(type) do
    token_address = insert(:contract_address)
    insert(:token, contract_address: token_address, type: type)
    token_address
  end

  defp insert_transfer(token_address, token_id, params \\ []) do
    transaction =
      :transaction
      |> insert()
      |> with_block()

    insert(
      :token_transfer,
      Keyword.merge(
        [
          token_ids: [token_id],
          token_type: "ERC-721",
          transaction: transaction,
          token_contract_address: token_address
        ],
        params
      )
    )
  end

  defp insert_next_transfer_in_block(token_address, token_id, transfer) do
    insert_transfer(token_address, token_id,
      transaction: transfer.transaction,
      block: transfer.block,
      block_number: transfer.block_number,
      log_index: transfer.log_index + 1
    )
  end

  defp insert_instance(token_address, token_id, owner_transfer) do
    insert(:token_instance,
      token_contract_address_hash: token_address.hash,
      token_id: token_id,
      owner_address_hash: owner_transfer.to_address_hash,
      owner_updated_at_block: owner_transfer.block_number,
      owner_updated_at_log_index: owner_transfer.log_index
    )
  end

  defp get_instance(token_address, token_id) do
    Repo.get_by(Instance, token_contract_address_hash: token_address.hash, token_id: token_id)
  end

  defp assert_owner(token_address, token_id, transfer) do
    owner_address_hash = transfer.to_address_hash
    block_number = transfer.block_number
    log_index = transfer.log_index

    assert %Instance{
             owner_address_hash: ^owner_address_hash,
             owner_updated_at_block: ^block_number,
             owner_updated_at_log_index: ^log_index
           } = get_instance(token_address, token_id)
  end

  defp run_migration do
    assert MigrationStatus.get_status(@migration_name) == nil

    SanitizeErc721TokenInstanceOwners.start_link([])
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
