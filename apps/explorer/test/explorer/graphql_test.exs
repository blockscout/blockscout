# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.GraphQLTest do
  use Explorer.DataCase

  import Explorer.Factory

  alias Explorer.{GraphQL, Repo}
  alias Explorer.Chain.{Address, Import, InternalTransaction, Log, PendingOperationsHelper, Transaction}
  alias Explorer.Chain.Cache.ScamAddresses
  alias Explorer.Utility.{AddressIdToAddressHash, DeferredImportQueue}

  @logs_pending_message "Some logs within this block range have not yet been processed"

  describe "address_to_transactions_query/4" do
    test "with address hash with zero transactions" do
      result =
        :address
        |> insert()
        |> Map.get(:hash)
        |> GraphQL.address_to_transactions_query(:desc, 50, 0)
        |> Repo.replica().all()

      assert result == []
    end

    test "with matching 'to_address_hash'" do
      %Address{hash: address_hash} = address = insert(:address)
      transaction = insert(:transaction, to_address: address)
      insert(:transaction)

      [found_transaction] =
        address_hash
        |> GraphQL.address_to_transactions_query(:desc, 50, 0)
        |> Repo.replica().all()

      assert found_transaction.hash == transaction.hash
    end

    test "with matching 'from_address_hash'" do
      %Address{hash: address_hash} = address = insert(:address)
      transaction = insert(:transaction, from_address: address)
      insert(:transaction)

      [found_transaction] =
        address_hash
        |> GraphQL.address_to_transactions_query(:desc, 50, 0)
        |> Repo.replica().all()

      assert found_transaction.hash == transaction.hash
    end

    test "with matching 'created_contract_address_hash'" do
      %Address{hash: address_hash} = address = insert(:address)
      transaction = insert(:transaction, created_contract_address: address)
      insert(:transaction)

      [found_transaction] =
        address_hash
        |> GraphQL.address_to_transactions_query(:desc, 50, 0)
        |> Repo.replica().all()

      assert found_transaction.hash == transaction.hash
    end

    test "orders by descending block and index" do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)

      %Address{hash: address_hash} = address = insert(:address)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      found_transactions =
        address_hash
        |> GraphQL.address_to_transactions_query(:desc, 50, 0)
        |> Repo.replica().all()

      block_number_and_index_order =
        Enum.map(found_transactions, fn transaction ->
          {transaction.block_number, transaction.index}
        end)

      assert block_number_and_index_order == Enum.sort(block_number_and_index_order, &(&1 >= &2))
    end
  end

  describe "address_to_transactions_query/4 pagination" do
    setup do
      address = insert(:address)

      # Every role, a transaction matching two roles, and pending transactions
      collated =
        for _ <- 1..3,
            attrs <- [
              [from_address: address],
              [to_address: address],
              [created_contract_address: address],
              [from_address: address, to_address: address]
            ] do
          :transaction |> insert(attrs) |> with_block(insert(:block))
        end

      pending = insert_list(2, :transaction, from_address: address)
      insert(:transaction) |> with_block()

      %{
        address_hash: address.hash,
        collated: Enum.map(collated, & &1.hash),
        pending: Enum.map(pending, & &1.hash)
      }
    end

    test "returns every transaction once, pending first in descending order", context do
      hashes = hashes(context.address_hash, :desc, 50, 0)

      assert hashes |> Enum.take(2) |> Enum.sort() == Enum.sort(context.pending)
      assert Enum.drop(hashes, 2) == Enum.reverse(context.collated)
    end

    test "returns every transaction once, pending last in ascending order", context do
      hashes = hashes(context.address_hash, :asc, 50, 0)

      assert Enum.take(hashes, 12) == context.collated
      assert hashes |> Enum.drop(12) |> Enum.sort() == Enum.sort(context.pending)
    end

    for order <- [:desc, :asc] do
      test "pages add up to the full list in #{order} order", %{address_hash: address_hash} do
        all = hashes(address_hash, unquote(order), 50, 0)
        assert length(all) == 14

        for limit <- [1, 3, 5] do
          paged = Enum.flat_map(0..13//limit, &hashes(address_hash, unquote(order), limit, &1))
          assert paged == all
        end

        assert hashes(address_hash, unquote(order), 5, 14) == []
      end
    end

    test "limits the rows read for each address role", %{address_hash: address_hash} do
      {sql, params} =
        Repo.to_sql(:all, GraphQL.address_to_transactions_query(address_hash, :desc, 5, 10))

      refute sql =~ " OR "
      # 3 roles of offset + limit rows each, then the page itself
      assert Enum.filter(params, &is_integer/1) == [15, 15, 15, 5, 10]
    end

    test "excludes outgoing transactions of a smart contract" do
      contract = insert(:contract_address)
      insert(:transaction, from_address: contract)
      incoming = :transaction |> insert(to_address: contract) |> with_block()
      creation = :transaction |> insert(created_contract_address: contract) |> with_block()

      assert contract.hash |> hashes(:desc, 50, 0) |> Enum.sort() ==
               Enum.sort([incoming.hash, creation.hash])
    end

    defp hashes(address_hash, order, limit, offset) do
      address_hash
      |> GraphQL.address_to_transactions_query(order, limit, offset)
      |> Repo.replica().all()
      |> Enum.map(& &1.hash)
    end
  end

  describe "address_to_internal_transactions/3" do
    setup do
      address = insert(:address)

      oldest_first =
        for attrs <- [
              [from_address: address],
              [to_address: address],
              [from_address: address, to_address: address],
              [from_address: address],
              [to_address: address]
            ] do
          insert_internal_transaction(attrs)
        end

      insert_internal_transaction([])

      %{address: address, newest_first: oldest_first |> Enum.reverse() |> Enum.map(&key/1)}
    end

    test "returns an empty list for an address without internal transactions" do
      assert GraphQL.address_to_internal_transactions(insert(:address).hash, 10, 0) == {:ok, []}
    end

    test "returns every internal transaction once, the latest first", %{
      address: address,
      newest_first: newest_first
    } do
      assert {:ok, internal_transactions} =
               GraphQL.address_to_internal_transactions(address.hash, 10, 0)

      assert Enum.map(internal_transactions, &key/1) == newest_first

      for internal_transaction <- internal_transactions do
        assert internal_transaction.transaction_hash

        assert address.hash in [
                 internal_transaction.from_address_hash,
                 internal_transaction.to_address_hash
               ]
      end
    end

    test "pages add up to the full list", %{address: address, newest_first: newest_first} do
      for limit <- [1, 2, 3] do
        paged =
          Enum.flat_map(0..4//limit, fn offset ->
            {:ok, page} = GraphQL.address_to_internal_transactions(address.hash, limit, offset)
            Enum.map(page, &key/1)
          end)

        assert paged == newest_first
      end
    end

    test "excludes the first trace of a call", %{address: address, newest_first: newest_first} do
      insert_internal_transaction(from_address: address, index: 0)

      assert {:ok, internal_transactions} =
               GraphQL.address_to_internal_transactions(address.hash, 10, 0)

      assert Enum.map(internal_transactions, &key/1) == newest_first
    end

    test "excludes internal transactions which are going to be fetched again", context do
      type = PendingOperationsHelper.pending_operations_type()
      {block_number, _, _} = hd(context.newest_first)
      transaction = Repo.get_by!(Transaction, block_number: block_number)

      case type do
        "blocks" ->
          insert(:pending_block_operation, block_hash: transaction.block_hash, block_number: block_number)

        "transactions" ->
          insert(:pending_transaction_operation, transaction_hash: transaction.hash)
      end

      assert {:ok, internal_transactions} = GraphQL.address_to_internal_transactions(context.address.hash, 10, 0)
      assert Enum.map(internal_transactions, &key/1) == tl(context.newest_first)
    end

    test "excludes internal transactions of blocks in the delete queue before pagination", context do
      [{block_number, _, _} | rest] = context.newest_first
      insert(:internal_transaction_delete_queue, block_number: block_number)

      assert {:ok, internal_transactions} = GraphQL.address_to_internal_transactions(context.address.hash, 1, 0)
      assert Enum.map(internal_transactions, &key/1) == Enum.take(rest, 1)

      assert {:ok, internal_transactions} = GraphQL.address_to_internal_transactions(context.address.hash, 10, 0)
      assert Enum.map(internal_transactions, &key/1) == rest
    end

    test "limits the rows read for each address field", %{address: address} do
      {sql, params} =
        Repo.to_sql(:all, GraphQL.address_to_internal_transactions_query(address.hash, 5, 10))

      address_id = AddressIdToAddressHash.hash_to_id(address.hash)

      assert params |> Enum.filter(&is_integer/1) |> Enum.reject(&(&1 == address_id)) == [
               15,
               15,
               5,
               10
             ]
    end

    test "returns an error if the page is full but lacks internal transactions which are not stored",
         context do
      {block_number, _, _} = Enum.at(context.newest_first, 1)
      insert_placeholder(context.address, block_number)

      assert {:ok, [_]} = GraphQL.address_to_internal_transactions(context.address.hash, 1, 0)

      assert {:error, message} =
               GraphQL.address_to_internal_transactions(context.address.hash, 2, 0)

      assert message =~ "not stored in the database"
      # The skipped rows are incomplete as well, so the offset would be wrong
      assert {:error, _} = GraphQL.address_to_internal_transactions(context.address.hash, 1, 3)
    end

    test "returns an error if the last page lacks older internal transactions", %{
      address: address
    } do
      insert_placeholder(address, 0)

      assert {:ok, [_, _, _, _, _]} = GraphQL.address_to_internal_transactions(address.hash, 5, 0)
      assert {:error, _} = GraphQL.address_to_internal_transactions(address.hash, 6, 0)
    end

    test "ignores placeholders of other addresses", %{address: address} do
      insert_placeholder(insert(:address), 0)

      assert {:ok, [_, _, _, _, _]} = GraphQL.address_to_internal_transactions(address.hash, 6, 0)
    end

    defp insert_internal_transaction(attrs) do
      transaction = :transaction |> insert() |> with_block(insert(:block))

      insert(
        :internal_transaction,
        Keyword.merge(
          [
            transaction: transaction,
            transaction_index: transaction.index,
            block_number: transaction.block_number,
            index: 1
          ],
          attrs
        )
      )
    end

    defp insert_placeholder(address, block_number) do
      insert(:deleted_internal_transactions_address_placeholder,
        address_id: AddressIdToAddressHash.find_or_create(address.hash).address_id,
        block_number: block_number
      )
    end

    defp key(internal_transaction),
      do: {internal_transaction.block_number, internal_transaction.transaction_index, internal_transaction.index}
  end

  describe "logs" do
    setup do
      address = insert(:contract_address)

      logs =
        for number <- 1..5 do
          transaction = :transaction |> insert() |> with_block(insert(:block))

          insert(:log,
            address: address,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            first_topic: topic(number),
            second_topic: topic(1)
          )
        end

      insert(:log)

      %{address: address, newest_first: Enum.reverse(logs)}
    end

    test "are paginated by address", %{address: address, newest_first: newest_first} do
      for limit <- [1, 2, 10] do
        logs =
          Enum.flat_map(0..4//limit, fn offset ->
            {:ok, page} = GraphQL.address_to_logs(address.hash, limit, offset)
            page
          end)

        assert Enum.map(logs, &fields/1) == Enum.map(newest_first, &fields/1)
      end
    end

    test "are found by transaction", %{newest_first: [expected | _]} do
      assert [log] =
               expected.transaction
               |> GraphQL.transaction_to_logs_query()
               |> Repo.replica().all()
               |> GraphQL.prepare_logs()

      assert fields(log) == fields(expected)
    end

    test "are found by block number, index and transaction hash", %{newest_first: logs} do
      for expected <- logs do
        params = Map.take(expected, [:block_number, :index, :transaction_hash])
        assert {:ok, log} = GraphQL.get_log(params)
        assert fields(log) == fields(expected)

        assert {:error, "Log not found."} =
                 GraphQL.get_log(%{params | transaction_hash: transaction_hash()})
      end
    end
  end

  describe "address_to_logs/3 with logs which are not processed yet" do
    setup do
      address = insert(:contract_address)

      Enum.each(11..15, fn block_number ->
        transaction = :transaction |> insert() |> with_block(insert(:block, number: block_number))
        insert(:log, address: address, transaction: transaction, block: transaction.block, block_number: block_number)
      end)

      %{address: address}
    end

    test "returns an error if they may belong to the page or to the rows skipped before it", %{address: address} do
      defer_logs([13])

      assert {:ok, [%Log{block_number: 15}, %Log{block_number: 14}]} = GraphQL.address_to_logs(address.hash, 2, 0)
      assert GraphQL.address_to_logs(address.hash, 3, 0) == {:error, @logs_pending_message}
      # The skipped rows are incomplete as well, so the offset would be wrong
      assert GraphQL.address_to_logs(address.hash, 1, 3) == {:error, @logs_pending_message}
    end

    test "returns an error if the last page may lack older logs", %{address: address} do
      defer_logs([1])

      assert {:ok, [_, _, _, _, _]} = GraphQL.address_to_logs(address.hash, 5, 0)
      assert GraphQL.address_to_logs(address.hash, 6, 0) == {:error, @logs_pending_message}
    end

    test "returns an error for an address without processed logs" do
      address = insert(:address)
      assert GraphQL.address_to_logs(address.hash, 5, 0) == {:ok, []}

      defer_logs([1])
      assert GraphQL.address_to_logs(address.hash, 5, 0) == {:error, @logs_pending_message}
    end
  end

  describe "check_logs_processed/1" do
    test "returns an error only for a block with logs which are not processed yet" do
      defer_logs([10])

      assert GraphQL.check_logs_processed(10) == {:error, @logs_pending_message}
      assert GraphQL.check_logs_processed(9) == :ok
      # a pending transaction
      assert GraphQL.check_logs_processed(nil) == :ok
    end
  end

  describe "get_log/1" do
    test "returns an error instead of a stale log while the logs of its block are not processed yet" do
      transaction = :transaction |> insert() |> with_block(insert(:block, number: 10))
      log = insert(:log, transaction: transaction, block: transaction.block, block_number: 10)
      params = Map.take(log, [:block_number, :index, :transaction_hash])

      defer_logs([9, 11])
      assert {:ok, %Log{}} = GraphQL.get_log(params)

      defer_logs([10])
      assert GraphQL.get_log(params) == {:error, @logs_pending_message}
    end
  end

  describe "address_to_logs_query/3 with blocks out of consensus" do
    test "excludes logs of a block which lost consensus" do
      address = insert(:contract_address)

      [log, _] =
        for consensus <- [true, false] do
          transaction = :transaction |> insert() |> with_block(insert(:block))
          transaction.block |> Ecto.Changeset.change(consensus: consensus) |> Repo.update!()

          insert(:log,
            address: address,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number
          )
        end

      logs = address.hash |> GraphQL.address_to_logs_query(10, 0) |> Repo.replica().all()

      assert Enum.map(logs, & &1.index) == [log.index]
    end
  end

  describe "transaction_to_logs_query/1" do
    test "orders logs by ascending index" do
      transaction = :transaction |> insert() |> with_block()

      for index <- [2, 0, 1] do
        insert(:log,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          index: index
        )
      end

      logs = transaction |> GraphQL.transaction_to_logs_query() |> Repo.replica().all()

      assert Enum.map(logs, & &1.index) == [0, 1, 2]
    end

    test "excludes logs of an earlier inclusion" do
      stale_block = insert(:block, consensus: false)
      transaction = :transaction |> insert() |> with_block(insert(:block))

      for {block, index} <- [{stale_block, 0}, {transaction.block, 1}] do
        insert(:log, transaction: transaction, block: block, block_number: block.number, index: index)
      end

      logs = transaction |> GraphQL.transaction_to_logs_query() |> Repo.replica().all()

      assert Enum.map(logs, &{&1.block_number, &1.index}) == [{transaction.block_number, 1}]
    end

    test "returns nothing for a pending transaction" do
      assert :transaction
             |> insert()
             |> GraphQL.transaction_to_logs_query()
             |> Repo.replica().all() == []
    end
  end

  describe "transaction_to_token_transfers_query/2" do
    test "returns token transfers of the transaction by ascending log index" do
      transaction = :transaction |> insert() |> with_block()

      for log_index <- [2, 0, 1] do
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: log_index
        )
      end

      # The same transaction in a block which lost consensus
      insert(:token_transfer, transaction: transaction, log_index: 5)
      insert(:token_transfer, transaction: :transaction |> insert() |> with_block())

      token_transfers =
        transaction |> GraphQL.transaction_to_token_transfers_query() |> Repo.replica().all()

      assert Enum.map(token_transfers, & &1.log_index) == [0, 1, 2]
    end

    test "returns nothing for a pending transaction" do
      assert :transaction
             |> insert()
             |> GraphQL.transaction_to_token_transfers_query()
             |> Repo.replica().all() == []
    end
  end

  defp defer_logs(block_numbers), do: DeferredImportQueue.enqueue(Repo, :logs, block_numbers, Import.timestamps())

  defp topic(number) do
    {:ok, hash} = Explorer.Chain.Hash.Full.cast(number)
    hash
  end

  defp fields(log) do
    log
    |> Map.take([
      :address_hash,
      :block_hash,
      :block_number,
      :data,
      :first_topic,
      :second_topic,
      :index,
      :transaction_hash,
      :transaction_index
    ])
    |> Map.new(fn {key, value} -> {key, to_string(value)} end)
  end

  describe "get_internal_transaction/1" do
    test "returns existing internal transaction" do
      transaction = insert(:transaction) |> with_block()

      internal_transaction =
        insert(:internal_transaction,
          transaction: transaction,
          transaction_index: transaction.index,
          index: 0,
          block_number: transaction.block_number
        )

      clauses = %{transaction_hash: transaction.hash, index: internal_transaction.index}

      {:ok, found_internal_transaction} = GraphQL.get_internal_transaction(clauses)

      assert found_internal_transaction.transaction.hash == transaction.hash
      assert found_internal_transaction.index == internal_transaction.index
    end

    test "returns error tuple for non-existent internal transaction" do
      transaction = build(:transaction)

      internal_transaction = build(:internal_transaction, transaction: transaction, index: 0)

      clauses = %{transaction_hash: transaction.hash, index: internal_transaction.index}

      assert GraphQL.get_internal_transaction(clauses) ==
               {:error, "Internal transaction not found."}
    end
  end

  describe "transaction_to_internal_transactions_query/1" do
    test "with transaction with one internal transaction" do
      transaction1 = insert(:transaction) |> with_block()
      transaction2 = insert(:transaction) |> with_block()

      internal_transaction =
        insert(:internal_transaction_create,
          transaction: transaction1,
          transaction_index: transaction1.index,
          index: 0,
          block_number: transaction1.block_number
        )

      insert(:internal_transaction_create,
        transaction: transaction2,
        transaction_index: transaction2.index,
        index: 0,
        block_number: transaction2.block_number
      )

      [found_internal_transaction] =
        transaction1
        |> GraphQL.transaction_to_internal_transactions_query()
        |> Repo.replica().all()
        |> InternalTransaction.preload_transaction()

      assert found_internal_transaction.transaction.hash == transaction1.hash
      assert found_internal_transaction.index == internal_transaction.index
    end

    test "with transaction with multiple internal transactions" do
      transaction1 = insert(:transaction) |> with_block()
      transaction2 = insert(:transaction) |> with_block()

      for index <- 0..2 do
        insert(:internal_transaction_create,
          transaction: transaction1,
          transaction_index: transaction1.index,
          index: index,
          block_number: transaction1.block_number
        )
      end

      insert(:internal_transaction_create,
        transaction: transaction2,
        transaction_index: transaction2.index,
        index: 0,
        block_number: transaction2.block_number
      )

      found_internal_transactions =
        transaction1
        |> GraphQL.transaction_to_internal_transactions_query()
        |> Repo.replica().all()
        |> InternalTransaction.preload_transaction()

      assert length(found_internal_transactions) == 3

      for found_internal_transaction <- found_internal_transactions do
        assert found_internal_transaction.transaction.hash == transaction1.hash
      end
    end

    test "orders internal transactions by ascending index" do
      transaction = insert(:transaction) |> with_block()

      insert(:internal_transaction_create,
        transaction: transaction,
        transaction_index: transaction.index,
        index: 2,
        block_number: transaction.block_number
      )

      insert(:internal_transaction_create,
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        block_number: transaction.block_number
      )

      insert(:internal_transaction_create,
        transaction: transaction,
        transaction_index: transaction.index,
        index: 1,
        block_number: transaction.block_number
      )

      found_internal_transactions =
        transaction
        |> GraphQL.transaction_to_internal_transactions_query()
        |> Repo.replica().all()

      index_order = Enum.map(found_internal_transactions, & &1.index)

      assert index_order == Enum.sort(index_order)
    end

    # Note that `transaction_to_internal_transactions_query/1` relies on
    # `Explorer.Chain.where_transaction_has_multiple_transactions/1` to ensure the
    # following behavior:
    #
    # * exclude internal transactions of type call with no siblings in the
    #   transaction
    #
    # * include internal transactions of type create, reward, or suicide
    #   even when they are alone in the parent transaction
    #
    # These two requirements are tested in `Explorer.ChainTest`.
  end

  describe "get_token_transfer/1" do
    test "returns existing token transfer" do
      transaction = insert(:transaction)
      token_transfer = insert(:token_transfer, transaction: transaction)

      clauses = %{
        transaction_hash: token_transfer.transaction_hash,
        log_index: token_transfer.log_index
      }

      {:ok, found_token_transfer} = GraphQL.get_token_transfer(clauses)

      assert found_token_transfer.transaction_hash == token_transfer.transaction_hash
      assert found_token_transfer.log_index == token_transfer.log_index
    end

    test " returns error tuple for non-existing token transfer" do
      transaction = insert(:transaction)
      token_transfer = build(:token_transfer, transaction: transaction)

      clauses = %{transaction_hash: transaction.hash, log_index: token_transfer.log_index}

      assert GraphQL.get_token_transfer(clauses) == {:error, "Token transfer not found."}
    end
  end

  describe "list_token_transfers_query/1,2" do
    test "with token contract address hash with zero token transfers" do
      result =
        :address
        |> insert()
        |> Map.get(:hash)
        |> GraphQL.list_token_transfers_query()
        |> Repo.replica().all()

      assert result == []
    end

    test "does not join transactions" do
      {sql, _params} =
        Repo.to_sql(:all, GraphQL.list_token_transfers_query(insert(:address).hash))

      # The join would cost a lookup for every row skipped by OFFSET.
      refute sql =~ ~s("transactions")
      assert sql =~ ~s("transaction_hash" IS NULL)
    end

    test "returns all expected token transfer fields" do
      transaction = insert(:transaction)
      token_transfer = insert(:token_transfer, transaction: transaction)

      [found_token_transfer] =
        token_transfer.token_contract_address_hash
        |> GraphQL.list_token_transfers_query()
        |> Repo.replica().all()

      expected_fields = ~w(
        amount
        block_number
        log_index
        token_id
        from_address_hash
        to_address_hash
        token_contract_address_hash
        transaction_hash
      )a

      for expected_field <- expected_fields do
        assert Map.get(found_token_transfer, expected_field) ==
                 Map.get(token_transfer, expected_field)
      end
    end

    test "orders token transfers by descending block number" do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)

      transactions_block2 =
        2
        |> insert_list(:transaction)
        |> with_block(second_block)

      transactions_block3 =
        2
        |> insert_list(:transaction)
        |> with_block(third_block)

      transactions_block1 =
        2
        |> insert_list(:transaction)
        |> with_block(first_block)

      all_transactions =
        Enum.concat([transactions_block2, transactions_block3, transactions_block1])

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address)

      for transaction <- all_transactions do
        token_transfer_attrs1 = %{
          block_number: transaction.block_number,
          log_index: 0,
          transaction: transaction,
          token_contract_address: token_address
        }

        token_transfer_attrs2 = %{
          block_number: transaction.block_number,
          log_index: 1,
          transaction: transaction,
          token_contract_address: token_address
        }

        insert(:token_transfer, token_transfer_attrs1)
        insert(:token_transfer, token_transfer_attrs2)
      end

      found_token_transfers =
        token_address.hash
        |> GraphQL.list_token_transfers_query()
        |> Repo.replica().all()
        |> Repo.replica().preload(:transaction)

      block_number_order = Enum.map(found_token_transfers, & &1.block_number)

      assert block_number_order == Enum.sort(block_number_order, &(&1 >= &2))
    end

    test "hides scam token transfers when hide_scam_addresses is enabled and show_scam_tokens? is false" do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address)
      insert(:scam_badge_to_address, address_hash: token_address.hash)
      transaction = insert(:transaction)
      insert(:token_transfer, transaction: transaction, token_contract_address: token_address)

      result =
        token_address.hash
        |> GraphQL.list_token_transfers_query(show_scam_tokens?: false)
        |> Repo.replica().all()

      assert result == []
    end

    test "does not return transfers of a token without a token row when hiding scam tokens" do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      assert ScamAddresses.token_transfers_filter() == :anti_join

      token_address = insert(:contract_address)

      insert(:token_transfer,
        transaction: insert(:transaction),
        token_contract_address: token_address
      )

      assert token_address.hash
             |> GraphQL.list_token_transfers_query(show_scam_tokens?: false)
             |> Repo.replica().all() == []
    end

    test "shows scam token transfers when show_scam_tokens? is true" do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address)
      insert(:scam_badge_to_address, address_hash: token_address.hash)
      transaction = insert(:transaction)

      token_transfer =
        insert(:token_transfer, transaction: transaction, token_contract_address: token_address)

      [found_token_transfer] =
        token_address.hash
        |> GraphQL.list_token_transfers_query(show_scam_tokens?: true)
        |> Repo.replica().all()

      assert found_token_transfer.transaction_hash == token_transfer.transaction_hash
      assert found_token_transfer.log_index == token_transfer.log_index
    end

    test "shows scam token transfers when hide_scam_addresses is disabled regardless of show_scam_tokens?" do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, false)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address)
      insert(:scam_badge_to_address, address_hash: token_address.hash)
      transaction = insert(:transaction)

      token_transfer =
        insert(:token_transfer, transaction: transaction, token_contract_address: token_address)

      [found_token_transfer] =
        token_address.hash
        |> GraphQL.list_token_transfers_query(show_scam_tokens?: false)
        |> Repo.replica().all()

      assert found_token_transfer.transaction_hash == token_transfer.transaction_hash
      assert found_token_transfer.log_index == token_transfer.log_index
    end
  end

  describe "list_token_transfers_query/2 with the NOT EXISTS scam filter" do
    setup do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      scam_token_address = insert(:contract_address)
      insert(:token, contract_address: scam_token_address)
      insert(:scam_badge_to_address, address_hash: scam_token_address.hash)

      insert(:token_transfer,
        transaction: insert(:transaction),
        token_contract_address: scam_token_address
      )

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address)

      token_transfer =
        insert(:token_transfer,
          transaction: insert(:transaction),
          token_contract_address: token_address
        )

      # With more scam addresses than tokens PostgreSQL expects no token to
      # survive the anti-join, which is what makes the cache pick NOT EXISTS.
      insert_list(10, :scam_badge_to_address)
      Repo.query!("ANALYZE tokens")
      Repo.query!("ANALYZE scam_address_badge_mappings")

      start_supervised!(ScamAddresses)
      ScamAddresses.reload()

      assert ScamAddresses.token_transfers_filter() == :not_exists

      %{
        scam_token_address: scam_token_address,
        token_address: token_address,
        token_transfer: token_transfer
      }
    end

    test "hides scam token transfers", %{
      scam_token_address: scam_token_address,
      token_address: token_address,
      token_transfer: token_transfer
    } do
      assert scam_token_address.hash
             |> GraphQL.list_token_transfers_query(show_scam_tokens?: false)
             |> Repo.replica().all() == []

      assert [found_token_transfer] =
               token_address.hash
               |> GraphQL.list_token_transfers_query(show_scam_tokens?: false)
               |> Repo.replica().all()

      assert found_token_transfer.transaction_hash == token_transfer.transaction_hash
      assert found_token_transfer.log_index == token_transfer.log_index
    end

    # The anti-join drops such transfers through its inner join with the token
    # table, and the result must not depend on which form the cache picked.
    test "does not return transfers of a token without a token row" do
      token_address = insert(:contract_address)

      insert(:token_transfer,
        transaction: insert(:transaction),
        token_contract_address: token_address
      )

      assert token_address.hash
             |> GraphQL.list_token_transfers_query(show_scam_tokens?: false)
             |> Repo.replica().all() == []
    end

    test "keeps OFFSET 0 in the filter", %{token_address: token_address} do
      {sql, _params} =
        Repo.to_sql(
          :all,
          GraphQL.list_token_transfers_query(token_address.hash, show_scam_tokens?: false)
        )

      # Without OFFSET 0 PostgreSQL turns the subquery back into the anti-join
      # whose estimate the NOT EXISTS filter is there to avoid.
      assert sql =~ ~r/NOT EXISTS \(SELECT .* OFFSET 0\)/
    end
  end
end
