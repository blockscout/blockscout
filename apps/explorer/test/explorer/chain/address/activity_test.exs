defmodule Explorer.Chain.Address.ActivityTest do
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  import ExUnit.CaptureLog
  import Explorer.Chain.UserOperationHelper

  alias Explorer.Chain
  alias Explorer.Chain.Address.Activity
  alias Explorer.Chain.{InternalTransaction, TokenTransfer, Transaction, UserOperation}
  alias Explorer.PagingOptions

  describe "address_to_activity/2" do
    setup do
      initial_config = Application.get_env(:explorer, Activity)
      on_exit(fn -> Application.put_env(:explorer, Activity, initial_config || []) end)
    end

    test "returns sent transactions, received coin transfers, token transfers and internal coin transfers, newest first" do
      address = insert(:address)
      other_address = insert(:address)

      # transfers of a transaction sent by the address are covered by the transaction
      sent_transaction = insert_transaction(1, from_address: address, to_address: other_address)
      insert_token_transfer(sent_transaction, 0, from_address: address, to_address: other_address)
      insert_internal_transaction(sent_transaction, 1, from_address: other_address, to_address: address)

      zero_value_transaction = insert_transaction(2, from_address: other_address, to_address: address, value: 0)
      insert_token_transfer(zero_value_transaction, 5, from_address: other_address, to_address: address)
      insert_internal_transaction(zero_value_transaction, 1, from_address: other_address, to_address: address)

      insert_internal_transaction(zero_value_transaction, 2,
        from_address: other_address,
        to_address: address,
        value: 0
      )

      coin_transfer = insert_transaction(3, from_address: other_address, to_address: address, value: 3)

      insert_transaction(4, from_address: other_address, to_address: insert(:address))

      sent_transaction_hash = sent_transaction.hash
      zero_value_transaction_hash = zero_value_transaction.hash
      coin_transfer_hash = coin_transfer.hash
      address_hash = address.hash

      assert {:ok,
              [
                {:coin_transfer, %Transaction{hash: ^coin_transfer_hash}},
                {:token_transfer, %TokenTransfer{transaction_hash: ^zero_value_transaction_hash, log_index: 5}},
                {:internal_transaction,
                 %InternalTransaction{
                   transaction_hash: ^zero_value_transaction_hash,
                   index: 1,
                   to_address_hash: ^address_hash
                 }},
                {:transaction, %Transaction{hash: ^sent_transaction_hash}}
              ], nil} = Activity.address_to_activity(address.hash)
    end

    test "skips failed received coin transfers and internal transactions, but not failed sent transactions" do
      address = insert(:address)
      other_address = insert(:address)

      failed_sent_transaction =
        :transaction
        |> insert(from_address: address, to_address: other_address)
        |> with_block(insert(:block, number: 1), status: :error, error: "Reverted")

      :transaction
      |> insert(from_address: other_address, to_address: address, value: 3)
      |> with_block(insert(:block, number: 2), status: :error, error: "Reverted")

      # a failed transaction reverts its internal transactions, even the ones without an error
      failed_transaction =
        :transaction
        |> insert(from_address: other_address, to_address: insert(:address), value: 0)
        |> with_block(insert(:block, number: 3), status: :error, error: "Reverted")

      insert_internal_transaction(failed_transaction, 1, from_address: other_address, to_address: address)

      transaction = insert_transaction(4, from_address: other_address, to_address: insert(:address), value: 0)

      insert_internal_transaction(transaction, 1,
        from_address: other_address,
        to_address: address,
        error: "Reverted",
        output: nil
      )

      insert_internal_transaction(transaction, 2, from_address: other_address, to_address: address)

      transaction_hash = transaction.hash
      failed_sent_transaction_hash = failed_sent_transaction.hash

      assert {:ok,
              [
                {:internal_transaction, %InternalTransaction{transaction_hash: ^transaction_hash, index: 2}},
                {:transaction, %Transaction{hash: ^failed_sent_transaction_hash}}
              ], nil} = Activity.address_to_activity(address.hash)
    end

    test "skips delegate calls, which only copy the value of the parent call" do
      safe = insert(:address)
      other_address = insert(:address)

      # a Safe proxy runs the code of its singleton with a delegate call
      top_up = insert_transaction(2, from_address: other_address, to_address: safe, value: 5)

      insert_internal_transaction(top_up, 1,
        from_address: safe,
        to_address: insert(:address),
        value: 5,
        call_type: :delegatecall
      )

      transaction = insert_transaction(1, from_address: other_address, to_address: insert(:address), value: 0)

      insert_internal_transaction(transaction, 1,
        from_address: other_address,
        to_address: safe,
        call_type: nil,
        call_type_enum: :delegatecall
      )

      # has no call type
      insert(:internal_transaction_selfdestruct,
        transaction: transaction,
        index: 2,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        from_address: other_address,
        to_address: safe,
        value: 1
      )

      assert [{:coin_transfer, 2}, {:internal_transaction, 1}] == types_and_blocks(safe.hash, safe_account?: true)
    end

    test "skips call codes, which move no coins to the callee" do
      address = insert(:address)
      transaction = insert_transaction(1, from_address: insert(:address), to_address: insert(:address), value: 0)

      insert_internal_transaction(transaction, 1,
        from_address: insert(:address),
        to_address: address,
        call_type: :callcode
      )

      insert_internal_transaction(transaction, 2,
        from_address: insert(:address),
        to_address: address,
        call_type: nil,
        call_type_enum: :callcode
      )

      assert [] == types_and_blocks(address.hash, [])
    end

    test "returns a transfer to self once" do
      address = insert(:address)
      transaction = insert_transaction(1, from_address: insert(:address), to_address: insert(:address), value: 0)
      insert_token_transfer(transaction, 0, from_address: address, to_address: address)

      assert {:ok, [{:token_transfer, %TokenTransfer{log_index: 0}}], nil} = Activity.address_to_activity(address.hash)
    end

    test "returns an ERC-1155 batch transfer as one item per token in the batch order" do
      address = insert(:address)
      transaction = insert_transaction(1, from_address: insert(:address), to_address: insert(:address), value: 0)
      insert_batch_token_transfer(transaction, 0, to_address: address, token_ids: [7, 8, 9], amounts: [70, 80, 90])

      {:ok, activity, nil} = Activity.address_to_activity(address.hash)

      items =
        Enum.map(activity, fn {:token_transfer, token_transfer} ->
          {Enum.map(token_transfer.token_ids, &Decimal.to_integer/1), Decimal.to_integer(token_transfer.amount),
           token_transfer.index_in_batch}
        end)

      assert items == [{[7], 70, 0}, {[8], 80, 1}, {[9], 90, 2}]
    end

    test "pages through all items without gaps and duplicates at any scan limit" do
      address = insert(:address)
      other_address = insert(:address)

      # the rows the scan limit counts, but not on the feed
      insert_transaction(6, from_address: other_address, to_address: address, value: 0)
      insert_transaction(0, from_address: other_address, to_address: address, value: 0)

      sent_transaction = insert_transaction(5, from_address: address, to_address: other_address)
      insert_token_transfer(sent_transaction, 0, from_address: address, to_address: other_address)
      insert_token_transfer(sent_transaction, 1, from_address: other_address, to_address: address)

      coin_transfer = insert_transaction(4, from_address: other_address, to_address: address, value: 1)

      insert_batch_token_transfer(coin_transfer, 3,
        from_address: other_address,
        to_address: address,
        token_ids: [1, 2, 3],
        amounts: [10, 20, 30]
      )

      insert_token_transfer(coin_transfer, 4, from_address: other_address, to_address: address)
      # goes right after the batch: covers a page ending on the last batch item
      insert_token_transfer(coin_transfer, 2, from_address: other_address, to_address: address)
      insert_internal_transaction(coin_transfer, 1, from_address: other_address, to_address: address)
      insert_internal_transaction(coin_transfer, 2, from_address: other_address, to_address: address)
      insert_internal_transaction(coin_transfer, 3, from_address: address, to_address: other_address, value: 0)

      block = insert(:block, number: 3)
      :transaction |> insert(from_address: address) |> with_block(block, status: :ok)

      other_transaction =
        :transaction
        |> insert(from_address: other_address, to_address: address, value: 0)
        |> with_block(block, status: :ok)

      insert_token_transfer(other_transaction, 0, from_address: other_address, to_address: address)

      insert_transaction(2, from_address: address, to_address: other_address)

      older_transaction = insert_transaction(1, from_address: other_address, to_address: insert(:address), value: 0)
      insert_token_transfer(older_transaction, 0, from_address: other_address, to_address: address)
      insert_internal_transaction(older_transaction, 1, from_address: other_address, to_address: address, value: 0)
      insert_internal_transaction(older_transaction, 2, from_address: address, to_address: other_address)

      {:ok, activity, nil} = Activity.address_to_activity(address.hash)
      expected = Enum.map(activity, &Activity.paging_params/1)

      assert Enum.count(expected) == 14

      for scan_limit <- [1, 2, 3, 1000], page_size <- 1..4 do
        put_scan_limit(scan_limit)

        assert expected == Enum.map(fetch_all_pages(address.hash, page_size, nil), &Activity.paging_params/1),
               "scan limit #{scan_limit}, page size #{page_size}"
      end
    end

    test "cuts the page at the scan limit and returns the paging params to continue from" do
      address = insert(:address)
      other_address = insert(:address)

      transaction = insert_transaction(1, from_address: other_address, to_address: insert(:address), value: 0)
      insert_token_transfer(transaction, 0, from_address: other_address, to_address: address)

      received_transactions =
        for block_number <- 2..6,
            do: insert_transaction(block_number, from_address: other_address, to_address: address, value: 0)

      assert {:ok, [{:token_transfer, %TokenTransfer{log_index: 0}}], nil} = Activity.address_to_activity(address.hash)

      put_scan_limit(1, 1000)
      continuation = %{block_number: 4, transaction_index: Enum.at(received_transactions, 2).index}

      # each of the three rounds scans one received transaction
      assert {:ok, [], ^continuation} = Activity.address_to_activity(address.hash)

      paging_options = %PagingOptions{PagingOptions.default_paging_options() | key: paging_key(continuation)}

      assert {:ok, [{:token_transfer, %TokenTransfer{log_index: 0}}], nil} =
               Activity.address_to_activity(address.hash, paging_options: paging_options)
    end

    test "keeps an ERC-1155 batch whole when the scan limit ends on it" do
      address = insert(:address)
      other_address = insert(:address)

      transaction = insert_transaction(2, from_address: other_address, to_address: insert(:address), value: 0)

      insert_batch_token_transfer(transaction, 0,
        from_address: other_address,
        to_address: address,
        token_ids: [1, 2, 3],
        amounts: [10, 20, 30]
      )

      older_transaction = insert_transaction(1, from_address: other_address, to_address: insert(:address), value: 0)
      insert_token_transfer(older_transaction, 0, from_address: other_address, to_address: address)

      put_scan_limit(1)

      assert {:ok, items, nil} = Activity.address_to_activity(address.hash)

      assert [{2, 0}, {2, 1}, {2, 2}, {1, nil}] ==
               Enum.map(items, fn {:token_transfer, token_transfer} ->
                 {token_transfer.block_number, token_transfer.index_in_batch}
               end)
    end

    # the primary key of the token transfers of Celo has no transaction hash
    if @chain_identity != {:optimism, :celo} do
      test "pages through ERC-1155 batches of the same log index in different transactions of a block" do
        address = insert(:address)
        other_address = insert(:address)
        block = insert(:block, number: 1)

        for index <- 0..1 do
          :transaction
          |> insert(from_address: other_address, to_address: insert(:address), value: 0)
          |> with_block(block, index: index, status: :ok)
          |> insert_batch_token_transfer(0, to_address: address, token_ids: [1, 2, 3], amounts: [10, 20, 30])
        end

        for page_size <- 1..4 do
          assert [{1, 0}, {1, 1}, {1, 2}, {0, 0}, {0, 1}, {0, 2}] ==
                   address.hash
                   |> fetch_all_pages(page_size, nil)
                   |> Enum.map(fn {:token_transfer, token_transfer} ->
                     {token_transfer.transaction.index, token_transfer.index_in_batch}
                   end),
                 "page size #{page_size}"
        end
      end
    end

    if @chain_identity == {:optimism, :celo} do
      test "skips the epoch transfers, which have no transaction, scanning them within the scan limit" do
        address = insert(:address)
        transaction = insert_transaction(1, from_address: insert(:address), to_address: insert(:address), value: 0)
        insert_token_transfer(transaction, 0, to_address: address)

        epoch_block = insert(:block, number: 2)

        insert(:token_transfer,
          transaction: nil,
          transaction_hash: nil,
          block: epoch_block,
          block_number: epoch_block.number,
          log_index: 0,
          to_address: address
        )

        put_scan_limit(1)

        assert [{:token_transfer, %TokenTransfer{block_number: 1}}] = fetch_all_pages(address.hash, 1, nil)
      end
    end

    test "pages through the token transfers of a block, whose log indexes go against the transactions" do
      address = insert(:address)

      for block_number <- 1..2 do
        block = insert(:block, number: block_number)

        for index <- 0..3 do
          transaction =
            :transaction
            |> insert(from_address: insert(:address), to_address: insert(:address), value: 0)
            |> with_block(block, index: index, status: :ok)

          insert_token_transfer(transaction, -20_000 * (index + 1), to_address: address)
          if index in 1..2, do: insert_token_transfer(transaction, index, to_address: address)
        end
      end

      block_transfers = [{3, -80_000}, {2, 2}, {2, -60_000}, {1, 1}, {1, -40_000}, {0, -20_000}]

      expected =
        for block_number <- 2..1//-1, {index, log_index} <- block_transfers, do: {block_number, index, log_index}

      for scan_limit <- [1, 2, 3, 1000], page_size <- 1..4 do
        put_scan_limit(scan_limit)

        assert expected ==
                 address.hash
                 |> fetch_all_pages(page_size, nil)
                 |> Enum.map(fn {:token_transfer, token_transfer} ->
                   {token_transfer.block_number, token_transfer.transaction.index, token_transfer.log_index}
                 end),
               "scan limit #{scan_limit}, page size #{page_size}"
      end
    end

    test "hides the transfers of scam tokens, scanning them within the scan limit" do
      initial_hide_scam_addresses = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, initial_hide_scam_addresses) end)

      address = insert(:address)
      other_address = insert(:address)

      transaction = insert_transaction(1, from_address: other_address, to_address: insert(:address), value: 0)
      insert_token_transfer(transaction, 0, from_address: other_address, to_address: address)

      for block_number <- 2..6 do
        scam_transaction =
          insert_transaction(block_number, from_address: other_address, to_address: insert(:address), value: 0)

        scam_token_transfer =
          insert_token_transfer(scam_transaction, 0, from_address: other_address, to_address: address)

        insert(:scam_badge_to_address, address_hash: scam_token_transfer.token_contract_address_hash)
      end

      assert {:ok, [{:token_transfer, %TokenTransfer{block_number: 1}}], nil} =
               Activity.address_to_activity(address.hash)

      assert {:ok, shown_items, nil} = Activity.address_to_activity(address.hash, show_scam_tokens?: true)
      assert Enum.count(shown_items) == 6

      put_scan_limit(1)

      # each of the three rounds scans one transfer of a scam token
      assert {:ok, [], %{block_number: 4, log_index: 0}} = Activity.address_to_activity(address.hash)
      assert [{:token_transfer, %TokenTransfer{block_number: 1}}] = fetch_all_pages(address.hash, 1, nil)
    end

    test "returns execTransaction calls to a Safe account as Safe transactions covering their token transfers" do
      safe = insert(:address)
      other_address = insert(:address)

      safe_transaction = insert_exec_transaction(2, safe, value: 0)
      insert_token_transfer(safe_transaction, 0, from_address: safe, to_address: other_address)
      insert_internal_transaction(safe_transaction, 1, from_address: safe, to_address: other_address)
      insert_internal_transaction(safe_transaction, 2, from_address: other_address, to_address: safe)

      insert_exec_transaction(1, safe, value: 5)

      assert [
               {:safe_transaction, 2},
               {:internal_transaction, 2},
               {:internal_transaction, 2},
               {:safe_transaction, 1}
             ] == types_and_blocks(safe.hash, safe_account?: true)

      # any other address may get a transaction with the same method id
      assert [{:token_transfer, 2}, {:internal_transaction, 2}, {:internal_transaction, 2}, {:coin_transfer, 1}] ==
               types_and_blocks(safe.hash, [])
    end

    test "returns the token transfers of a Safe account that no Safe transaction covers" do
      safe = insert(:address)
      other_address = insert(:address)

      # not on the feed: anyone can send an execTransaction call that reverts
      insert_exec_transaction(7, safe, [value: 5], status: :error)
      insert_transaction(6, from_address: other_address, to_address: safe, value: 0)

      unknown_status_transaction = insert_exec_transaction(4, safe, [value: 0], status: nil)
      insert_token_transfer(unknown_status_transaction, 0, from_address: safe, to_address: other_address)

      indirect_call = insert_exec_transaction(3, insert(:address), value: 0)
      insert_token_transfer(indirect_call, 0, from_address: safe, to_address: other_address)
      insert_internal_transaction(indirect_call, 1, from_address: safe, to_address: other_address)

      contract_creation = insert_transaction(2, from_address: other_address, to_address: nil, value: 0)
      insert_token_transfer(contract_creation, 0, from_address: other_address, to_address: safe)

      # the input is shorter than a method id
      insert_transaction(1, from_address: other_address, to_address: safe, value: 1, input: "0x6a76")

      assert [
               {:token_transfer, 4},
               {:token_transfer, 3},
               {:internal_transaction, 3},
               {:token_transfer, 2},
               {:coin_transfer, 1}
             ] == types_and_blocks(safe.hash, safe_account?: true)
    end

    test "pages through the activity of a Safe account without gaps and duplicates at any scan limit" do
      safe = insert(:address)
      other_address = insert(:address)

      # the rows the scan limit counts, but not on the feed
      insert_transaction(7, from_address: other_address, to_address: safe, value: 0)
      insert_transaction(6, from_address: other_address, to_address: safe, value: 0)

      safe_transaction = insert_exec_transaction(5, safe, value: 0)
      insert_token_transfer(safe_transaction, 0, from_address: safe, to_address: other_address)
      insert_internal_transaction(safe_transaction, 1, from_address: safe, to_address: other_address)

      coin_transfer = insert_transaction(4, from_address: other_address, to_address: safe, value: 1)
      insert_token_transfer(coin_transfer, 0, from_address: other_address, to_address: safe)

      insert_transaction(3, from_address: other_address, to_address: safe, value: 0)

      safe_transaction_with_value = insert_exec_transaction(2, safe, value: 1)
      insert_token_transfer(safe_transaction_with_value, 0, from_address: safe, to_address: other_address)

      other_transaction = insert_transaction(1, from_address: other_address, to_address: insert(:address), value: 0)
      insert_token_transfer(other_transaction, 0, from_address: other_address, to_address: safe)
      insert_internal_transaction(other_transaction, 1, from_address: other_address, to_address: safe)

      expected = [
        {:safe_transaction, 5},
        {:internal_transaction, 5},
        {:coin_transfer, 4},
        {:token_transfer, 4},
        {:safe_transaction, 2},
        {:token_transfer, 1},
        {:internal_transaction, 1}
      ]

      for scan_limit <- [1, 2, 3, 1000], page_size <- 1..4 do
        put_scan_limit(scan_limit)
        items = fetch_all_pages(safe.hash, page_size, nil, safe_account?: true)

        assert expected == Enum.map(items, fn {type, entity} -> {type, entity.block_number} end),
               "scan limit #{scan_limit}, page size #{page_size}"
      end
    end

    test "returns an error when a query takes longer than the statement timeout" do
      address = insert(:address)

      with_table_locked("transactions", fn ->
        assert {:error, :statement_timeout} = Activity.address_to_activity(address.hash, statement_timeout: 10)
      end)

      # the connection is usable, and the timeout doesn't apply after the error
      assert {:ok, [], nil} = Activity.address_to_activity(address.hash)
    end
  end

  describe "nested_token_transfers/3" do
    test "returns the token transfers of the address in its sent and Safe transactions" do
      address = insert(:address)
      other_address = insert(:address)

      [sent_transaction, safe_transaction, coin_transfer] =
        for block_number <- 1..3 do
          transaction = insert_transaction(block_number, from_address: other_address, to_address: other_address)
          insert_token_transfer(transaction, 0, from_address: other_address, to_address: other_address)
          insert_token_transfer(transaction, 1, from_address: address, to_address: other_address)
          insert_token_transfer(transaction, 2, from_address: other_address, to_address: address)
          transaction
        end

      items = [coin_transfer: coin_transfer, safe_transaction: safe_transaction, transaction: sent_transaction]

      assert [{2, 1}, {2, 2}, {1, 1}, {1, 2}] ==
               address.hash
               |> Activity.nested_token_transfers(items, [])
               |> Enum.map(fn {:token_transfer, token_transfer} ->
                 # rendering takes the block data from it
                 assert %Transaction{} = token_transfer.transaction
                 {token_transfer.block_number, token_transfer.log_index}
               end)
    end

    test "returns one token transfer more than shown, counting an ERC-1155 batch as one per token in the batch order" do
      address = insert(:address)
      transaction = insert_transaction(1, from_address: address, to_address: insert(:address))

      insert_batch_token_transfer(transaction, 0,
        from_address: address,
        token_ids: Enum.to_list(1..20),
        amounts: Enum.to_list(1..20)
      )

      assert Enum.to_list(0..Chain.get_token_transfers_per_transaction_preview_count()) ==
               address.hash
               |> Activity.nested_token_transfers([transaction: transaction], [])
               |> Enum.map(fn {:token_transfer, token_transfer} -> token_transfer.index_in_batch end)
    end
  end

  describe "user operations" do
    setup :setup_user_operations

    setup do
      initial_config = Application.get_env(:explorer, Activity)
      on_exit(fn -> Application.put_env(:explorer, Activity, initial_config || []) end)
    end

    test "are returned covering their token transfers only" do
      account = insert(:address)
      other_address = insert(:address)

      bundle = insert_transaction(1, from_address: other_address, to_address: insert(:address), value: 0)
      insert_user_operation(bundle, sender_address: account, user_logs_start_index: 2, user_logs_count: 2)

      # of the user operation of another account in the bundle
      insert_token_transfer(bundle, 1, from_address: other_address, to_address: account)
      insert_token_transfer(bundle, 2, from_address: account, to_address: other_address)
      insert_token_transfer(bundle, 3, from_address: other_address, to_address: account)
      insert_token_transfer(bundle, 4, from_address: account, to_address: other_address)
      insert_internal_transaction(bundle, 1, from_address: account, to_address: other_address)

      {:ok, items, nil} = Activity.address_to_activity(account.hash)

      assert [
               {:user_operation, %UserOperation{}},
               {:token_transfer, %TokenTransfer{log_index: 4}},
               {:token_transfer, %TokenTransfer{log_index: 1}},
               {:internal_transaction, %InternalTransaction{index: 1}}
             ] = items

      assert [
               token_transfer: %TokenTransfer{log_index: 2, transaction: %Transaction{}},
               token_transfer: %TokenTransfer{log_index: 3, transaction: %Transaction{}}
             ] = Activity.nested_token_transfers(account.hash, items, [])
    end

    test "and their Safe transaction return a nested token transfer once" do
      safe = insert(:address)
      transaction = insert_exec_transaction(1, safe, from_address: insert(:address))
      user_operation_attrs = [sender_address: safe, user_logs_start_index: 0, user_logs_count: 2]
      user_operation = insert_user_operation(transaction, user_operation_attrs)
      for log_index <- 0..2, do: insert_token_transfer(transaction, log_index, to_address: safe)

      items = [safe_transaction: transaction, user_operation: user_operation]

      assert [0, 1, 2] ==
               safe.hash
               |> Activity.nested_token_transfers(items, [])
               |> Enum.map(fn {:token_transfer, token_transfer} -> token_transfer.log_index end)
    end

    test "without logs cover no token transfers" do
      account = insert(:address)
      bundle = insert_transaction(1, to_address: insert(:address), value: 0)
      insert_user_operation(bundle, sender_address: account, user_logs_start_index: 0, user_logs_count: 0)
      insert_token_transfer(bundle, 0, to_address: account)

      assert {:ok, [user_operation: _, token_transfer: _] = items, nil} = Activity.address_to_activity(account.hash)
      assert [] == Activity.nested_token_transfers(account.hash, items, [])
    end

    test "have all their token transfers after the many ones of another operation of the bundle" do
      account = insert(:address)
      bundle = insert_transaction(1, to_address: insert(:address), value: 0)

      insert_user_operation(bundle,
        sender_address: account,
        index: 0,
        user_logs_start_index: 0,
        user_logs_count: 60
      )

      insert_user_operation(bundle,
        sender_address: account,
        index: 1,
        user_logs_start_index: 60,
        user_logs_count: 2
      )

      for log_index <- 0..61, do: insert_token_transfer(bundle, log_index, from_address: account)

      {:ok, items, nil} = Activity.address_to_activity(account.hash)
      assert [user_operation: %UserOperation{index: 1}, user_operation: %UserOperation{index: 0}] = items

      assert [60, 61] ++ Enum.to_list(0..10) ==
               account.hash
               |> Activity.nested_token_transfers(items, [])
               |> Enum.map(fn {:token_transfer, token_transfer} -> token_transfer.log_index end)
    end

    test "are not returned when the microservice is disabled" do
      account = insert(:address)
      bundle = insert_transaction(1, to_address: insert(:address), value: 0)
      insert_user_operation(bundle, sender_address: account, user_logs_start_index: 0, user_logs_count: 1)
      insert_token_transfer(bundle, 0, to_address: account)

      put_account_abstraction_config(enabled: false)

      assert {:ok, [token_transfer: _], nil} = Activity.address_to_activity(account.hash)
    end

    # waits for the default statement timeout of the user operations query
    test "fail the feed when they can't be read in time" do
      account = insert(:address)
      insert_user_operation(insert_transaction(1, value: 0), sender_address: account)
      slow_down_user_operations()

      log = capture_log(fn -> assert {:error, :statement_timeout} = Activity.user_operations(account.hash, []) end)

      assert log =~ "aborted after running longer than 2000 ms"
    end

    # waits for the default statement timeout of the user operations query
    test "fail the feed when it reads them and they can't be read in time" do
      account = insert(:address)
      insert_user_operation(insert_transaction(1, value: 0), sender_address: account)
      slow_down_user_operations()

      capture_log(fn -> assert {:error, :statement_timeout} = Activity.address_to_activity(account.hash) end)
    end

    # waits for the default statement timeout of the user operations query
    test "fail the page when the ones of the paging key's block can't be read in time" do
      account = insert(:address)
      insert_user_operation(insert_transaction(1, value: 0), sender_address: account)
      slow_down_user_operations()

      # the previous page may have shown some of them with their token transfers
      paging_options = %PagingOptions{page_size: 10, key: paging_key(%{block_number: 1, transaction_index: 0})}

      capture_log(fn ->
        assert {:error, :statement_timeout} = Activity.user_operations(account.hash, paging_options: paging_options)
      end)
    end

    test "cover no token transfers when the feed is asked to do without them" do
      account = insert(:address)
      bundle = insert_transaction(1, to_address: insert(:address), value: 0)
      insert_user_operation(bundle, sender_address: account, user_logs_start_index: 0, user_logs_count: 2)
      for log_index <- 0..1, do: insert_token_transfer(bundle, log_index, to_address: account)

      key = paging_key(%{block_number: 1, transaction_index: 0, log_index: 1})
      paging_options = %PagingOptions{page_size: 10, key: key}

      assert {:ok, [token_transfer: %TokenTransfer{log_index: 0}], nil} =
               Activity.address_to_activity(account.hash, paging_options: paging_options, user_operations: [])
    end

    test "are paged through without gaps and duplicates at any scan limit" do
      account = insert(:address)
      other_address = insert(:address)

      # the row the scan limit counts, but not on the feed
      insert_transaction(6, from_address: other_address, to_address: account, value: 0)

      bundle = insert_transaction(5, from_address: other_address, to_address: insert(:address), value: 0)

      for index <- 0..1 do
        insert_user_operation(bundle,
          sender_address: account,
          index: index,
          user_logs_start_index: index * 2,
          user_logs_count: 2
        )
      end

      for log_index <- 0..4, do: insert_token_transfer(bundle, log_index, from_address: account)
      insert_internal_transaction(bundle, 1, from_address: account, to_address: other_address)

      insert_transaction(4, from_address: account, to_address: other_address)

      older_bundle = insert_transaction(3, from_address: other_address, to_address: insert(:address), value: 0)
      insert_user_operation(older_bundle, sender_address: account, bundle_index: 1)

      insert_transaction(2, from_address: other_address, to_address: account, value: 1)

      # the bundle sent by the account covers its user operation
      own_bundle = insert_transaction(1, from_address: account, to_address: insert(:address), value: 0)
      insert_user_operation(own_bundle, sender_address: account, user_logs_start_index: 0, user_logs_count: 1)
      insert_token_transfer(own_bundle, 0, from_address: account)

      expected = [
        {:user_operation, 5, {0, 1}},
        {:user_operation, 5, {0, 0}},
        {:token_transfer, 5, 4},
        {:internal_transaction, 5, 1},
        {:transaction, 4, nil},
        {:user_operation, 3, {1, 0}},
        {:coin_transfer, 2, nil},
        {:transaction, 1, nil}
      ]

      for scan_limit <- [1, 2, 3, 1000], page_size <- 1..4 do
        put_scan_limit(scan_limit)

        assert expected == account.hash |> fetch_all_pages(page_size, nil) |> Enum.map(&position/1),
               "scan limit #{scan_limit}, page size #{page_size}"
      end
    end

    test "make the feed available for a smart contract" do
      account = insert(:contract_address)
      insert_user_operation(insert_transaction(1, []), sender_address: account)

      assert {:ok, true} == Activity.available?(account)
      assert {:ok, false} == Activity.available?(insert(:contract_address))

      put_account_abstraction_config(enabled: false)

      assert {:ok, false} == Activity.available?(account)
    end
  end

  describe "batch_map/3" do
    test "maps entities of the given types in one call keeping the order" do
      items = [{:transaction, 1}, {:token_transfer, 2}, {:coin_transfer, 3}, {:internal_transaction, 4}]

      assert [{:transaction, 10}, {:token_transfer, 2}, {:coin_transfer, 30}, {:internal_transaction, 4}] ==
               Activity.batch_map(items, [:transaction, :coin_transfer], fn entities ->
                 assert entities == [1, 3]
                 Enum.map(entities, &(&1 * 10))
               end)
    end

    test "does not call the function when there are no entities of the given types" do
      items = [{:token_transfer, 2}]

      assert items == Activity.batch_map(items, [:transaction], fn _ -> flunk("must not be called") end)
    end
  end

  defp position({:user_operation, operation}),
    do: {:user_operation, operation.block_number, {operation.bundle_index, operation.index}}

  defp position({:token_transfer, token_transfer}),
    do: {:token_transfer, token_transfer.block_number, token_transfer.log_index}

  defp position({:internal_transaction, internal_transaction}),
    do: {:internal_transaction, internal_transaction.block_number, internal_transaction.index}

  defp position({type, transaction}), do: {type, transaction.block_number, nil}

  defp types_and_blocks(address_hash, options) do
    {:ok, items, nil} = Activity.address_to_activity(address_hash, options)
    Enum.map(items, fn {type, entity} -> {type, entity.block_number} end)
  end

  # fails instead of looping when the paging doesn't move on
  defp fetch_all_pages(address_hash, page_size, key, options \\ [], pages_left \\ 100)

  defp fetch_all_pages(_address_hash, _page_size, _key, _options, 0), do: flunk("the feed has too many pages")

  defp fetch_all_pages(address_hash, page_size, key, options, pages_left) do
    paging_options = %PagingOptions{page_size: page_size, key: key}

    case Activity.address_to_activity(address_hash, [paging_options: paging_options] ++ options) do
      {:ok, [], nil} ->
        []

      {:ok, items, nil} ->
        next_key = paging_key(Activity.paging_params(List.last(items)))
        items ++ fetch_all_pages(address_hash, page_size, next_key, options, pages_left - 1)

      {:ok, items, continuation} ->
        items ++ fetch_all_pages(address_hash, page_size, paging_key(continuation), options, pages_left - 1)
    end
  end

  defp paging_key(paging_params) do
    Map.merge(
      %{bundle_index: nil, user_operation_index: nil, log_index: nil, index_in_batch: nil, index: nil},
      paging_params
    )
  end

  defp put_scan_limit(scan_limit, token_transfers_scan_limit \\ nil) do
    config = Application.get_env(:explorer, Activity) || []

    Application.put_env(
      :explorer,
      Activity,
      Keyword.merge(config,
        scan_limit: scan_limit,
        token_transfers_scan_limit: token_transfers_scan_limit || scan_limit
      )
    )
  end

  defp insert_batch_token_transfer(transaction, log_index, attrs) do
    token = insert(:token, type: "ERC-1155")

    insert_token_transfer(
      transaction,
      log_index,
      [token_contract_address: token.contract_address, token_type: "ERC-1155", amount: nil] ++ attrs
    )
  end

  defp insert_transaction(block_number, attrs) do
    :transaction
    |> insert(attrs)
    |> with_block(insert(:block, number: block_number), status: :ok)
  end

  defp insert_exec_transaction(block_number, to_address, attrs, block_attrs \\ [status: :ok]) do
    :transaction
    |> insert([to_address: to_address, input: "0x6a761202" <> String.duplicate("0", 64)] ++ attrs)
    |> with_block(insert(:block, number: block_number), block_attrs)
  end

  defp insert_token_transfer(transaction, log_index, attrs) do
    insert(
      :token_transfer,
      [
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        log_index: log_index
      ] ++ attrs
    )
  end

  defp insert_internal_transaction(transaction, index, attrs) do
    insert(
      :internal_transaction,
      Keyword.merge(
        [
          transaction: transaction,
          index: index,
          block_number: transaction.block_number,
          transaction_index: transaction.index,
          value: 1,
          # the factory makes a delegate call
          call_type: :call
        ],
        attrs
      )
    )
  end
end
