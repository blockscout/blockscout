# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeIncorrectWETHTokenTransfersTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.TokenTransfer
  alias Explorer.Migrator.{SanitizeIncorrectWETHTokenTransfers, MigrationStatus}
  alias Explorer.Repo

  describe "SanitizeIncorrectWETHTokenTransfers" do
    test "Deletes not whitelisted WETH transfers and duplicated WETH transfers" do
      %{contract_address: token_address} = insert(:token, type: "ERC-20")
      block = insert(:block, consensus: true)
      burn_address = insert(:address, hash: "0x0000000000000000000000000000000000000000")

      insert(:token_transfer,
        from_address: insert(:address),
        block: block,
        block_number: block.number,
        token_contract_address: token_address,
        token_ids: nil
      )

      transaction_1 = :transaction |> insert() |> with_block()

      deposit_log =
        insert(:log,
          first_topic: TokenTransfer.weth_deposit_signature(),
          transaction: transaction_1,
          transaction_index: transaction_1.index,
          block_number: transaction_1.block_number,
          block: transaction_1.block
        )

      insert(:token_transfer,
        from_address: insert(:address),
        token_contract_address: token_address,
        block: deposit_log.block,
        block_number: deposit_log.block_number,
        transaction: deposit_log.transaction,
        log_index: deposit_log.index
      )

      transaction_2 = :transaction |> insert() |> with_block()

      withdrawal_log =
        insert(:log,
          first_topic: TokenTransfer.weth_withdrawal_signature(),
          transaction: transaction_2,
          transaction_index: transaction_2.index,
          block_number: transaction_2.block_number,
          block: transaction_2.block
        )

      insert(:token_transfer,
        from_address: insert(:address),
        token_contract_address: token_address,
        block: withdrawal_log.block,
        block_number: withdrawal_log.block_number,
        transaction: withdrawal_log.transaction,
        log_index: withdrawal_log.index
      )

      %{contract_address: whitelisted_token_address} = insert(:token, type: "ERC-20")

      env = Application.get_env(:explorer, Explorer.Chain.TokenTransfer)

      Application.put_env(
        :explorer,
        Explorer.Chain.TokenTransfer,
        env
        |> Keyword.put(:whitelisted_weth_contracts, [whitelisted_token_address |> to_string() |> String.downcase()])
        |> Keyword.put(:weth_token_transfers_filtering_enabled, true)
      )

      transaction_3 = :transaction |> insert() |> with_block()

      withdrawal_log =
        insert(:log,
          first_topic: TokenTransfer.weth_withdrawal_signature(),
          transaction: transaction_3,
          transaction_index: transaction_3.index,
          block_number: transaction_3.block_number,
          block: transaction_3.block
        )

      insert(:token_transfer,
        from_address: insert(:address),
        token_contract_address: whitelisted_token_address,
        block: withdrawal_log.block,
        block_number: withdrawal_log.block_number,
        transaction: withdrawal_log.transaction,
        log_index: withdrawal_log.index
      )

      transaction_4 = :transaction |> insert() |> with_block()

      deposit_log =
        insert(:log,
          first_topic: TokenTransfer.weth_deposit_signature(),
          transaction: transaction_4,
          transaction_index: transaction_4.index,
          block_number: transaction_4.block_number,
          block: transaction_4.block
        )

      insert(:token_transfer,
        from_address: insert(:address),
        token_contract_address: whitelisted_token_address,
        block: deposit_log.block,
        block_number: deposit_log.block_number,
        transaction: deposit_log.transaction,
        log_index: deposit_log.index
      )

      transaction_5 = :transaction |> insert() |> with_block()

      withdrawal_log_duplicate =
        insert(:log,
          first_topic: TokenTransfer.weth_withdrawal_signature(),
          address: whitelisted_token_address,
          transaction: transaction_5,
          transaction_index: transaction_5.index,
          block_number: transaction_5.block_number,
          block: transaction_5.block
        )

      tt_withdrawal =
        insert(:token_transfer,
          from_address: burn_address,
          token_contract_address: whitelisted_token_address,
          block: withdrawal_log_duplicate.block,
          block_number: withdrawal_log_duplicate.block_number,
          transaction: withdrawal_log_duplicate.transaction,
          log_index: withdrawal_log_duplicate.index
        )

      withdrawal_log_duplicate_original =
        insert(:log,
          first_topic: TokenTransfer.constant(),
          address: whitelisted_token_address,
          transaction: withdrawal_log_duplicate.transaction,
          block: withdrawal_log_duplicate.block,
          block_number: withdrawal_log_duplicate.block_number,
          transaction_index: transaction_5.index,
          block_number: transaction_5.block_number
        )

      insert(:token_transfer,
        from_address: burn_address,
        to_address: tt_withdrawal.to_address,
        token_contract_address: whitelisted_token_address,
        block: withdrawal_log_duplicate_original.block,
        block_number: withdrawal_log_duplicate_original.block_number,
        transaction: withdrawal_log_duplicate_original.transaction,
        log_index: withdrawal_log_duplicate_original.index,
        amount: tt_withdrawal.amount
      )

      transaction_6 = :transaction |> insert() |> with_block()

      deposit_log_duplicate =
        insert(:log,
          first_topic: TokenTransfer.weth_deposit_signature(),
          transaction: transaction_6,
          transaction_index: transaction_6.index,
          block_number: transaction_6.block_number,
          block: transaction_6.block
        )

      tt_deposit =
        insert(:token_transfer,
          to_address: burn_address,
          token_contract_address: whitelisted_token_address,
          block: deposit_log_duplicate.block,
          block_number: deposit_log_duplicate.block_number,
          transaction: deposit_log_duplicate.transaction,
          log_index: deposit_log_duplicate.index
        )

      deposit_log_duplicate_original =
        insert(:log,
          first_topic: TokenTransfer.constant(),
          address: whitelisted_token_address,
          transaction: deposit_log_duplicate.transaction,
          block: deposit_log_duplicate.block,
          block_number: deposit_log_duplicate.block_number,
          transaction_index: transaction_6.index,
          block_number: transaction_6.block_number
        )

      insert(:token_transfer,
        from_address: tt_deposit.from_address,
        to_address: burn_address,
        token_contract_address: whitelisted_token_address,
        block: deposit_log_duplicate_original.block,
        block_number: deposit_log_duplicate_original.block_number,
        transaction: deposit_log_duplicate_original.transaction,
        log_index: deposit_log_duplicate_original.index,
        amount: tt_deposit.amount
      )

      assert MigrationStatus.get_status("sanitize_incorrect_weth_transfers") == nil

      migrator_env = Application.get_env(:explorer, Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers) || []

      Application.put_env(
        :explorer,
        Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers,
        Keyword.merge(migrator_env, batch_size: 1, concurrency: 1, timeout: 0, blocks_batch_size: 2)
      )

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers, migrator_env)
      end)

      SanitizeIncorrectWETHTokenTransfers.start_link([])
      Process.sleep(300)

      assert MigrationStatus.get_status("sanitize_incorrect_weth_transfers") == "completed"

      token_address_hash = token_address.hash
      whitelisted_token_address_hash = whitelisted_token_address.hash
      transfers = Repo.all(from(tt in TokenTransfer, order_by: [asc: tt.block_number, asc: tt.log_index]))

      assert [
               %{token_contract_address_hash: ^token_address_hash},
               %{token_contract_address_hash: ^whitelisted_token_address_hash},
               %{token_contract_address_hash: ^whitelisted_token_address_hash},
               %{token_contract_address_hash: ^whitelisted_token_address_hash},
               %{token_contract_address_hash: ^whitelisted_token_address_hash}
             ] = transfers

      withdrawal = Enum.at(transfers, 1)
      deposit = Enum.at(transfers, 2)
      assert withdrawal.block_hash == withdrawal_log.block_hash
      assert withdrawal.transaction_hash == withdrawal_log.transaction_hash
      assert withdrawal.log_index == withdrawal_log.index

      assert deposit.block_hash == deposit_log.block_hash
      assert deposit.transaction_hash == deposit_log.transaction_hash
      assert deposit.log_index == deposit_log.index

      withdrawal_analogue = Enum.at(transfers, 3)
      deposit_analogue = Enum.at(transfers, 4)

      assert withdrawal_analogue.block_hash == withdrawal_log_duplicate.block_hash
      assert withdrawal_analogue.transaction_hash == withdrawal_log_duplicate.transaction_hash
      assert withdrawal_analogue.log_index == withdrawal_log_duplicate_original.index

      assert deposit_analogue.block_hash == deposit_log_duplicate.block_hash
      assert deposit_analogue.transaction_hash == deposit_log_duplicate.transaction_hash
      assert deposit_analogue.log_index == deposit_log_duplicate_original.index

      Application.put_env(:explorer, Explorer.Chain.TokenTransfer, env)
    end

    test "Resumes a migration started by the previous version from the whole chain range" do
      %{contract_address: token_address} = insert(:token, type: "ERC-20")
      insert(:block, consensus: true)

      transaction = :transaction |> insert() |> with_block()

      deposit_log =
        insert(:log,
          first_topic: TokenTransfer.weth_deposit_signature(),
          transaction: transaction,
          transaction_index: transaction.index,
          block_number: transaction.block_number,
          block: transaction.block
        )

      insert(:token_transfer,
        from_address: insert(:address),
        token_contract_address: token_address,
        block: deposit_log.block,
        block_number: deposit_log.block_number,
        transaction: deposit_log.transaction,
        log_index: deposit_log.index
      )

      env = Application.get_env(:explorer, Explorer.Chain.TokenTransfer)

      Application.put_env(
        :explorer,
        Explorer.Chain.TokenTransfer,
        env
        |> Keyword.put(:whitelisted_weth_contracts, [])
        |> Keyword.put(:weth_token_transfers_filtering_enabled, true)
      )

      on_exit(fn -> Application.put_env(:explorer, Explorer.Chain.TokenTransfer, env) end)

      migrator_env = Application.get_env(:explorer, Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers) || []

      Application.put_env(
        :explorer,
        Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers,
        Keyword.merge(migrator_env, batch_size: 1, concurrency: 1, timeout: 0, blocks_batch_size: 1)
      )

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Migrator.SanitizeIncorrectWETHTokenTransfers, migrator_env)
      end)

      # Meta written by the previous version of the migrator: the step only, no block cursor
      MigrationStatus.set_status("sanitize_incorrect_weth_transfers", "started")

      MigrationStatus.set_meta("sanitize_incorrect_weth_transfers", %{"step" => "delete_not_whitelisted_weth_transfers"})

      SanitizeIncorrectWETHTokenTransfers.start_link([])
      Process.sleep(300)

      assert MigrationStatus.get_status("sanitize_incorrect_weth_transfers") == "completed"
      assert MigrationStatus.fetch("sanitize_incorrect_weth_transfers").meta == nil
      assert Repo.all(TokenTransfer) == []
    end
  end
end
