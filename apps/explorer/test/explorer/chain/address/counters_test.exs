# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Address.CountersTest do
  use Explorer.DataCase

  alias Explorer.Chain.Address.Counters

  describe "check_if_logs_at_address/2" do
    test "detects logs stored with `address_id` and with the legacy `address_hash` while the optimized fields migration is in progress" do
      set_fill_logs_optimized_fields_migration_started()

      address_with_migrated_log = insert(:address)
      address_with_legacy_log = insert(:address)
      address_without_logs = insert(:address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      log_params = [block: transaction.block, block_number: transaction.block_number, transaction: transaction]

      # already migrated log, matched by `address_id`
      insert(:log, log_params ++ [index: 1, address: address_with_migrated_log, address_hash: nil])
      # not yet migrated log, matched by the legacy `address_hash`
      insert(:log, log_params ++ [index: 2, address: address_with_legacy_log, address_mapping: nil])

      assert Counters.check_if_logs_at_address(address_with_migrated_log.hash)
      assert Counters.check_if_logs_at_address(address_with_legacy_log.hash)
      refute Counters.check_if_logs_at_address(address_without_logs.hash)
    end
  end

  describe "address_existence_checks/2" do
    test "returns the existence checks" do
      address = insert(:address)
      insert(:block, miner: address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:log,
        block: transaction.block,
        block_number: transaction.block_number,
        transaction: transaction,
        address: address
      )

      assert %{
               has_validated_blocks: true,
               has_logs: true,
               has_tokens: false,
               has_token_transfers: false,
               has_beacon_chain_withdrawals: false
             } = Counters.address_existence_checks(address.hash, api?: true)
    end

    test "detects token transfers sent from and received by the address" do
      sender = insert(:address)
      recipient = insert(:address)
      bystander = insert(:address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        from_address: sender,
        to_address: recipient,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      assert %{has_token_transfers: true} = Counters.address_existence_checks(sender.hash, api?: true)
      assert %{has_token_transfers: true} = Counters.address_existence_checks(recipient.hash, api?: true)
      assert %{has_token_transfers: false} = Counters.address_existence_checks(bystander.hash, api?: true)
    end

    test "degrades `has_logs` to false instead of hanging while the logs table is locked" do
      address = insert(:address)
      insert(:block, miner: address)

      with_table_locked("logs", fn ->
        assert %{
                 has_validated_blocks: true,
                 has_logs: false,
                 has_tokens: false,
                 has_token_transfers: false,
                 has_beacon_chain_withdrawals: false
               } = Counters.address_existence_checks(address.hash, api?: true)
      end)
    end

    test "reports every check as false instead of hanging while another checked table is locked" do
      address = insert(:address)

      with_table_locked("token_transfers", fn ->
        assert %{
                 has_validated_blocks: false,
                 has_logs: false,
                 has_tokens: false,
                 has_token_transfers: false,
                 has_beacon_chain_withdrawals: false
               } = Counters.address_existence_checks(address.hash, api?: true)
      end)
    end
  end

  describe "address_limited_counters/2" do
    test "counts logs matched by `address_id` and by the legacy `address_hash` while the optimized fields migration is in progress" do
      set_fill_logs_optimized_fields_migration_started()

      address = insert(:address)

      transaction =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      log_params = [
        block: transaction.block,
        block_number: transaction.block_number,
        transaction: transaction,
        address: address
      ]

      # already migrated logs, matched by `address_id`
      insert(:log, log_params ++ [index: 1, address_hash: nil])
      insert(:log, log_params ++ [index: 2, address_hash: nil])
      # not yet migrated log, matched by the legacy `address_hash`
      insert(:log, log_params ++ [index: 3, address_mapping: nil])
      # re-imported log with both fields filled, counted once
      insert(:log, log_params ++ [index: 4])
      # log of another address
      insert(:log, log_params ++ [index: 5, address: insert(:address), address_mapping: nil])

      assert %{logs: 4} = Counters.address_limited_counters(address.hash, [])
    end

    test "estimates the internal transactions that are not stored by the address placeholders when their storage is disabled" do
      put_internal_transactions_storage_disabled()

      %{address: address, address_id: address_id} = insert_address_with_contract_creation()

      insert(:deleted_internal_transactions_address_placeholder,
        address_id: address_id,
        block_number: 1,
        count_tos: 2,
        count_froms: 1
      )

      insert(:deleted_internal_transactions_address_placeholder,
        address_id: address_id,
        block_number: 2,
        count_tos: 0,
        count_froms: 3
      )

      # the stored contract creation and the internal transactions counted by the placeholders
      assert %{internal_transactions: 7} = Counters.address_limited_counters(address.hash, [])
    end

    test "limits the internal transactions estimated by the address placeholders" do
      put_internal_transactions_storage_disabled()

      %{address: address, address_id: address_id} = insert_address_with_contract_creation()

      for block_number <- 1..2 do
        insert(:deleted_internal_transactions_address_placeholder,
          address_id: address_id,
          block_number: block_number,
          count_tos: 30,
          count_froms: 0
        )
      end

      assert %{internal_transactions: 51} = Counters.address_limited_counters(address.hash, [])
    end

    test "counts only the stored internal transactions with their storage on" do
      %{address: address, address_id: address_id} = insert_address_with_contract_creation()

      # e.g. of zero-value calls deleted from the DB
      insert(:deleted_internal_transactions_address_placeholder, address_id: address_id, block_number: 1)

      assert %{internal_transactions: 1} = Counters.address_limited_counters(address.hash, [])
    end
  end

  defp insert_address_with_contract_creation do
    address = insert(:address)
    %{address_id: address_id} = insert(:address_id_to_address_hash, address: address)
    transaction = :transaction |> insert() |> with_block()

    insert(:internal_transaction_create,
      transaction: transaction,
      index: 1,
      block_number: transaction.block_number,
      transaction_index: transaction.index,
      from_address: address
    )

    %{address: address, address_id: address_id}
  end

  defp put_internal_transactions_storage_disabled do
    initial_config = Application.get_env(:explorer, Explorer.Chain.InternalTransaction)

    Application.put_env(
      :explorer,
      Explorer.Chain.InternalTransaction,
      Keyword.merge(initial_config || [], storage_disabled?: true)
    )

    on_exit(fn ->
      if is_nil(initial_config) do
        Application.delete_env(:explorer, Explorer.Chain.InternalTransaction)
      else
        Application.put_env(:explorer, Explorer.Chain.InternalTransaction, initial_config)
      end
    end)
  end
end
