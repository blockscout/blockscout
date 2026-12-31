# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.ChainTest do
  use Explorer.DataCase
  use EthereumJSONRPC.Case

  require Ecto.Query

  import Explorer.Factory
  import Mox

  alias Explorer.{Chain, Factory, PagingOptions, Repo}

  alias Explorer.Chain.{
    Address,
    Block,
    Data,
    Hash,
    Import,
    InternalTransaction,
    Log,
    Token,
    TokenTransfer,
    Transaction,
    Wei
  }

  alias Explorer.Chain.Cache.{ChainId, Uncles}

  alias Explorer.Chain.Cache.Counters.{
    BlocksCount,
    TransactionsCount,
    PendingBlockOperationCount,
    PendingTransactionOperationCount
  }

  alias Explorer.Chain.MultichainSearchDb.{BalancesExportQueue, MainExportQueue}

  alias Explorer.TestHelper

  alias Explorer.Utility.{AddressIdToAddressHash, DeferredImportQueue, LogFirstTopic}

  @first_topic_hex_string "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
  @second_topic_hex_string "0x000000000000000000000000e8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca"
  @third_topic_hex_string "0x000000000000000000000000515c09c5bba1ed566b02a5b0599ec5d5d0aee73d"

  doctest Explorer.Chain

  setup :set_mox_global

  setup :verify_on_exit!

  describe "address_to_logs/2" do
    test "fetches logs" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction1 =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      insert(:log,
        block: transaction1.block,
        block_number: transaction1.block_number,
        transaction: transaction1,
        index: 1,
        address: address
      )

      transaction2 =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      insert(:log,
        block: transaction2.block,
        block_number: transaction2.block_number,
        transaction: transaction2,
        index: 2,
        address: address
      )

      assert Enum.count(Chain.address_to_logs(address_hash, false)) == 2
    end

    test "fetches only logs of the address ordered from the newest" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      for index <- 1..3 do
        insert(:log,
          block: transaction.block,
          block_number: transaction.block_number,
          transaction: transaction,
          index: index,
          address: address
        )
      end

      insert(:log,
        block: transaction.block,
        block_number: transaction.block_number,
        transaction: transaction,
        index: 4,
        address: insert(:address)
      )

      assert [3, 2, 1] == address_hash |> Chain.address_to_logs(false) |> Enum.map(& &1.index)

      paging_options = %PagingOptions{page_size: 1}

      assert [3] == address_hash |> Chain.address_to_logs(false, paging_options: paging_options) |> Enum.map(& &1.index)

      paging_options = %PagingOptions{page_size: 50, key: {transaction.block_number, 2}}

      assert [1] == address_hash |> Chain.address_to_logs(false, paging_options: paging_options) |> Enum.map(& &1.index)
    end

    test "paginates logs" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      1..51
      |> Enum.map(fn index ->
        insert(:log,
          block: transaction.block,
          transaction: transaction,
          index: index,
          address: address,
          block_number: transaction.block_number
        )
      end)

      paging_options1 = %PagingOptions{page_size: 1}

      [_log] = Chain.address_to_logs(address_hash, false, paging_options: paging_options1)

      paging_options2 = %PagingOptions{page_size: 60, key: {transaction.block_number, 51}}

      assert Enum.count(Chain.address_to_logs(address_hash, false, paging_options: paging_options2)) == 50
    end

    test "searches logs by topic when the first topic matches" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction1 =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      insert(:log,
        block: transaction1.block,
        transaction: transaction1,
        index: 1,
        address: address,
        block_number: transaction1.block_number
      )

      first_topic_hex_string = "0x7fcf532c15f0a6db0bd6d0e038bea71d30d808c7d98cb3bf7268a95bf5081b65"
      {:ok, first_topic} = Explorer.Chain.Hash.Full.cast(first_topic_hex_string)

      transaction2 =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      insert(:log,
        block: transaction2.block,
        transaction: transaction2,
        transaction_index: transaction2.index,
        index: 2,
        address: address,
        first_topic: first_topic,
        block_number: transaction2.block_number
      )

      [found_log] = Chain.address_to_logs(address_hash, false, topic: first_topic_hex_string)

      assert found_log.transaction.hash == transaction2.hash
    end

    test "searches logs by topic when the fourth topic matches" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction1 =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      fourth_topic_hex_string = "0x927abf391899d10d331079a63caffa905efa7075a44a7bbd52b190db4c4308fb"
      {:ok, fourth_topic} = Explorer.Chain.Hash.Full.cast(fourth_topic_hex_string)

      insert(:log,
        block: transaction1.block,
        block_number: transaction1.block_number,
        transaction: transaction1,
        transaction_index: transaction1.index,
        index: 1,
        address: address,
        fourth_topic: fourth_topic
      )

      transaction2 =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      insert(:log,
        block: transaction2.block,
        block_number: transaction2.block.number,
        transaction: transaction2,
        transaction_index: transaction2.index,
        index: 2,
        address: address
      )

      [found_log] = Chain.address_to_logs(address_hash, false, topic: fourth_topic_hex_string)

      assert found_log.transaction.hash == transaction1.hash
    end
  end

  describe "balance/2" do
    test "with Address.t with :wei" do
      assert Chain.balance(%Address{fetched_coin_balance: %Wei{value: Decimal.new(1)}}, :wei) == Decimal.new(1)
      assert Chain.balance(%Address{fetched_coin_balance: nil}, :wei) == nil
    end

    test "with Address.t with :gwei" do
      assert Chain.balance(%Address{fetched_coin_balance: %Wei{value: Decimal.new(1)}}, :gwei) == Decimal.new("1e-9")
      assert Chain.balance(%Address{fetched_coin_balance: %Wei{value: Decimal.new("1e9")}}, :gwei) == Decimal.new(1)
      assert Chain.balance(%Address{fetched_coin_balance: nil}, :gwei) == nil
    end

    test "with Address.t with :ether" do
      assert Chain.balance(%Address{fetched_coin_balance: %Wei{value: Decimal.new(1)}}, :ether) == Decimal.new("1e-18")
      assert Chain.balance(%Address{fetched_coin_balance: %Wei{value: Decimal.new("1e18")}}, :ether) == Decimal.new(1)
      assert Chain.balance(%Address{fetched_coin_balance: nil}, :ether) == nil
    end
  end

  describe "block_to_transactions/2" do
    test "without transactions" do
      block = insert(:block)

      assert Repo.aggregate(Transaction, :count, :hash) == 0

      assert [] = Chain.block_to_transactions(block.hash)
    end

    test "with transactions" do
      %Transaction{block: block, hash: transaction_hash} =
        :transaction
        |> insert()
        |> with_block()

      assert [%Transaction{hash: ^transaction_hash}] = Chain.block_to_transactions(block.hash)
    end

    test "with transactions can be paginated by {index}" do
      block = insert(:block)

      second_page_hashes =
        50
        |> insert_list(:transaction)
        |> with_block(block)
        |> Enum.map(& &1.hash)

      %Transaction{index: index} =
        :transaction
        |> insert()
        |> with_block(block)

      assert second_page_hashes ==
               block.hash
               |> Chain.block_to_transactions(paging_options: %PagingOptions{key: {block.number, index}, page_size: 50})
               |> Enum.map(& &1.hash)
    end

    test "returns transactions with token_transfers preloaded" do
      address = insert(:address)
      block = insert(:block)
      token_contract_address = insert(:contract_address)
      token = insert(:token, contract_address: token_contract_address)

      transaction =
        :transaction
        |> insert()
        |> with_block(block)

      insert_list(
        2,
        :token_transfer,
        to_address: address,
        transaction: transaction,
        token_contract_address: token_contract_address,
        token: token
      )

      fetched_transaction = List.first(Explorer.Chain.block_to_transactions(block.hash))
      assert fetched_transaction.hash == transaction.hash
      assert length(fetched_transaction.token_transfers) == 2
    end
  end

  describe "block_to_gas_used_by_1559_transactions/1" do
    test "sum of gas_usd from all transactions including legacy" do
      block = insert(:block, base_fee_per_gas: 4)

      insert(:transaction,
        gas_used: 4,
        cumulative_gas_used: 3,
        block_number: block.number,
        block_hash: block.hash,
        index: 1,
        max_fee_per_gas: 0,
        max_priority_fee_per_gas: 3
      )

      insert(:transaction,
        gas_used: 6,
        cumulative_gas_used: 3,
        block_number: block.number,
        block_hash: block.hash,
        index: 2
      )

      assert Decimal.new(10) == Chain.block_to_gas_used_by_1559_transactions(block.hash)
    end
  end

  describe "block_to_priority_fee_of_1559_transactions/1" do
    test "with transactions: transaction.max_fee_per_gas = 0" do
      block = insert(:block, base_fee_per_gas: 4)

      insert(:transaction,
        gas_used: 4,
        cumulative_gas_used: 3,
        block_number: block.number,
        block_hash: block.hash,
        index: 1,
        max_fee_per_gas: 0,
        max_priority_fee_per_gas: 3
      )

      assert Decimal.new(0) == Chain.block_to_priority_fee_of_1559_transactions(block.hash)
    end

    test "with transactions: transaction.max_fee_per_gas - block.base_fee_per_gas >= transaction.max_priority_fee_per_gas" do
      block = insert(:block, base_fee_per_gas: 1)

      insert(:transaction,
        gas_used: 3,
        cumulative_gas_used: 3,
        block_number: block.number,
        block_hash: block.hash,
        index: 1,
        max_fee_per_gas: 5,
        max_priority_fee_per_gas: 1
      )

      assert Decimal.new(3) == Chain.block_to_priority_fee_of_1559_transactions(block.hash)
    end

    test "with transactions: transaction.max_fee_per_gas - block.base_fee_per_gas < transaction.max_priority_fee_per_gas" do
      block = insert(:block, base_fee_per_gas: 4)

      insert(:transaction,
        gas_used: 4,
        cumulative_gas_used: 3,
        block_number: block.number,
        block_hash: block.hash,
        index: 1,
        max_fee_per_gas: 5,
        max_priority_fee_per_gas: 3
      )

      assert Decimal.new(4) == Chain.block_to_priority_fee_of_1559_transactions(block.hash)
    end

    test "with legacy transactions" do
      block = insert(:block, base_fee_per_gas: 1)

      insert(:transaction,
        gas_price: 5,
        gas_used: 6,
        cumulative_gas_used: 6,
        block_number: block.number,
        block_hash: block.hash,
        index: 1
      )

      assert Decimal.new(24) == Chain.block_to_priority_fee_of_1559_transactions(block.hash)
    end

    test "0 in blockchain with no EIP-1559 implemented" do
      block = insert(:block, base_fee_per_gas: nil)

      insert(:transaction,
        gas_price: 1,
        gas_used: 4,
        cumulative_gas_used: 4,
        block_number: block.number,
        block_hash: block.hash,
        index: 1
      )

      assert 0 == Chain.block_to_priority_fee_of_1559_transactions(block.hash)
    end
  end

  describe "block_to_transaction_count/1" do
    test "without transactions" do
      block = insert(:block)

      assert Chain.block_to_transaction_count(block.hash) == 0
    end

    test "with transactions" do
      %Transaction{block: block} =
        :transaction
        |> insert()
        |> with_block()

      assert Chain.block_to_transaction_count(block.hash) == 1
    end
  end

  describe "confirmations/1" do
    test "with block.number == block_height " do
      block = insert(:block)
      block_height = Chain.block_height()

      assert block.number == block_height
      assert {:ok, 1} = Chain.confirmations(block, block_height: block_height)
    end

    test "with block.number < block_height" do
      block = insert(:block)
      block_height = block.number + 2

      assert block.number < block_height
      assert {:ok, confirmations} = Chain.confirmations(block, block_height: block_height)
      assert confirmations == block_height - block.number + 1
    end
  end

  describe "fee/2" do
    test "without receipt with :wei unit" do
      assert Transaction.fee(
               %Transaction{gas: Decimal.new(3), gas_price: %Wei{value: Decimal.new(2)}, gas_used: nil},
               :wei
             ) ==
               {:maximum, Decimal.new(6)}
    end

    test "without receipt with :gwei unit" do
      assert Transaction.fee(
               %Transaction{gas: Decimal.new(3), gas_price: %Wei{value: Decimal.new(2)}, gas_used: nil},
               :gwei
             ) ==
               {:maximum, Decimal.new("6e-9")}
    end

    test "without receipt with :ether unit" do
      assert Transaction.fee(
               %Transaction{gas: Decimal.new(3), gas_price: %Wei{value: Decimal.new(2)}, gas_used: nil},
               :ether
             ) ==
               {:maximum, Decimal.new("6e-18")}
    end

    test "with receipt with :wei unit" do
      assert Transaction.fee(
               %Transaction{
                 gas: Decimal.new(3),
                 gas_price: %Wei{value: Decimal.new(2)},
                 gas_used: Decimal.new(2)
               },
               :wei
             ) == {:actual, Decimal.new(4)}
    end

    test "with receipt with :gwei unit" do
      assert Transaction.fee(
               %Transaction{
                 gas: Decimal.new(3),
                 gas_price: %Wei{value: Decimal.new(2)},
                 gas_used: Decimal.new(2)
               },
               :gwei
             ) == {:actual, Decimal.new("4e-9")}
    end

    test "with receipt with :ether unit" do
      assert Transaction.fee(
               %Transaction{
                 gas: Decimal.new(3),
                 gas_price: %Wei{value: Decimal.new(2)},
                 gas_used: Decimal.new(2)
               },
               :ether
             ) == {:actual, Decimal.new("4e-18")}
    end
  end

  describe "fetch_token_transfers_from_token_hash/2" do
    test "without token transfers" do
      %Token{contract_address_hash: contract_address_hash} = insert(:token)

      assert Chain.fetch_token_transfers_from_token_hash(contract_address_hash) == []
    end

    test "with token transfers" do
      address = insert(:address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      %TokenTransfer{
        transaction_hash: token_transfer_transaction_hash,
        log_index: token_transfer_log_index,
        token_contract_address_hash: token_contract_address_hash
      } = insert(:token_transfer, to_address: address, transaction: transaction)

      assert token_contract_address_hash
             |> Chain.fetch_token_transfers_from_token_hash()
             |> Enum.map(&{&1.transaction_hash, &1.log_index}) == [
               {token_transfer_transaction_hash, token_transfer_log_index}
             ]
    end
  end

  describe "finished_indexing_internal_transactions?/0" do
    setup do
      Supervisor.terminate_child(Explorer.Supervisor, PendingBlockOperationCount.child_id())
      Supervisor.restart_child(Explorer.Supervisor, PendingBlockOperationCount.child_id())
      Supervisor.terminate_child(Explorer.Supervisor, PendingTransactionOperationCount.child_id())
      Supervisor.restart_child(Explorer.Supervisor, PendingTransactionOperationCount.child_id())

      on_exit(fn ->
        Supervisor.terminate_child(Explorer.Supervisor, PendingBlockOperationCount.child_id())
        Supervisor.terminate_child(Explorer.Supervisor, PendingTransactionOperationCount.child_id())
      end)
    end

    test "finished indexing" do
      block = insert(:block, number: 1)

      :transaction
      |> insert()
      |> with_block(block)

      assert Chain.finished_indexing_internal_transactions?()
    end

    test "finished indexing (no transactions)" do
      assert Chain.finished_indexing_internal_transactions?()
    end

    test "not finished indexing" do
      block = insert(:block, number: 1)

      :transaction
      |> insert()
      |> with_block(block)

      insert(:pending_block_operation, block: block, block_number: block.number)

      configuration = Application.get_env(:indexer, Indexer.Fetcher.InternalTransaction.Supervisor)
      Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction.Supervisor, disabled?: false)

      geth_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, Keyword.put(geth_config, :block_traceable?, true))

      on_exit(fn ->
        Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction.Supervisor, configuration)
        Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, geth_config)
      end)

      refute Chain.finished_indexing_internal_transactions?()
    end
  end

  describe "gas_price/2" do
    test ":wei unit" do
      assert Chain.gas_price(%Transaction{gas_price: %Wei{value: Decimal.new(1)}}, :wei) == Decimal.new(1)
    end

    test ":gwei unit" do
      assert Chain.gas_price(%Transaction{gas_price: %Wei{value: Decimal.new(1)}}, :gwei) == Decimal.new("1e-9")

      assert Chain.gas_price(%Transaction{gas_price: %Wei{value: Decimal.new("1e9")}}, :gwei) == Decimal.new(1)
    end

    test ":ether unit" do
      assert Chain.gas_price(%Transaction{gas_price: %Wei{value: Decimal.new(1)}}, :ether) == Decimal.new("1e-18")

      assert Chain.gas_price(%Transaction{gas_price: %Wei{value: Decimal.new("1e18")}}, :ether) == Decimal.new(1)
    end
  end

  describe "hashes_to_addresses/1" do
    test "with existing addresses" do
      address1 = insert(:address, hash: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed")
      address2 = insert(:address, hash: "0x6aaeb6053f3e94c9b9a09f33669435e7ef1beaed")
      # in opposite of insertion order, to check that ordering matches ordering of arguments
      # regression test for https://github.com/poanetwork/blockscout/issues/843
      hashes = [address2.hash, address1.hash]

      [found_address1, found_address2] = Explorer.Chain.hashes_to_addresses(hashes)

      %Explorer.Chain.Address{hash: found_hash1} = found_address1
      %Explorer.Chain.Address{hash: found_hash2} = found_address2

      assert found_hash1 == address2.hash
      assert found_hash2 == address1.hash

      hashes = [address1.hash, address2.hash]

      [found_address1, found_address2] = Explorer.Chain.hashes_to_addresses(hashes)

      %Explorer.Chain.Address{hash: found_hash1} = found_address1
      %Explorer.Chain.Address{hash: found_hash2} = found_address2

      assert found_hash1 == address1.hash
      assert found_hash2 == address2.hash
    end

    test "with nonexistent addresses" do
      hash1 = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
      hash2 = "0x6aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
      hashes = [hash1, hash2]

      assert Explorer.Chain.hashes_to_addresses(hashes) == []
    end
  end

  describe "hash_to_transaction/2" do
    test "with transaction with block required without block returns {:error, :not_found}" do
      %Transaction{hash: hash_with_block} =
        :transaction
        |> insert()
        |> with_block()

      %Transaction{hash: hash_without_index} = insert(:transaction)

      assert {:ok, %Transaction{hash: ^hash_with_block}} =
               Chain.hash_to_transaction(
                 hash_with_block,
                 necessity_by_association: %{block: :required}
               )

      assert {:error, :not_found} =
               Chain.hash_to_transaction(
                 hash_without_index,
                 necessity_by_association: %{block: :required}
               )

      assert {:ok, %Transaction{hash: ^hash_without_index}} =
               Chain.hash_to_transaction(
                 hash_without_index,
                 necessity_by_association: %{block: :optional}
               )
    end

    test "transaction with multiple create internal transactions is returned" do
      transaction =
        %Transaction{hash: hash_with_block} =
        :transaction
        |> insert()
        |> with_block()

      insert(:internal_transaction,
        transaction: transaction,
        index: 0,
        block_number: transaction.block_number,
        transaction_index: transaction.index
      )

      Enum.each(1..3, fn index ->
        insert(:internal_transaction_create,
          transaction: transaction,
          index: index,
          block_number: transaction.block_number,
          transaction_index: transaction.index
        )
      end)

      assert {:ok, %Transaction{hash: ^hash_with_block}} = Chain.hash_to_transaction(hash_with_block)
    end
  end

  describe "hash_to_address/1" do
    test "returns not found if the address doesn't exist" do
      hash_str = "0xcbbcd5ac86f9a50e13313633b262e16f695a90c2"
      {:ok, hash} = Chain.string_to_address_hash(hash_str)

      assert {:error, :not_found} = Chain.hash_to_address(hash)
    end

    test "returns the correct address if it exists" do
      address = insert(:address)

      assert {:ok, address_from_db} = Chain.hash_to_address(address.hash)
      assert address_from_db.hash == address.hash
      assert address_from_db.inserted_at == address.inserted_at
    end
  end

  describe "find_or_insert_address_from_hash/1" do
    test "returns an address if it already exists" do
      address = insert(:address)

      assert {:ok, address_from_db} = Chain.find_or_insert_address_from_hash(address.hash)
      assert address_from_db.hash == address.hash
      assert address_from_db.inserted_at == address.inserted_at
    end

    test "returns an address if it doesn't exist" do
      hash_str = "0xcbbcd5ac86f9a50e13313633b262e16f695a90c2"
      {:ok, hash} = Chain.string_to_address_hash(hash_str)

      assert {:ok, %Chain.Address{hash: ^hash}} = Chain.find_or_insert_address_from_hash(hash)
    end
  end

  describe "hashes_to_transactions/2" do
    test "with transaction with block required without block returns nil" do
      [%Transaction{hash: hash_with_block1}, %Transaction{hash: hash_with_block2}] =
        2
        |> insert_list(:transaction)
        |> with_block()

      [%Transaction{hash: hash_without_index1}, %Transaction{hash: hash_without_index2}] = insert_list(2, :transaction)

      assert [%Transaction{hash: ^hash_with_block2}, %Transaction{hash: ^hash_with_block1}] =
               Chain.hashes_to_transactions(
                 [hash_with_block1, hash_with_block2],
                 necessity_by_association: %{block: :required}
               )

      assert [] =
               Chain.hashes_to_transactions(
                 [hash_without_index1, hash_without_index2],
                 necessity_by_association: %{block: :required}
               )

      assert [hash_without_index1, hash_without_index2]
             |> Chain.hashes_to_transactions(necessity_by_association: %{block: :optional})
             |> Enum.all?(&(&1.hash in [hash_without_index1, hash_without_index2]))
    end

    test "returns transactions with token_transfers preloaded" do
      address = insert(:address)
      token_contract_address = insert(:contract_address)
      token = insert(:token, contract_address: token_contract_address)

      [transaction1, transaction2] =
        2
        |> insert_list(:transaction)
        |> with_block()

      %TokenTransfer{transaction_hash: transaction_hash1, log_index: log_index1} =
        insert(
          :token_transfer,
          to_address: address,
          transaction: transaction1,
          token_contract_address: token_contract_address,
          token: token
        )

      %TokenTransfer{transaction_hash: transaction_hash2, log_index: log_index2} =
        insert(
          :token_transfer,
          to_address: address,
          transaction: transaction2,
          token_contract_address: token_contract_address,
          token: token
        )

      fetched_transactions = Explorer.Chain.hashes_to_transactions([transaction1.hash, transaction2.hash])

      assert Enum.all?(fetched_transactions, fn transaction ->
               %TokenTransfer{transaction_hash: transaction_hash, log_index: log_index} =
                 hd(transaction.token_transfers)

               {transaction_hash, log_index} in [{transaction_hash1, log_index1}, {transaction_hash2, log_index2}]
             end)
    end
  end

  describe "indexed_ratio_blocks/0" do
    setup do
      Supervisor.terminate_child(Explorer.Supervisor, Explorer.Chain.Cache.Counters.BlocksCount.child_id())
      Supervisor.restart_child(Explorer.Supervisor, Explorer.Chain.Cache.Counters.BlocksCount.child_id())

      initial_env = Application.get_env(:indexer, :block_ranges)

      on_exit(fn ->
        Application.put_env(:indexer, :block_ranges, initial_env)
      end)
    end

    test "returns indexed ratio" do
      for index <- 5..9 do
        insert(:block, number: index, consensus: true)
      end

      BlocksCount.get()

      assert Decimal.compare(Chain.indexed_ratio_blocks(), Decimal.from_float(0.5)) == :eq
    end

    test "returns 1 if no blocks" do
      assert Decimal.new(1) == Chain.indexed_ratio_blocks()
    end

    test "returns 1.0 if fully indexed blocks" do
      for index <- 0..9 do
        insert(:block, number: index, consensus: true)
        Process.sleep(200)
      end

      BlocksCount.get()

      assert Decimal.compare(Chain.indexed_ratio_blocks(), 1) == :eq
    end

    test "returns 1.0 if fully indexed blocks starting from given FIRST_BLOCK" do
      for index <- 5..9 do
        insert(:block, number: index, consensus: true)
        Process.sleep(200)
      end

      BlocksCount.get()
      Application.put_env(:indexer, :block_ranges, "5..latest")

      assert Decimal.compare(Chain.indexed_ratio_blocks(), 1) == :eq
    end
  end

  describe "indexed_ratio_internal_transactions/0" do
    setup do
      Supervisor.terminate_child(Explorer.Supervisor, PendingBlockOperationCount.child_id())
      Supervisor.restart_child(Explorer.Supervisor, PendingBlockOperationCount.child_id())
      Supervisor.terminate_child(Explorer.Supervisor, PendingTransactionOperationCount.child_id())
      Supervisor.restart_child(Explorer.Supervisor, PendingTransactionOperationCount.child_id())
      configuration = Application.get_env(:indexer, Indexer.Fetcher.InternalTransaction.Supervisor)
      Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction.Supervisor, disabled?: false)

      on_exit(fn ->
        Application.put_env(:indexer, :trace_first_block, 0)
        Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction.Supervisor, configuration)
        Supervisor.terminate_child(Explorer.Supervisor, PendingBlockOperationCount.child_id())
        Supervisor.terminate_child(Explorer.Supervisor, PendingTransactionOperationCount.child_id())
      end)
    end

    test "returns indexed ratio (pending_block_operation)" do
      for index <- 0..9 do
        block = insert(:block, number: index)

        if index === 0 || index === 5 || index === 7 do
          insert(:pending_block_operation, block: block, block_number: block.number)
        end
      end

      config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, Keyword.put(config, :block_traceable?, true))

      on_exit(fn -> Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, config) end)

      Chain.indexed_ratio_internal_transactions()

      assert Decimal.compare(Chain.indexed_ratio_internal_transactions(), Decimal.from_float(0.7)) == :eq
    end

    test "returns indexed ratio (pending_transaction_operation)" do
      for index <- 0..9 do
        block = insert(:block, number: index)

        transaction_hashes =
          2
          |> insert_list(:transaction)
          |> with_block(block)
          |> Enum.map(& &1.hash)

        if index === 0 || index === 5 || index === 7 do
          insert(:pending_transaction_operation, transaction_hash: List.first(transaction_hashes))
        end
      end

      geth_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
      json_rpc_config = Application.get_env(:explorer, :json_rpc_named_arguments)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, Keyword.put(geth_config, :block_traceable?, false))

      Application.put_env(
        :explorer,
        :json_rpc_named_arguments,
        Keyword.put(json_rpc_config, :variant, EthereumJSONRPC.Geth)
      )

      on_exit(fn ->
        Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, geth_config)
        Application.put_env(:explorer, :json_rpc_named_arguments, json_rpc_config)
      end)

      Chain.indexed_ratio_internal_transactions()

      assert Decimal.compare(Chain.indexed_ratio_internal_transactions(), Decimal.from_float(0.7)) == :eq
    end

    test "returns 0 if no blocks" do
      assert Decimal.new(0) == Chain.indexed_ratio_internal_transactions()
    end

    test "returns 1.0 if no pending block operations" do
      for index <- 0..9 do
        insert(:block, number: index)
      end

      assert Decimal.compare(Chain.indexed_ratio_internal_transactions(), 1) == :eq
    end

    test "returns 1.0 if fully indexed blocks with internal transactions starting from given TRACE_FIRST_BLOCK" do
      Application.put_env(:indexer, :trace_first_block, 5)

      for index <- 5..9 do
        insert(:block, number: index)
      end

      assert Decimal.compare(Chain.indexed_ratio_internal_transactions(), 1) == :eq
    end
  end

  describe "address_hash_to_token_transfers/2" do
    test "returns just the token transfers related to the given contract address" do
      contract_address =
        insert(
          :address,
          contract_code: Factory.data("contract_code")
        )

      transaction =
        :transaction
        |> insert(to_address: contract_address)
        |> with_block()

      token_transfer =
        insert(
          :token_transfer,
          to_address: contract_address,
          transaction: transaction
        )

      insert(
        :token_transfer,
        to_address: build(:address),
        transaction: transaction
      )

      transaction =
        contract_address.hash
        |> Chain.address_hash_to_token_transfers()
        |> List.first()

      token_transfers_contract_address =
        Enum.map(
          transaction.token_transfers,
          &{&1.transaction_hash, &1.log_index}
        )

      assert token_transfers_contract_address == [
               {token_transfer.transaction_hash, token_transfer.log_index}
             ]
    end

    test "returns just the token transfers related to the given address" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      token_transfer =
        insert(
          :token_transfer,
          to_address: address,
          transaction: transaction
        )

      insert(
        :token_transfer,
        to_address: build(:address),
        transaction: transaction
      )

      transaction =
        address_hash
        |> Chain.address_hash_to_token_transfers()
        |> List.first()

      token_transfers_related =
        Enum.map(
          transaction.token_transfers,
          &{&1.transaction_hash, &1.log_index}
        )

      assert token_transfers_related == [
               {token_transfer.transaction_hash, token_transfer.log_index}
             ]
    end

    test "fetches token transfers by address hash" do
      address = insert(:address)

      token_transfer =
        insert(
          :token_transfer,
          from_address: address,
          amount: 1
        )

      [transaction_hash] =
        address.hash
        |> Chain.address_hash_to_token_transfers()
        |> Enum.map(& &1.hash)

      assert transaction_hash == token_transfer.transaction_hash
    end
  end

  # Full tests in `test/explorer/import_test.exs`
  describe "import/1" do
    {:ok, first_topic} = Explorer.Chain.Hash.Full.cast(@first_topic_hex_string)
    {:ok, second_topic} = Explorer.Chain.Hash.Full.cast(@second_topic_hex_string)
    {:ok, third_topic} = Explorer.Chain.Hash.Full.cast(@third_topic_hex_string)

    @import_data %{
      blocks: %{
        params: [
          %{
            consensus: true,
            difficulty: 340_282_366_920_938_463_463_374_607_431_768_211_454,
            gas_limit: 6_946_336,
            gas_used: 50450,
            hash: "0xf6b4b8c88df3ebd252ec476328334dc026cf66606a84fb769b3d3cbccc8471bd",
            miner_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
            nonce: 0,
            number: 37,
            parent_hash: "0xc37bbad7057945d1bf128c1ff009fb1ad632110bf6a000aac025a80f7766b66e",
            size: 719,
            timestamp: Timex.parse!("2017-12-15T21:06:30.000000Z", "{ISO:Extended:Z}"),
            total_difficulty: 12_590_447_576_074_723_148_144_860_474_975_121_280_509
          }
        ]
      },
      block_second_degree_relations: %{
        params: [
          %{
            nephew_hash: "0xf6b4b8c88df3ebd252ec476328334dc026cf66606a84fb769b3d3cbccc8471bd",
            uncle_hash: "0xf6b4b8c88df3ebd252ec476328334dc026cf66606a84fb769b3d3cbccc8471be",
            index: 0
          }
        ]
      },
      broadcast: true,
      internal_transactions: %{
        params: [
          %{
            block_number: 37,
            transaction_hash: "0x53bd884872de3e488692881baeec262e7b95234d3965248c39fe992fffd433e5",
            transaction_index: 1,
            # transaction with index 0 is ignored in Nethermind JSON RPC Variant and not ignored in case of Geth
            index: 1,
            trace_address: [],
            type: "call",
            call_type: "call",
            from_address_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
            to_address_hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
            gas: 4_677_320,
            gas_used: 27770,
            input: "0x10855269000000000000000000000000862d67cb0773ee3f8ce7ea89b328ffea861ab3ef",
            output: "0x",
            value: 0
          }
        ],
        with: :blockless_changeset
      },
      logs: %{
        params: [
          %{
            block_hash: "0xf6b4b8c88df3ebd252ec476328334dc026cf66606a84fb769b3d3cbccc8471bd",
            block_number: 37,
            address_hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
            data: "0x0000000000000000000000000000000000000000000000000de0b6b3a7640000",
            first_topic: first_topic,
            second_topic: second_topic,
            third_topic: third_topic,
            fourth_topic: nil,
            index: 0,
            transaction_hash: "0x53bd884872de3e488692881baeec262e7b95234d3965248c39fe992fffd433e5",
            transaction_index: 1
          }
        ]
      },
      transactions: %{
        params: [
          %{
            block_hash: "0xf6b4b8c88df3ebd252ec476328334dc026cf66606a84fb769b3d3cbccc8471bd",
            block_number: 37,
            cumulative_gas_used: 50450,
            from_address_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
            gas: 4_700_000,
            gas_price: 100_000_000_000,
            gas_used: 50450,
            hash: "0x53bd884872de3e488692881baeec262e7b95234d3965248c39fe992fffd433e5",
            index: 1,
            input: "0x10855269000000000000000000000000862d67cb0773ee3f8ce7ea89b328ffea861ab3ef",
            nonce: 4,
            public_key:
              "0xe5d196ad4ceada719d9e592f7166d0c75700f6eab2e3c3de34ba751ea786527cb3f6eb96ad9fdfdb9989ff572df50f1c42ef800af9c5207a38b929aff969b5c9",
            r: 0xA7F8F45CCE375BB7AF8750416E1B03E0473F93C256DA2285D1134FC97A700E01,
            s: 0x1F87A076F13824F4BE8963E3DFFD7300DAE64D5F23C9A062AF0C6EAD347C135F,
            standard_v: 1,
            status: :ok,
            to_address_hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
            v: 0xBE,
            value: 0
          }
        ]
      },
      addresses: %{
        params: [
          %{hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"},
          %{hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca"},
          %{hash: "0x515c09c5bba1ed566b02a5b0599ec5d5d0aee73d"}
        ]
      },
      tokens: %{
        on_conflict: :nothing,
        params: [
          %{
            contract_address_hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
            type: "ERC-20"
          }
        ]
      },
      token_transfers: %{
        params: [
          %{
            block_hash: "0xf6b4b8c88df3ebd252ec476328334dc026cf66606a84fb769b3d3cbccc8471bd",
            amount: Decimal.new(1_000_000_000_000_000_000),
            block_number: 37,
            log_index: 0,
            from_address_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
            to_address_hash: "0x515c09c5bba1ed566b02a5b0599ec5d5d0aee73d",
            token_contract_address_hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
            token_type: "ERC-20",
            transaction_hash: "0x53bd884872de3e488692881baeec262e7b95234d3965248c39fe992fffd433e5"
          }
        ]
      }
    }

    test "with valid data", %{json_rpc_named_arguments: _json_rpc_named_arguments} do
      {:ok, second_topic} = Explorer.Chain.Hash.Full.cast(@second_topic_hex_string)
      {:ok, third_topic} = Explorer.Chain.Hash.Full.cast(@third_topic_hex_string)
      difficulty = Decimal.new(340_282_366_920_938_463_463_374_607_431_768_211_454)
      total_difficulty = Decimal.new(12_590_447_576_074_723_148_144_860_474_975_121_280_509)
      token_transfer_amount = Decimal.new(1_000_000_000_000_000_000)
      gas_limit = Decimal.new(6_946_336)
      gas_used = Decimal.new(50450)

      gas_int = Decimal.new("4677320")
      gas_used_int = Decimal.new("27770")

      %{address_id: from_address_id} =
        AddressIdToAddressHash.find_or_create("0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca")

      %{address_id: to_address_id} = AddressIdToAddressHash.find_or_create("0x8bf38d4764929064f2d4d3a56520a76ab3df415b")

      %{id: first_topic_id} = LogFirstTopic.find_or_create(@first_topic_hex_string)

      assert {:ok,
              %{
                addresses: [
                  %Address{
                    hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<81, 92, 9, 197, 187, 161, 237, 86, 107, 2, 165, 176, 89, 158, 197, 213, 208, 174, 231, 61>>
                    },
                    inserted_at: %{},
                    updated_at: %{}
                  },
                  %Address{
                    hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<139, 243, 141, 71, 100, 146, 144, 100, 242, 212, 211, 165, 101, 32, 167, 106, 179, 223, 65,
                          91>>
                    },
                    inserted_at: %{},
                    updated_at: %{}
                  },
                  %Address{
                    hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<232, 221, 197, 199, 162, 210, 240, 215, 169, 121, 132, 89, 192, 16, 79, 223, 94, 152, 122,
                          202>>
                    },
                    inserted_at: %{},
                    updated_at: %{}
                  }
                ],
                blocks: [
                  %Block{
                    consensus: true,
                    difficulty: ^difficulty,
                    gas_limit: ^gas_limit,
                    gas_used: ^gas_used,
                    hash: %Hash{
                      byte_count: 32,
                      bytes:
                        <<246, 180, 184, 200, 141, 243, 235, 210, 82, 236, 71, 99, 40, 51, 77, 192, 38, 207, 102, 96,
                          106, 132, 251, 118, 155, 61, 60, 188, 204, 132, 113, 189>>
                    },
                    miner_hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<232, 221, 197, 199, 162, 210, 240, 215, 169, 121, 132, 89, 192, 16, 79, 223, 94, 152, 122,
                          202>>
                    },
                    nonce: %Explorer.Chain.Hash{
                      byte_count: 8,
                      bytes: <<0, 0, 0, 0, 0, 0, 0, 0>>
                    },
                    number: 37,
                    parent_hash: %Hash{
                      byte_count: 32,
                      bytes:
                        <<195, 123, 186, 215, 5, 121, 69, 209, 191, 18, 140, 31, 240, 9, 251, 26, 214, 50, 17, 11, 246,
                          160, 0, 170, 192, 37, 168, 15, 119, 102, 182, 110>>
                    },
                    size: 719,
                    timestamp: %DateTime{
                      year: 2017,
                      month: 12,
                      day: 15,
                      hour: 21,
                      minute: 6,
                      second: 30,
                      microsecond: {0, 6},
                      std_offset: 0,
                      utc_offset: 0,
                      time_zone: "Etc/UTC",
                      zone_abbr: "UTC"
                    },
                    total_difficulty: ^total_difficulty,
                    inserted_at: %{},
                    updated_at: %{}
                  }
                ],
                internal_transactions: [
                  %InternalTransaction{
                    call_type_enum: :call,
                    created_contract_code: nil,
                    error: nil,
                    gas: ^gas_int,
                    gas_used: ^gas_used_int,
                    index: 1,
                    init: nil,
                    input: %Data{
                      bytes:
                        <<16, 133, 82, 105, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 134, 45, 103, 203, 7, 115, 238, 63, 140,
                          231, 234, 137, 179, 40, 255, 234, 134, 26, 179, 239>>
                    },
                    output: %Data{bytes: ""},
                    trace_address: nil,
                    type: :call,
                    block_number: 37,
                    transaction_index: 1,
                    created_contract_address_hash: nil,
                    from_address_id: ^from_address_id,
                    to_address_id: ^to_address_id
                  }
                ],
                logs: [
                  %Log{
                    address_id: ^to_address_id,
                    compressed_data: %Data{
                      bytes:
                        <<0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 13, 224, 182, 179,
                          167, 100, 0, 0>>
                    },
                    index: 0,
                    first_topic_id: ^first_topic_id,
                    second_topic: ^second_topic,
                    third_topic: ^third_topic,
                    fourth_topic: nil,
                    block_number: 37,
                    transaction_index: 1,
                    inserted_at: %{},
                    updated_at: %{}
                  }
                ],
                transactions: [
                  %Transaction{
                    block_number: 37,
                    index: 1,
                    hash: %Hash{
                      byte_count: 32,
                      bytes:
                        <<83, 189, 136, 72, 114, 222, 62, 72, 134, 146, 136, 27, 174, 236, 38, 46, 123, 149, 35, 77, 57,
                          101, 36, 140, 57, 254, 153, 47, 255, 212, 51, 229>>
                    }
                  }
                ],
                tokens: [
                  %Token{
                    contract_address_hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<139, 243, 141, 71, 100, 146, 144, 100, 242, 212, 211, 165, 101, 32, 167, 106, 179, 223, 65,
                          91>>
                    },
                    type: "ERC-20",
                    inserted_at: %{},
                    updated_at: %{}
                  }
                ],
                token_transfers: [
                  %TokenTransfer{
                    amount: ^token_transfer_amount,
                    log_index: 0,
                    from_address_hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<232, 221, 197, 199, 162, 210, 240, 215, 169, 121, 132, 89, 192, 16, 79, 223, 94, 152, 122,
                          202>>
                    },
                    to_address_hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<81, 92, 9, 197, 187, 161, 237, 86, 107, 2, 165, 176, 89, 158, 197, 213, 208, 174, 231, 61>>
                    },
                    token_contract_address_hash: %Hash{
                      byte_count: 20,
                      bytes:
                        <<139, 243, 141, 71, 100, 146, 144, 100, 242, 212, 211, 165, 101, 32, 167, 106, 179, 223, 65,
                          91>>
                    },
                    transaction_hash: %Hash{
                      byte_count: 32,
                      bytes:
                        <<83, 189, 136, 72, 114, 222, 62, 72, 134, 146, 136, 27, 174, 236, 38, 46, 123, 149, 35, 77, 57,
                          101, 36, 140, 57, 254, 153, 47, 255, 212, 51, 229>>
                    },
                    inserted_at: %{},
                    updated_at: %{}
                  }
                ]
              }} = Chain.import(@import_data)

      assert Repo.aggregate(MainExportQueue, :count, :hash) == 0
    end

    test "populates main multichain export queue, if the multichain service is enabled" do
      Supervisor.terminate_child(Explorer.Supervisor, ChainId.child_id())
      Supervisor.restart_child(Explorer.Supervisor, ChainId.child_id())
      multichain_configuration = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch, multichain_configuration)
      end)

      bypass = Bypass.open()

      Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch,
        service_url: "http://localhost:#{bypass.port}",
        addresses_chunk_size: 7_000
      )

      TestHelper.get_chain_id_mock()
      Chain.import(@import_data)

      # 3 addresses + 1 block + 1 transaction
      assert Repo.aggregate(MainExportQueue, :count, :hash) == 5
    end

    test "populates main multichain export queue with proxy contract implementations (verified and not verified)" do
      Supervisor.terminate_child(Explorer.Supervisor, ChainId.child_id())
      Supervisor.restart_child(Explorer.Supervisor, ChainId.child_id())
      multichain_configuration = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch, multichain_configuration)
      end)

      bypass = Bypass.open()

      Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch,
        service_url: "http://localhost:#{bypass.port}",
        addresses_chunk_size: 7_000
      )

      proxy_hash = "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca"
      implementation_1 = insert(:address)
      implementation_2 = insert(:address)

      insert(:proxy_implementation,
        proxy_address_hash: proxy_hash,
        proxy_type: "eip1167",
        address_hashes: [implementation_1.hash, implementation_2.hash],
        names: ["Test1", "Test2"]
      )

      insert(:smart_contract, address_hash: implementation_1.hash, name: "TestContract1", contract_code_md5: "123")

      TestHelper.get_chain_id_mock()
      Chain.import(@import_data)

      # 3 addresses + 2 implementations + 1 block + 1 transaction
      assert Repo.aggregate(MainExportQueue, :count, :hash) == 7
    end

    test "doesn't populate main multichain export queue from on_demand fetcher, if the address is inactive on the chain" do
      Supervisor.terminate_child(Explorer.Supervisor, ChainId.child_id())
      Supervisor.restart_child(Explorer.Supervisor, ChainId.child_id())
      multichain_configuration = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch, multichain_configuration)
      end)

      bypass = Bypass.open()

      Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch,
        service_url: "http://localhost:#{bypass.port}",
        addresses_chunk_size: 7_000
      )

      import_data_1 = %{
        addresses: %{
          params: [
            %{
              hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
              transactions_count: 0,
              token_transfers_count: 0,
              fetched_coin_balance: nil
            }
          ]
        },
        broadcast: :on_demand
      }

      TestHelper.get_chain_id_mock()
      Chain.import(import_data_1)

      # non-active address isn't imported from on-demand fetcher
      assert Repo.aggregate(MainExportQueue, :count, :hash) == 0

      import_data_2 = %{
        addresses: %{
          params: [
            %{
              hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987acb",
              transactions_count: 0,
              token_transfers_count: 0,
              fetched_coin_balance: nil
            }
          ]
        }
      }

      Chain.import(import_data_2)

      # "non-active" address is imported from regular fetcher
      assert Repo.aggregate(MainExportQueue, :count, :hash) == 1

      import_data_3 = %{
        addresses: %{
          params: [
            %{
              hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987acd",
              transactions_count: 0,
              token_transfers_count: 0,
              fetched_coin_balance: %Wei{value: Decimal.new(10)}
            }
          ]
        },
        broadcast: :on_demand
      }

      Chain.import(import_data_3)

      # address with a non-zero balance is imported from on-demand fetcher
      assert Repo.aggregate(MainExportQueue, :count, :hash) == 2

      import_data_4 = %{
        addresses: %{
          params: [
            %{
              hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987ace",
              transactions_count: 1,
              token_transfers_count: 0,
              fetched_coin_balance: %Wei{value: Decimal.new(0)}
            }
          ]
        },
        broadcast: :on_demand
      }

      Chain.import(import_data_4)

      # address with non-zero transactions counter is imported from on-demand fetcher
      assert Repo.aggregate(MainExportQueue, :count, :hash) == 3

      import_data_5 = %{
        addresses: %{
          params: [
            %{
              hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987acc",
              transactions_count: 1,
              token_transfers_count: nil,
              fetched_coin_balance: nil
            }
          ]
        },
        broadcast: :on_demand
      }

      Chain.import(import_data_5)

      # address with non-zero token transfers counter is imported from on-demand fetcher
      assert Repo.aggregate(MainExportQueue, :count, :hash) == 4
    end

    test "populates balances multichain export queue and updates it, if the multichain service is enabled" do
      Supervisor.terminate_child(Explorer.Supervisor, ChainId.child_id())
      Supervisor.restart_child(Explorer.Supervisor, ChainId.child_id())
      multichain_configuration = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch, multichain_configuration)
      end)

      bypass = Bypass.open()

      Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch,
        service_url: "http://localhost:#{bypass.port}",
        addresses_chunk_size: 7_000
      )

      import_data_1 = %{
        address_current_token_balances: %{
          params: [
            %{
              address_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
              token_contract_address_hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
              block_number: "37",
              value: 200,
              value_fetched_at: DateTime.utc_now(),
              token_type: "ERC-20",
              token_id: nil
            }
          ]
        }
      }

      TestHelper.get_chain_id_mock()
      Chain.import(import_data_1)

      # 1 token balance
      assert Repo.aggregate(BalancesExportQueue, :count, :id) == 1

      [token_balance_export_item] = Repo.all(BalancesExportQueue)
      assert token_balance_export_item.value == %Explorer.Chain.Wei{value: Decimal.new(200)}

      import_data_2 = %{
        address_current_token_balances: %{
          params: [
            %{
              address_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
              token_contract_address_hash: "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
              block_number: "40",
              value: 500,
              value_fetched_at: DateTime.utc_now(),
              token_type: "ERC-20",
              token_id: nil
            }
          ]
        }
      }

      Chain.import(import_data_2)

      # 1 token balance
      assert Repo.aggregate(BalancesExportQueue, :count, :id) == 1

      [token_balance_export_item] = Repo.all(BalancesExportQueue)
      # token balance value has been updated
      assert token_balance_export_item.value == %Explorer.Chain.Wei{value: Decimal.new(500)}
    end

    test "populates balances multichain export queue only with coin balances supplied by the import, if the multichain service is enabled" do
      Supervisor.terminate_child(Explorer.Supervisor, ChainId.child_id())
      Supervisor.restart_child(Explorer.Supervisor, ChainId.child_id())
      multichain_configuration = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.MultichainSearch, multichain_configuration)
      end)

      bypass = Bypass.open()

      Application.put_env(
        :explorer,
        Explorer.MicroserviceInterfaces.MultichainSearch,
        Keyword.merge(multichain_configuration || [],
          service_url: "http://localhost:#{bypass.port}",
          addresses_chunk_size: 7_000
        )
      )

      %Address{hash: address_hash} =
        insert(:address, fetched_coin_balance: Decimal.new(100), fetched_coin_balance_block_number: 10)

      address_hash_string = to_string(address_hash)

      TestHelper.get_chain_id_mock()

      # An import that only touches the address (as internal transactions or token transfers
      # imports do) leaves its balance unchanged and must not re-enqueue it
      {:ok, %{addresses: [%Address{hash: ^address_hash}]}} =
        Chain.import(%{
          addresses: %{params: [%{hash: address_hash_string, fetched_coin_balance_block_number: 11}]}
        })

      assert Repo.aggregate(BalancesExportQueue, :count, :id) == 0

      # An import that supplies the current balance is exported with the stored value
      {:ok, %{addresses: [%Address{hash: ^address_hash}]}} =
        Chain.import(%{
          addresses: %{
            params: [
              %{hash: address_hash_string, fetched_coin_balance: 250, fetched_coin_balance_block_number: 12}
            ]
          }
        })

      assert [%BalancesExportQueue{address_hash: ^address_hash, value: %Wei{value: value}}] =
               Repo.all(BalancesExportQueue)

      assert Decimal.equal?(value, 250)
    end
  end

  describe "list_blocks/2" do
    test "without blocks" do
      assert [] = Chain.list_blocks()
    end

    test "with blocks" do
      %Block{hash: hash} = insert(:block)

      assert [%Block{hash: ^hash}] = Chain.list_blocks()
    end

    test "with blocks can be paginated" do
      second_page_block_ids =
        50
        |> insert_list(:block)
        |> Enum.map(& &1.number)

      block = insert(:block)

      assert second_page_block_ids ==
               [paging_options: %PagingOptions{key: {block.number}, page_size: 50}]
               |> Chain.list_blocks()
               |> Enum.map(& &1.number)
               |> Enum.reverse()
    end
  end

  describe "number_to_block/1" do
    test "without block" do
      assert {:error, :not_found} = Chain.number_to_block(-1)
    end

    test "with block" do
      %Block{number: number} = insert(:block)

      assert {:ok, %Block{number: ^number}} = Chain.number_to_block(number)
    end
  end

  describe "transaction_estimated_count/1" do
    setup do
      Supervisor.terminate_child(Explorer.Supervisor, Explorer.Chain.Cache.Counters.TransactionsCount.child_id())
      Supervisor.restart_child(Explorer.Supervisor, Explorer.Chain.Cache.Counters.TransactionsCount.child_id())
      :ok
    end

    test "returns integer" do
      assert is_integer(TransactionsCount.get())
    end
  end

  describe "transaction_to_logs/3" do
    test "without logs" do
      transaction = insert(:transaction)

      assert [] = Chain.transaction_to_logs(transaction.hash)
    end

    test "with logs" do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      %Log{transaction_hash: transaction_hash, index: index} =
        insert(:log, transaction: transaction, block: transaction.block, block_number: transaction.block_number)

      assert [%Log{transaction_hash: ^transaction_hash, index: ^index}] = Chain.transaction_to_logs(transaction.hash)
    end

    test "skips logs at the position kept by a transaction of a block that lost consensus" do
      non_consensus_block = insert(:block)

      non_consensus_transaction =
        :transaction
        |> insert()
        |> with_block(non_consensus_block, index: 0, block_consensus: false)

      non_consensus_block |> change(consensus: false) |> Repo.update!()

      transaction =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: non_consensus_block.number), index: 0)

      %Log{index: index} =
        insert(:log, transaction: transaction, block: transaction.block, block_number: transaction.block_number)

      assert [] = Chain.transaction_to_logs(non_consensus_transaction.hash)
      assert [%Log{index: ^index}] = Chain.transaction_to_logs(transaction.hash)
    end

    test "skips logs of a block with not processed logs" do
      transaction = :transaction |> insert() |> with_block()
      insert(:log, transaction: transaction, block: transaction.block, block_number: transaction.block_number)

      DeferredImportQueue.enqueue(Repo, :logs, [transaction.block_number], Import.timestamps())

      assert [] = Chain.transaction_to_logs(transaction.hash)
    end

    test "with logs can be paginated" do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      log =
        insert(:log,
          transaction: transaction,
          index: 1,
          block: transaction.block,
          block_number: transaction.block_number
        )

      second_page_indexes =
        2..51
        |> Enum.map(fn index ->
          insert(:log,
            transaction: transaction,
            index: index,
            block: transaction.block,
            block_number: transaction.block_number
          )
        end)
        |> Enum.map(& &1.index)

      assert second_page_indexes ==
               transaction.hash
               |> Chain.transaction_to_logs(paging_options: %PagingOptions{key: {log.index}, page_size: 50})
               |> Enum.map(& &1.index)
    end
  end

  describe "transactions_to_logs/2" do
    test "returns the same logs as transaction_to_logs/2 for each transaction" do
      transaction = :transaction |> insert() |> with_block()
      other_transaction = :transaction |> insert() |> with_block()
      transaction_without_logs = :transaction |> insert() |> with_block()

      for index <- Enum.reverse(0..50) do
        insert(:log,
          transaction: transaction,
          index: index,
          block: transaction.block,
          block_number: transaction.block_number
        )
      end

      insert(:log,
        transaction: other_transaction,
        index: 0,
        block: other_transaction.block,
        block_number: other_transaction.block_number
      )

      transactions = Repo.preload([transaction, other_transaction, transaction_without_logs], :block)
      logs = Chain.transactions_to_logs(transactions, address_preloads: [:names])

      assert Enum.map(logs[transaction.hash], & &1.index) == Enum.to_list(0..49)

      # the logs get the given transactions and their blocks instead of loading them again
      for transaction <- Enum.take(transactions, 2) do
        assert logs[transaction.hash] ==
                 transaction.hash
                 |> Chain.transaction_to_logs(address_preloads: [:names])
                 |> Enum.map(&%{&1 | transaction: transaction, block: transaction.block})
      end

      refute Map.has_key?(logs, transaction_without_logs.hash)
    end

    test "applies the limit to each log index range of a transaction" do
      transaction = :transaction |> insert() |> with_block() |> Repo.preload(:block)

      for index <- 0..70 do
        insert(:log,
          transaction: transaction,
          index: index,
          block: transaction.block,
          block_number: transaction.block_number
        )
      end

      logs = Chain.transactions_to_logs([transaction, transaction], log_index_ranges: [0..59, 65..66])

      assert Enum.to_list(0..49) ++ [65, 66] == Enum.map(logs[transaction.hash], & &1.index)
    end

    test "returns the logs of each transaction when a reorg has moved the transactions" do
      block = insert(:block)
      transactions = for _ <- 1..2, do: :transaction |> insert() |> with_block(block)

      for transaction <- with_reorg(transactions) do
        insert(:log,
          transaction: transaction,
          index: transaction.index,
          block: transaction.block,
          block_number: transaction.block_number
        )
      end

      logs = Chain.transactions_to_logs(transactions, [])

      assert Enum.map(transactions, &{&1.hash, [&1.index + 1]}) ==
               Enum.map(transactions, &{&1.hash, Enum.map(logs[&1.hash] || [], fn log -> log.index end)})
    end

    test "skips logs of a block with not processed logs" do
      [transaction, deferred_transaction] =
        transactions =
        for _ <- 1..2 do
          transaction = :transaction |> insert() |> with_block() |> Repo.preload(:block)

          insert(:log,
            transaction: transaction,
            index: 0,
            block: transaction.block,
            block_number: transaction.block_number
          )

          transaction
        end

      DeferredImportQueue.enqueue(Repo, :logs, [deferred_transaction.block_number], Import.timestamps())

      for options <- [[], [log_index_ranges: [0..0, 0..0]]] do
        assert [transaction.hash] == transactions |> Chain.transactions_to_logs(options) |> Map.keys()
      end
    end

    test "returns an empty map without transactions" do
      assert Chain.transactions_to_logs([], []) == %{}
    end
  end

  describe "transactions_to_token_transfers/2" do
    test "returns the same token transfers as transaction_to_token_transfers/2 for each transaction" do
      transaction = :transaction |> insert() |> with_block()
      other_transaction = :transaction |> insert() |> with_block()

      for log_index <- Enum.reverse(0..50) do
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: log_index
        )
      end

      insert(:token_transfer,
        transaction: other_transaction,
        block: other_transaction.block,
        block_number: other_transaction.block_number,
        log_index: 0
      )

      options = [necessity_by_association: %{[from_address: :names] => :optional, :to_address => :optional}]
      token_transfers = Chain.transactions_to_token_transfers([transaction.hash, other_transaction.hash], options)

      assert Enum.map(token_transfers[transaction.hash], & &1.log_index) == Enum.to_list(0..49)
      assert token_transfers[transaction.hash] == Chain.transaction_to_token_transfers(transaction.hash, options)

      assert token_transfers[other_transaction.hash] ==
               Chain.transaction_to_token_transfers(other_transaction.hash, options)
    end

    test "returns the first token transfers from or to the given address up to the limit" do
      transaction = :transaction |> insert() |> with_block()
      address = insert(:address)

      for {log_index, attrs} <- [
            {0, []},
            {1, [from_address: address]},
            {2, [to_address: address]},
            {3, [to_address: address]}
          ] do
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

      token_transfers = Chain.transactions_to_token_transfers([transaction.hash], address_hash: address.hash, limit: 2)

      assert Enum.map(token_transfers[transaction.hash], & &1.log_index) == [1, 2]
    end

    test "applies the limit to each log index range of a transaction" do
      transaction = :transaction |> insert() |> with_block()

      for log_index <- 0..5 do
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: log_index
        )
      end

      token_transfers =
        Chain.transactions_to_token_transfers([transaction.hash, transaction.hash],
          log_index_ranges: [0..2, 4..5],
          limit: 2
        )

      assert [0, 1, 4, 5] == Enum.map(token_transfers[transaction.hash], & &1.log_index)
    end

    test "hides the token transfers of scam tokens" do
      initial_hide_scam_addresses = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, initial_hide_scam_addresses) end)

      transaction = :transaction |> insert() |> with_block()

      [scam_token_transfer, token_transfer] =
        for log_index <- 0..1 do
          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            log_index: log_index
          )
        end

      insert(:scam_badge_to_address, address_hash: scam_token_transfer.token_contract_address_hash)

      assert %{log_index: 1, token: %Token{} = token} =
               [transaction.hash]
               |> Chain.transactions_to_token_transfers([])
               |> Map.fetch!(transaction.hash)
               |> then(fn [token_transfer] -> token_transfer end)

      assert token.contract_address_hash == token_transfer.token_contract_address_hash

      assert [%{log_index: 0}, %{log_index: 1}] =
               Chain.transactions_to_token_transfers([transaction.hash], show_scam_tokens?: true)[transaction.hash]
    end

    test "returns no token transfers of a transaction that lost consensus" do
      transaction = :transaction |> insert() |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      assert %{} != Chain.transactions_to_token_transfers([transaction.hash], [])

      # the block import leaves the hash of the lost block
      transaction |> Ecto.Changeset.change(block_consensus: false) |> Repo.update!()

      assert %{} == Chain.transactions_to_token_transfers([transaction.hash], [])
    end

    test "returns an empty map without transactions" do
      assert Chain.transactions_to_token_transfers([], []) == %{}
    end
  end

  describe "transaction_to_token_transfers/2" do
    test "without token transfers" do
      transaction = insert(:transaction)

      assert [] = Chain.transaction_to_token_transfers(transaction.hash)
    end

    test "with token transfers" do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      %TokenTransfer{transaction_hash: transaction_hash, log_index: log_index} =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        )

      assert [%TokenTransfer{transaction_hash: ^transaction_hash, log_index: ^log_index}] =
               Chain.transaction_to_token_transfers(transaction.hash)
    end

    test "token transfers necessity_by_association loads associations" do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      assert [%TokenTransfer{token: %Token{}, transaction: %Transaction{}}] =
               Chain.transaction_to_token_transfers(
                 transaction.hash,
                 necessity_by_association: %{
                   token: :optional,
                   transaction: :optional
                 }
               )

      assert [
               %TokenTransfer{
                 token: %Token{},
                 transaction: %Ecto.Association.NotLoaded{}
               }
             ] = Chain.transaction_to_token_transfers(transaction.hash)
    end

    test "token transfers ordered by ASC log_index" do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_transfer_0 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 0
        )

      token_transfer_4 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 4
        )

      token_transfer_2 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 2
        )

      token_transfer_1 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 1
        )

      token_transfer_3 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 3
        )

      token_transfers_sorted =
        [token_transfer_0, token_transfer_1, token_transfer_2, token_transfer_3, token_transfer_4]
        |> Enum.map(&{&1.transaction_hash, &1.log_index})

      token_transfers_unsorted =
        [token_transfer_1, token_transfer_0, token_transfer_2, token_transfer_3, token_transfer_4]
        |> Enum.map(&{&1.transaction_hash, &1.log_index})

      assert token_transfers_sorted ==
               transaction.hash
               |> Chain.transaction_to_token_transfers(
                 necessity_by_association: %{
                   token: :optional,
                   transaction: :optional
                 }
               )
               |> Enum.map(&{&1.transaction_hash, &1.log_index})

      assert token_transfers_unsorted !=
               transaction.hash
               |> Chain.transaction_to_token_transfers(
                 necessity_by_association: %{
                   token: :optional,
                   transaction: :optional
                 }
               )
               |> Enum.map(&{&1.transaction_hash, &1.log_index})
    end

    test "token transfers can be paginated" do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_transfer_0 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 0
        )

      token_transfer_4 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 4
        )

      token_transfer_2 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 2
        )

      token_transfer_1 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 1
        )

      token_transfer_3 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 3
        )

      token_transfer_6 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          log_index: 6
        )

      token_transfers_first_page =
        [token_transfer_0, token_transfer_1, token_transfer_2] |> Enum.map(&{&1.transaction_hash, &1.log_index})

      token_transfers_second_page =
        [token_transfer_2, token_transfer_3, token_transfer_4] |> Enum.map(&{&1.transaction_hash, &1.log_index})

      token_transfers_third_page =
        [token_transfer_4, token_transfer_6] |> Enum.map(&{&1.transaction_hash, &1.log_index})

      assert token_transfers_first_page ==
               transaction.hash
               |> Chain.transaction_to_token_transfers(
                 necessity_by_association: %{
                   token: :optional,
                   transaction: :optional
                 },
                 paging_options: %PagingOptions{
                   page_size: 3
                 }
               )
               |> Enum.map(&{&1.transaction_hash, &1.log_index})

      assert token_transfers_second_page ==
               transaction.hash
               |> Chain.transaction_to_token_transfers(
                 necessity_by_association: %{
                   token: :optional,
                   transaction: :optional
                 },
                 paging_options: %PagingOptions{
                   key: {transaction.block_number, 1},
                   page_size: 3
                 }
               )
               |> Enum.map(&{&1.transaction_hash, &1.log_index})

      assert token_transfers_third_page ==
               transaction.hash
               |> Chain.transaction_to_token_transfers(
                 necessity_by_association: %{
                   token: :optional,
                   transaction: :optional
                 },
                 paging_options: %PagingOptions{
                   key: {transaction.block_number, 3},
                   page_size: 3
                 }
               )
               |> Enum.map(&{&1.transaction_hash, &1.log_index})
    end
  end

  describe "value/2" do
    test "with InternalTransaction.t with :wei" do
      assert Chain.value(%InternalTransaction{value: %Wei{value: Decimal.new(1)}}, :wei) == Decimal.new(1)
    end

    test "with InternalTransaction.t with :gwei" do
      assert Chain.value(%InternalTransaction{value: %Wei{value: Decimal.new(1)}}, :gwei) == Decimal.new("1e-9")

      assert Chain.value(%InternalTransaction{value: %Wei{value: Decimal.new("1e9")}}, :gwei) == Decimal.new(1)
    end

    test "with InternalTransaction.t with :ether" do
      assert Chain.value(%InternalTransaction{value: %Wei{value: Decimal.new(1)}}, :ether) == Decimal.new("1e-18")

      assert Chain.value(%InternalTransaction{value: %Wei{value: Decimal.new("1e18")}}, :ether) == Decimal.new(1)
    end

    test "with Transaction.t with :wei" do
      assert Chain.value(%Transaction{value: %Wei{value: Decimal.new(1)}}, :wei) == Decimal.new(1)
    end

    test "with Transaction.t with :gwei" do
      assert Chain.value(%Transaction{value: %Wei{value: Decimal.new(1)}}, :gwei) == Decimal.new("1e-9")
      assert Chain.value(%Transaction{value: %Wei{value: Decimal.new("1e9")}}, :gwei) == Decimal.new(1)
    end

    test "with Transaction.t with :ether" do
      assert Chain.value(%Transaction{value: %Wei{value: Decimal.new(1)}}, :ether) == Decimal.new("1e-18")
      assert Chain.value(%Transaction{value: %Wei{value: Decimal.new("1e18")}}, :ether) == Decimal.new(1)
    end
  end

  describe "missing_block_number_ranges/1" do
    # 0000
    test "0..0 without blocks" do
      assert Chain.missing_block_number_ranges(0..0) == [0..0]
    end

    # 0001
    test "0..0 with block 3" do
      insert(:block, number: 3)

      assert Chain.missing_block_number_ranges(0..0) == [0..0]
    end

    # 0010
    test "0..0 with block 2" do
      insert(:block, number: 2)

      assert Chain.missing_block_number_ranges(0..0) == [0..0]
    end

    # 0011
    test "0..0 with blocks 2,3" do
      Enum.each([2, 3], &insert(:block, number: &1))

      assert Chain.missing_block_number_ranges(0..0) == [0..0]
    end

    # 0100
    test "0..0 with block 1" do
      insert(:block, number: 1)

      assert Chain.missing_block_number_ranges(0..0) == [0..0]
    end

    # 0101
    test "0..0 with blocks 1,3" do
      Enum.each([1, 3], fn num ->
        insert(:block, number: num)
        Process.sleep(200)
      end)

      assert Chain.missing_block_number_ranges(0..0) == [0..0]
    end

    # 0111
    test "0..0 with blocks 1..3" do
      Enum.each(1..3, fn num ->
        insert(:block, number: num)
        Process.sleep(200)
      end)

      assert Chain.missing_block_number_ranges(0..0) == [0..0]
    end

    # 1000
    test "0..0 with block 0" do
      insert(:block, number: 0)

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    # 1001
    test "0..0 with blocks 0,3" do
      Enum.each([0, 3], &insert(:block, number: &1))

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    # 1010
    test "0..0 with blocks 0,2" do
      Enum.each([0, 2], &insert(:block, number: &1))

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    # 1011
    test "0..0 with blocks 0,2,3" do
      Enum.each([0, 2, 3], &insert(:block, number: &1))

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    # 1100
    test "0..0 with blocks 0..1" do
      Enum.each(0..1, &insert(:block, number: &1))

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    # 1101
    test "0..0 with blocks 0,1,3" do
      Enum.each([0, 1, 3], fn num ->
        insert(:block, number: num)
        Process.sleep(200)
      end)

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    # 1110
    test "0..0 with blocks 0..2" do
      Enum.each(0..2, &insert(:block, number: &1))

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    # 1111
    test "0..0 with blocks 0..3" do
      Enum.each(0..2, fn num ->
        insert(:block, number: num)
        Process.sleep(200)
      end)

      assert Chain.missing_block_number_ranges(0..0) == []
    end

    test "0..2 with block 1" do
      insert(:block, number: 1)

      assert Chain.missing_block_number_ranges(0..2) == [0..0, 2..2]
    end
  end

  describe "smart_contract_bytecode/1" do
    test "fetches the smart contract bytecode" do
      smart_contract_bytecode =
        "0x608060405234801561001057600080fd5b5060df8061001f6000396000f3006080604052600436106049576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff16806360fe47b114604e5780636d4ce63c146078575b600080fd5b348015605957600080fd5b5060766004803603810190808035906020019092919050505060a0565b005b348015608357600080fd5b50608a60aa565b6040518082815260200191505060405180910390f35b8060008190555050565b600080549050905600a165627a7a7230582040d82a7379b1ee1632ad4d8a239954fd940277b25628ead95259a85c5eddb2120029"

      created_contract_address = insert(:address, contract_code: smart_contract_bytecode)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(
        :internal_transaction_create,
        transaction: transaction,
        index: 0,
        created_contract_address: created_contract_address,
        created_contract_code: smart_contract_bytecode,
        block_number: transaction.block_number,
        transaction_index: transaction.index
      )

      assert Chain.smart_contract_bytecode(created_contract_address.hash) == smart_contract_bytecode
    end
  end

  describe "supply" do
    defmodule TestSupply do
      use Explorer.Chain.Supply

      def total, do: 252_460_800

      def circulating, do: 200_000_000
    end

    setup do
      initial_supply_module = Application.get_env(:explorer, :supply)
      Application.put_env(:explorer, :supply, TestSupply)

      on_exit(fn ->
        if initial_supply_module do
          Application.put_env(:explorer, :supply, initial_supply_module)
        else
          Application.delete_env(:explorer, :supply)
        end
      end)
    end

    test "total_supply/0 returns the total of the configured supply module" do
      assert Chain.total_supply() == 252_460_800
    end

    test "circulating_supply/0 returns the circulating supply of the configured supply module" do
      assert Chain.circulating_supply() == 200_000_000
    end
  end

  describe "token_from_address_hash/1" do
    test "with valid hash" do
      token = insert(:token)
      assert {:ok, result} = Chain.token_from_address_hash(token.contract_address.hash)
      assert result.contract_address_hash == token.contract_address_hash
    end

    test "with hash that doesn't exist" do
      token = build(:token)
      assert {:error, :not_found} = Chain.token_from_address_hash(token.contract_address.hash)
    end

    test "with contract_address' smart_contract preloaded" do
      smart_contract = build(:smart_contract)
      address = insert(:address, smart_contract: smart_contract)
      token = insert(:token, contract_address: address)
      options = [necessity_by_association: %{[contract_address: :smart_contract] => :optional}]

      assert {:ok, result} = Chain.token_from_address_hash(token.contract_address_hash, options)

      assert address.smart_contract.address_hash == result.contract_address.smart_contract.address_hash
      assert address.smart_contract.contract_code_md5 == result.contract_address.smart_contract.contract_code_md5
      assert address.smart_contract.abi == result.contract_address.smart_contract.abi
      assert address.smart_contract.contract_source_code == result.contract_address.smart_contract.contract_source_code
      assert address.smart_contract.name == result.contract_address.smart_contract.name
    end
  end

  test "stream_uncataloged_token_contract_address_hashes/2 reduces with given reducer and accumulator" do
    insert(:token, cataloged: true)
    %Token{contract_address_hash: uncatalog_address} = insert(:token, cataloged: false)
    assert Chain.stream_uncataloged_token_contract_address_hashes([], &[&1 | &2]) == {:ok, [uncatalog_address]}
  end

  describe "transaction_has_token_transfers?/1" do
    test "returns true if transaction has token transfers" do
      transaction = insert(:transaction)
      insert(:token_transfer, transaction: transaction)

      assert Chain.transaction_has_token_transfers?(transaction.hash) == true
    end

    test "returns false if transaction has no token transfers" do
      transaction = insert(:transaction)

      assert Chain.transaction_has_token_transfers?(transaction.hash) == false
    end
  end

  describe "fetch_last_token_balances/1" do
    test "returns the token balances given the address hash" do
      address = insert(:address)
      current_token_balance = insert(:address_current_token_balance, address: address)
      insert(:address_current_token_balance, address: build(:address))

      token_balances =
        address.hash
        |> Chain.fetch_last_token_balances()
        |> Enum.map(fn token_balance -> token_balance.address_hash end)

      assert token_balances == [current_token_balance.address_hash]
    end
  end

  describe "balance_in_fiat/1" do
    test "prices an ERC-8056 balance by its displayed amount, not its raw one" do
      # `fiat_value` quotes the UI amount, which is twice the raw one here
      token =
        build(:token,
          type: "ERC-8056",
          decimals: Decimal.new(0),
          fiat_value: Decimal.new(3),
          ui_multiplier: Decimal.new("2000000000000000000")
        )

      token_balance = %{token: token, value: Decimal.new(5), fiat_value: nil}

      assert Decimal.equal?(Chain.balance_in_fiat(token_balance), Decimal.new(30))
    end

    test "leaves a token without ERC-8056 support priced by its raw balance" do
      token = build(:token, decimals: Decimal.new(0), fiat_value: Decimal.new(3))
      token_balance = %{token: token, value: Decimal.new(5), fiat_value: nil}

      assert Decimal.equal?(Chain.balance_in_fiat(token_balance), Decimal.new(15))
    end
  end

  describe "fetch_token_holders_from_token_hash/3" do
    test "returns the token holders" do
      %Token{contract_address_hash: contract_address_hash} = insert(:token)
      address_a = insert(:address)
      address_b = insert(:address)

      insert(
        :address_current_token_balance,
        address: address_a,
        token_contract_address_hash: contract_address_hash,
        value: 5000
      )

      insert(
        :address_current_token_balance,
        address: address_b,
        block_number: 1001,
        token_contract_address_hash: contract_address_hash,
        value: 4000
      )

      token_holders_count =
        contract_address_hash
        |> Chain.fetch_token_holders_from_token_hash([])
        |> Enum.count()

      assert token_holders_count == 2
    end
  end

  describe "address_to_transactions_with_token_transfers/2" do
    test "paginates transactions by the block number" do
      address = insert(:address)
      token = insert(:token)

      first_page =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: 1000))

      second_page =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: 999))

      insert(
        :token_transfer,
        to_address: address,
        transaction: first_page,
        token_contract_address: token.contract_address
      )

      insert(
        :token_transfer,
        to_address: address,
        transaction: second_page,
        token_contract_address: token.contract_address
      )

      paging_options = %PagingOptions{
        key: {first_page.block_number, first_page.index},
        page_size: 2
      }

      result =
        address.hash
        |> Chain.address_to_transactions_with_token_transfers(token.contract_address_hash,
          paging_options: paging_options
        )
        |> Enum.map(& &1.hash)

      assert result == [second_page.hash]
    end

    test "doesn't duplicate the transaction when there are multiple transfers for it" do
      address = insert(:address)
      token = insert(:token)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(
        :token_transfer,
        amount: 2,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction
      )

      insert(
        :token_transfer,
        amount: 1,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction
      )

      result =
        address.hash
        |> Chain.address_to_transactions_with_token_transfers(token.contract_address_hash)
        |> Enum.map(& &1.hash)

      assert result == [transaction.hash]
    end

    test "correct ordering for token transfers (ASC log_index)" do
      address = insert(:address)
      token = insert(:token)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(
        :token_transfer,
        amount: 2,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction,
        log_index: 2
      )

      insert(
        :token_transfer,
        amount: 1,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction,
        log_index: 0
      )

      insert(
        :token_transfer,
        amount: 1,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction,
        log_index: 1
      )

      assert [result] = Chain.address_to_transactions_with_token_transfers(address.hash, token.contract_address_hash)

      assert [{transaction.hash, 0}, {transaction.hash, 1}, {transaction.hash, 2}] ==
               result.token_transfers |> Enum.map(&{&1.transaction_hash, &1.log_index})
    end
  end

  describe "address_to_balances_by_day/1" do
    test "return a list of balances by day" do
      address = insert(:address)
      today = NaiveDateTime.utc_now()
      noon = Timex.set(today, hour: 12)
      block = insert(:block, timestamp: noon, number: 50)
      yesterday = Timex.shift(noon, days: -1)
      block_one_day_ago = insert(:block, timestamp: yesterday, number: 49)
      insert(:fetched_balance, address_hash: address.hash, value: 1000, block_number: block.number)
      insert(:fetched_balance, address_hash: address.hash, value: 2000, block_number: block_one_day_ago.number)
      insert(:fetched_balance_daily, address_hash: address.hash, value: 1000, day: noon)
      insert(:fetched_balance_daily, address_hash: address.hash, value: 2000, day: yesterday)

      balances = Chain.address_to_balances_by_day(address.hash)

      assert balances == [
               %{date: yesterday |> NaiveDateTime.to_date() |> Date.to_string(), value: Decimal.new("2E-15")},
               %{date: today |> NaiveDateTime.to_date() |> Date.to_string(), value: Decimal.new("1E-15")}
             ]
    end

    test "adds todays entry" do
      address = insert(:address)
      today = NaiveDateTime.utc_now()
      noon = Timex.set(today, hour: 12)
      yesterday = Timex.shift(noon, days: -1)
      block_one_day_ago = insert(:block, timestamp: yesterday)
      insert(:fetched_balance, address_hash: address.hash, value: 1000, block_number: block_one_day_ago.number)
      insert(:fetched_balance_daily, address_hash: address.hash, value: 1000, day: yesterday)

      balances = Chain.address_to_balances_by_day(address.hash)

      assert balances == [
               %{date: yesterday |> NaiveDateTime.to_date() |> Date.to_string(), value: Decimal.new("1E-15")},
               %{date: today |> NaiveDateTime.to_date() |> Date.to_string(), value: Decimal.new("1E-15")}
             ]
    end

    # Flaky test
    # test "uses last block value if there a couple of change in the same day" do
    #   address = insert(:address)
    #   today = NaiveDateTime.utc_now()
    #   past = Timex.shift(today, hours: -1)

    #   block_now = insert(:block, timestamp: today, number: 1)
    #   insert(:fetched_balance, address_hash: address.hash, value: 1, block_number: block_now.number)

    #   block_past = insert(:block, timestamp: past, number: 2)
    #   insert(:fetched_balance, address_hash: address.hash, value: 0, block_number: block_past.number)
    #   insert(:fetched_balance_daily, address_hash: address.hash, value: 0, day: today)

    #   [balance] = Chain.address_to_balances_by_day(address.hash)

    #   assert balance.value == Decimal.new(0)
    # end
  end

  describe "transaction_token_transfer_type/1" do
    test "detects erc721 token transfer" do
      from_address_hash = "0x7a30272c902563b712245696f0a81c5a0e45ddc8"
      to_address_hash = "0xb544cead8b660aae9f2e37450f7be2ffbc501793"
      from_address = insert(:address, hash: from_address_hash)
      to_address = insert(:address, hash: to_address_hash)
      block = insert(:block)

      transaction =
        insert(:transaction,
          input:
            "0x23b872dd0000000000000000000000007a30272c902563b712245696f0a81c5a0e45ddc8000000000000000000000000b544cead8b660aae9f2e37450f7be2ffbc5017930000000000000000000000000000000000000000000000000000000000000002",
          value: Decimal.new(0),
          created_contract_address_hash: nil
        )
        |> with_block(block, status: :ok)

      insert(:token_transfer, from_address: from_address, to_address: to_address, transaction: transaction)

      assert :erc721 = Chain.transaction_token_transfer_type(Repo.preload(transaction, token_transfers: :token))
    end

    test "detects erc20 token transfer" do
      from_address_hash = "0x5881fdfE964bE26aC6C8e5153C4ad1c83181C024"
      to_address_hash = "0xE113127804Ae2383f63Fe8cE31B212D5CB85113d"
      from_address = insert(:address, hash: from_address_hash)
      to_address = insert(:address, hash: to_address_hash)
      block = insert(:block)

      transaction =
        insert(:transaction,
          input:
            "0xa9059cbb000000000000000000000000e113127804ae2383f63fe8ce31b212d5cb85113d0000000000000000000000000000000000000000000001b3093f45ba4dc40000",
          value: Decimal.new(0),
          created_contract_address_hash: nil
        )
        |> with_block(block, status: :ok)

      insert(:token_transfer,
        from_address: from_address,
        to_address: to_address,
        transaction: transaction,
        amount: 8_025_000_000_000_000_000_000
      )

      assert :erc20 = Chain.transaction_token_transfer_type(Repo.preload(transaction, token_transfers: :token))
    end
  end

  describe "transaction_to_revert_reason/1" do
    test "returns correct revert_reason from DB" do
      # Error("No credit of that type")
      hex_reason =
        "0x08c379a0000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000164e6f20637265646974206f662074686174207479706500000000000000000000"

      transaction = insert(:transaction, revert_reason: hex_reason)
      assert Chain.transaction_to_revert_reason(transaction) == hex_reason
    end

    test "returns correct revert_reason from the archive node" do
      transaction =
        insert(:transaction,
          gas: 27319,
          gas_price: "0x1b31d2900",
          value: "0x86b3",
          input: %Data{bytes: <<1>>}
        )
        |> with_block(insert(:block, number: 1))

      # Error("No credit of that type")
      hex_reason =
        "0x08c379a0000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000164e6f20637265646974206f662074686174207479706500000000000000000000"

      expect(
        EthereumJSONRPC.Mox,
        :json_rpc,
        fn
          [%{method: "debug_traceTransaction"}], _options ->
            {:ok,
             [
               %{
                 id: 0,
                 result: %{
                   "from" => "0x6a17ca3bbf83764791f4a9f2b4dbbaebbc8b3e0d",
                   "gas" => "0x5208",
                   "gasUsed" => "0x5208",
                   "input" => "0x01",
                   "output" => hex_reason,
                   "to" => "0x7ed1e469fcb3ee19c0366d829e291451be638e59",
                   "type" => "CALL",
                   "value" => "0x86b3"
                 }
               }
             ]}

          [%{method: "trace_replayTransaction"}], _options ->
            {:ok,
             [
               %{
                 id: 0,
                 result: %{
                   "output" => "0x",
                   "stateDiff" => nil,
                   "trace" => [
                     %{
                       "action" => %{
                         "callType" => "call",
                         "from" => "0x6a17ca3bbf83764791f4a9f2b4dbbaebbc8b3e0d",
                         "gas" => "0x5208",
                         "input" => "0x01",
                         "to" => "0x7ed1e469fcb3ee19c0366d829e291451be638e59",
                         "value" => "0x86b3"
                       },
                       "error" => "Reverted",
                       "result" => %{
                         "gasUsed" => "0x5208",
                         "output" => hex_reason
                       },
                       "subtraces" => 0,
                       "traceAddress" => [],
                       "type" => "call"
                     }
                   ],
                   "transactionHash" => "0xdf5574290913659a1ac404ccf2d216c40587f819400a52405b081dda728ac120",
                   "vmTrace" => nil
                 }
               }
             ]}

          %{method: "eth_call"}, _options ->
            {:error,
             %{
               code: 3,
               data: hex_reason,
               message: "execution reverted"
             }}
        end
      )

      init_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, tracer: "call_tracer", debug_trace_timeout: "5s")

      assert Chain.transaction_to_revert_reason(transaction) == hex_reason

      assert Transaction.decoded_revert_reason(transaction, hex_reason) == {
               :ok,
               "08c379a0",
               "Error(string reason)",
               [{"reason", "string", "No credit of that type"}]
             }

      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, init_config)
    end
  end

  # The uncles cache is warmed by the indexer with its own fixed preload list
  # (`:transactions`, `[miner: :names]`, `:rewards`, `:nephews`), which is
  # narrower than what a listing asks for. Serving those elements as they are
  # would answer a request with associations left unloaded.
  describe "list_blocks/1 served from a warm uncles cache" do
    setup do
      Supervisor.terminate_child(Explorer.Supervisor, Uncles.child_id())
      Supervisor.restart_child(Explorer.Supervisor, Uncles.child_id())

      :ok
    end

    test "loads the requested associations the cache does not preload itself" do
      relations =
        for _ <- 1..3 do
          miner = insert(:address)
          insert(:smart_contract, address_hash: miner.hash)
          uncle = insert(:block, consensus: false, miner: miner)
          insert(:block_second_degree_relation, uncle_hash: uncle.hash, nephew: insert(:block), index: 0)
        end

      Uncles.update_from_second_degree_relations(relations)

      blocks =
        Chain.list_blocks(
          block_type: "Uncle",
          necessity_by_association: %{[miner: [:names, :smart_contract]] => :optional},
          paging_options: %PagingOptions{page_size: 2, key: nil}
        )

      assert length(blocks) == 2

      assert Enum.all?(blocks, fn block ->
               not match?(%Ecto.Association.NotLoaded{}, block.miner.smart_contract) and
                 block.miner.smart_contract.address_hash == block.miner_hash
             end)
    end
  end

  # `join_associations/2` fetches a to-one association through a join and
  # everything else through a preload. A join against a to-many association
  # repeats the parent row once per child, which makes a `limit/2` count joined
  # rows rather than entities, so these cover the shapes where the distinction
  # decides whether a page comes back whole.
  describe "join_associations/2" do
    test "a required to-one association loads its to-many nested preload" do
      address = insert(:address)
      insert(:address_name, address: address, primary: true, name: "first")
      insert(:address_name, address: address, name: "second")

      block = insert(:block)
      transaction = :transaction |> insert(from_address: address) |> with_block(block)

      assert {:ok, loaded} =
               Chain.hash_to_transaction(transaction.hash,
                 necessity_by_association: %{[from_address: :names] => :required}
               )

      assert loaded.hash == transaction.hash
      assert loaded.from_address.hash == address.hash
      assert length(loaded.from_address.names) == 2
    end

    test "a required to-one association returns each entity once and fills a full page" do
      block = insert(:block)

      transactions =
        for _ <- 1..10 do
          address = insert(:address)
          insert(:address_name, address: address, primary: true, name: "first")
          insert(:address_name, address: address, name: "second")
          :transaction |> insert(from_address: address) |> with_block(block)
        end

      loaded =
        Chain.block_to_transactions(block.hash,
          necessity_by_association: %{[from_address: :names] => :required},
          paging_options: %PagingOptions{page_size: 10, key: nil}
        )

      hashes = Enum.map(loaded, & &1.hash)

      assert length(hashes) == 10
      assert hashes == Enum.uniq(hashes)
      assert MapSet.new(hashes) == MapSet.new(Enum.map(transactions, & &1.hash))
      assert Enum.all?(loaded, &(length(&1.from_address.names) == 2))
    end

    test "a required association drops the entities that do not have it" do
      block = insert(:block)
      with_from_address = :transaction |> insert(from_address: insert(:address)) |> with_block(block)

      loaded =
        Chain.block_to_transactions(block.hash,
          necessity_by_association: %{[from_address: :names] => :required},
          paging_options: %PagingOptions{page_size: 10, key: nil}
        )

      assert Enum.map(loaded, & &1.hash) == [with_from_address.hash]
    end

    test "a required to-many association keeps one row per entity" do
      uncle = insert(:block, consensus: false)

      for index <- 0..2 do
        insert(:block_second_degree_relation, uncle_hash: uncle.hash, nephew: insert(:block), index: index)
      end

      loaded =
        Chain.list_blocks(
          block_type: "Uncle",
          necessity_by_association: %{:nephews => :required},
          paging_options: %PagingOptions{page_size: 10, key: nil}
        )

      assert Enum.map(loaded, & &1.hash) == [uncle.hash]
      assert length(hd(loaded).nephews) == 3
    end

    test "an optional to-many association fills a full page" do
      for _ <- 1..12 do
        block = insert(:block)
        for _ <- 1..3, do: :transaction |> insert() |> with_block(block)
      end

      loaded =
        Chain.list_blocks(
          necessity_by_association: %{:transactions => :optional, :rewards => :optional},
          paging_options: %PagingOptions{page_size: 10, key: nil}
        )

      hashes = Enum.map(loaded, & &1.hash)

      assert length(hashes) == 10
      assert hashes == Enum.uniq(hashes)
      assert Enum.all?(loaded, &(length(&1.transactions) == 3))
    end

    test "a has_one through and a primary-key-less schema still load" do
      address = insert(:address)
      insert(:address_name, address: address, primary: true, name: "named")

      token_transfer = insert(:token_transfer, from_address: address)

      [loaded] =
        Chain.address_hash_to_token_transfers_new(address.hash,
          necessity_by_association: %{
            :token => :optional,
            [from_address: [:scam_badge, :names]] => :optional
          }
        )

      assert loaded.transaction_hash == token_transfer.transaction_hash
      assert loaded.token.contract_address_hash == token_transfer.token_contract_address_hash
      assert length(loaded.from_address.names) == 1
      assert loaded.from_address.scam_badge == nil
    end

    test "a required spec carrying its own query still filters" do
      %Transaction{hash: collated_hash} = :transaction |> insert() |> with_block()
      %Transaction{hash: pending_hash} = insert(:transaction)

      spec = [block: from(block in Block, select: struct(block, [:hash, :number]))]

      assert {:ok, %Transaction{hash: ^collated_hash} = loaded} =
               Chain.hash_to_transaction(collated_hash, necessity_by_association: %{spec => :required})

      assert loaded.block.number

      assert {:error, :not_found} =
               Chain.hash_to_transaction(pending_hash, necessity_by_association: %{spec => :required})

      assert {:ok, %Transaction{hash: ^pending_hash}} =
               Chain.hash_to_transaction(pending_hash, necessity_by_association: %{spec => :optional})
    end

    test "a required association the query already binds filters without an alias collision" do
      %Transaction{hash: collated_hash} = :transaction |> insert() |> with_block()
      %Transaction{hash: pending_hash} = insert(:transaction)

      loaded =
        from(transaction in Transaction, left_join: block in assoc(transaction, :block), as: :block)
        |> Chain.join_associations(%{:block => :required})
        |> Repo.all()

      assert Enum.map(loaded, & &1.hash) == [collated_hash]
      refute pending_hash in Enum.map(loaded, & &1.hash)
      assert hd(loaded).block.number
    end

    test "a required through association the query already binds stays on the preload path" do
      transaction = :transaction |> insert() |> with_block()

      token_transfer =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        )

      [loaded] =
        Chain.transaction_to_token_transfers(transaction.hash, necessity_by_association: %{:token => :required})

      assert loaded.log_index == token_transfer.log_index
      assert loaded.token.contract_address_hash == token_transfer.token_contract_address_hash
    end
  end
end
