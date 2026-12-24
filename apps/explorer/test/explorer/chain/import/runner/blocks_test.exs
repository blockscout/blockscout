# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.BlocksTest do
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  import Ecto.Query, only: [from: 2, select: 2, where: 2]

  import Explorer.Chain.Import.RunnerCase, only: [insert_address_with_token_balances: 1, update_holder_count!: 2]

  alias Ecto.Multi
  alias Explorer.Chain.Import.Runner.{Blocks, Transactions}
  alias Explorer.Chain.Import.WriteLock
  alias Explorer.Chain.InternalTransaction.DeleteQueue, as: InternalTransactionDeleteQueue
  alias Explorer.Chain.{Address, Block, SmartContract, Token, TokenTransfer, Transaction, Wei}
  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.{Chain, Repo}
  alias Explorer.Utility.{CountersRefetchBlock, DeferredImportQueue, MissingBlockRange}

  describe "run/1" do
    setup do
      miner = insert(:address)
      block = params_for(:block, consensus: true, miner_hash: miner.hash)

      timestamp = DateTime.utc_now()
      options = %{timestamps: %{inserted_at: timestamp, updated_at: timestamp}}

      %{consensus_block: block, options: options}
    end

    test "derive_transaction_forks replaces hash on conflicting (uncle_hash, index)", %{
      consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number},
      options: options
    } do
      consensus_block = insert(:block, %{hash: block_hash, number: block_number})

      transaction =
        :transaction
        |> insert()
        |> with_block(consensus_block)

      block_params =
        params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: false)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
      changes_list = [block_changes]

      assert Repo.aggregate(from(transaction in Transaction, where: is_nil(transaction.block_number)), :count, :hash) ==
               0

      assert count(Transaction.Fork) == 0

      # re-org consensus_block to uncle

      assert {:ok, %{derive_transaction_forks: [_]}} =
               Multi.new()
               |> Blocks.run(changes_list, options)
               |> Repo.transaction()

      assert Repo.aggregate(where(Block, consensus: false), :count, :number) == 1

      assert Repo.aggregate(from(transaction in Transaction, where: is_nil(transaction.block_number)), :count, :hash) ==
               1

      assert count(Transaction.Fork) == 1

      non_consensus_transaction = Repo.get(Transaction, transaction.hash)
      non_consensus_block = Repo.get(Block, block_hash)

      # Make it consensus again
      new_consensus_block =
        non_consensus_block
        |> Block.changeset(%{consensus: true})
        |> Repo.update!()

      with_block(non_consensus_transaction, new_consensus_block)

      ctid = Repo.one!(from(transaction_fork in Transaction.Fork, select: "ctid"))

      assert Repo.aggregate(from(transaction in Transaction, where: is_nil(transaction.block_number)), :count, :hash) ==
               0

      assert {:ok, %{derive_transaction_forks: []}} =
               Multi.new()
               |> Blocks.run(changes_list, options)
               |> Repo.transaction()

      assert Repo.one!(from(transaction_fork in Transaction.Fork, select: "ctid")) == ctid,
             "Tuple was written even though it is not distinct"
    end

    test "re-import of a block queued for re-fetch subtracts its old content from the address counters", %{
      consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number},
      options: options
    } do
      consensus_block = insert(:block, %{hash: block_hash, number: block_number, refetch_needed: true})

      transaction =
        :transaction
        |> insert()
        |> with_block(consensus_block)

      gas_used = Decimal.to_integer(transaction.gas_used)

      from_address = Repo.get(Address, transaction.from_address_hash)

      from_address
      |> Ecto.Changeset.change(%{
        transactions_count: 5,
        token_transfers_count: 2,
        gas_used: gas_used + 100,
        counters_updated_at: block_number + 10
      })
      |> Repo.update!()

      block_params =
        params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: true)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)

      assert {:ok, %{counters_refetched_block_numbers: [^block_number]}} =
               Multi.new()
               |> Blocks.run([block_changes], options)
               |> Repo.transaction()

      reloaded = Repo.get(Address, transaction.from_address_hash)

      assert reloaded.transactions_count == 4
      assert reloaded.token_transfers_count == 2
      assert reloaded.gas_used == 100
      assert reloaded.counters_updated_at == block_number + 10

      assert Repo.aggregate(CountersRefetchBlock, :count) == 1

      # a second import of the same block applies no further deltas: the
      # re-fetch was already settled into the queue
      assert {:ok, %{counters_refetched_block_numbers: []}} =
               Multi.new()
               |> Blocks.run([block_changes], options)
               |> Repo.transaction()

      assert Repo.get(Address, transaction.from_address_hash).transactions_count == 4
    end

    test "re-import of a block queued for re-fetch along with a block that lost consensus updates both token counters",
         %{consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number}, options: options} do
      # the block at `block_number` loses consensus, and the holder of the token reverts to a non-holder
      %Token{contract_address_hash: holder_token_hash} = insert(:token)

      holder_reverts_to_non_holder(%{
        current: %{block_number: block_number},
        token_contract_address_hash: holder_token_hash
      })

      update_holder_count!(holder_token_hash, 1)
      insert(:block, number: block_number, consensus: true)

      # the next block is re-imported with the same hash, and its token transfer is subtracted from the covered counter
      refetched_block_number = block_number + 1

      refetched_block = insert(:block, number: refetched_block_number, parent_hash: block_hash, refetch_needed: true)

      transaction =
        :transaction
        |> insert()
        |> with_block(refetched_block)

      %TokenTransfer{token_contract_address_hash: transferred_token_hash} =
        insert(:token_transfer, transaction: transaction, block: refetched_block, block_number: refetched_block_number)

      Token
      |> Repo.get!(transferred_token_hash)
      |> Ecto.Changeset.change(%{transfer_count: 5, counters_updated_at: refetched_block_number + 10})
      |> Repo.update!()

      changes_list =
        Enum.map(
          [
            params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: true),
            params_for(:block,
              hash: refetched_block.hash,
              parent_hash: block_hash,
              miner_hash: refetched_block.miner_hash,
              number: refetched_block_number,
              consensus: true
            )
          ],
          fn block_params ->
            %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
            block_changes
          end
        )

      # both steps update `tokens` in the same transaction
      assert {:ok,
              %{
                counters_refetched_block_numbers: [^refetched_block_number],
                blocks_update_token_holder_counts: [%{contract_address_hash: ^holder_token_hash, holder_count: 0}]
              }} =
               Multi.new()
               |> Blocks.run(changes_list, options)
               |> Repo.transaction()

      assert Repo.get!(Token, transferred_token_hash).transfer_count == 4
    end

    test "a reorg below the consolidation watermark resets it to force a full recalculation", %{
      consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number},
      options: options
    } do
      consensus_block = insert(:block, %{hash: block_hash, number: block_number})

      transaction =
        :transaction
        |> insert()
        |> with_block(consensus_block)

      consolidated_address =
        Address
        |> Repo.get(transaction.from_address_hash)
        |> Ecto.Changeset.change(%{counters_updated_at: block_number + 10})
        |> Repo.update!()

      fresh_address =
        Address
        |> Repo.get(transaction.to_address_hash)
        |> Ecto.Changeset.change(%{counters_updated_at: block_number - 1})
        |> Repo.update!()

      block_params =
        params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: false)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)

      assert {:ok, %{counters_corrections: %{reset: reset_bytes}}} =
               Multi.new()
               |> Blocks.run([block_changes], options)
               |> Repo.transaction()

      assert reset_bytes == [consolidated_address.hash.bytes]
      assert is_nil(Repo.get(Address, consolidated_address.hash).counters_updated_at)
      # the forked transaction was above this watermark, so it stays intact
      assert Repo.get(Address, fresh_address.hash).counters_updated_at == block_number - 1
    end

    test "coin balances are deleted and new balances are derived if some blocks lost consensus",
         %{consensus_block: %{number: block_number} = block, options: options} do
      %{hash: address_hash} = address = insert(:address, fetched_coin_balance_block_number: block_number)

      prev_block_number = block_number - 1

      insert(:address_coin_balance, address: address, block_number: block_number)
      %{value: prev_value} = insert(:address_coin_balance, address: address, block_number: prev_block_number)

      assert count(Address.CoinBalance) == 2

      insert(:block, number: block_number, consensus: true)

      assert {:ok,
              %{
                delete_address_coin_balances: [{^address_hash, ^block_number}],
                derive_address_fetched_coin_balances: [
                  %{
                    hash: ^address_hash,
                    fetched_coin_balance: ^prev_value,
                    fetched_coin_balance_block_number: ^prev_block_number
                  }
                ]
              }} = run_block_consensus_change(block, true, options)

      assert %{value: ^prev_value, block_number: ^prev_block_number} = Repo.one(Address.CoinBalance)
    end

    test "derive_address_fetched_coin_balances skips newer unfetched coin balances",
         %{consensus_block: %{number: block_number} = block, options: options} do
      %{hash: address_hash} = address = insert(:address, fetched_coin_balance_block_number: block_number)
      %{hash: address_1_hash} = address_1 = insert(:address, fetched_coin_balance_block_number: block_number)

      insert(:address_coin_balance, address: address, block_number: block_number)
      insert(:address_coin_balance, address: address, block_number: block_number - 1, value: nil)
      %{value: prev_value} = insert(:address_coin_balance, address: address, block_number: block_number - 2)
      insert(:address_coin_balance, address: address, block_number: block_number - 3)

      insert(:address_coin_balance, address: address_1, block_number: block_number)
      %{value: prev_value_1} = insert(:address_coin_balance, address: address_1, block_number: block_number - 1)

      insert(:block, number: block_number, consensus: true)

      prev_block_number = block_number - 2
      prev_block_number_1 = block_number - 1

      assert {:ok, %{derive_address_fetched_coin_balances: derived}} =
               run_block_consensus_change(block, true, options)

      assert [
               %{
                 hash: ^address_hash,
                 fetched_coin_balance: ^prev_value,
                 fetched_coin_balance_block_number: ^prev_block_number
               },
               %{
                 hash: ^address_1_hash,
                 fetched_coin_balance: ^prev_value_1,
                 fetched_coin_balance_block_number: ^prev_block_number_1
               }
             ] = Enum.sort_by(derived, &(&1.hash == address_1_hash))
    end

    test "derive_address_fetched_coin_balances only updates addresses if its fetched_coin_balance_block_number lost consensus",
         %{consensus_block: %{number: block_number} = block, options: options} do
      %{hash: address_hash} = address = insert(:address, fetched_coin_balance_block_number: block_number)
      address_1 = insert(:address, fetched_coin_balance_block_number: block_number + 2)

      prev_block_number = block_number - 1

      insert(:address_coin_balance, address: address, block_number: block_number)
      %{value: prev_value} = insert(:address_coin_balance, address: address, block_number: prev_block_number)

      insert(:address_coin_balance, address: address_1, block_number: block_number + 2)

      insert(:block, number: block_number, consensus: true)

      assert {:ok,
              %{
                delete_address_coin_balances: [{^address_hash, ^block_number}],
                derive_address_fetched_coin_balances: [
                  %{
                    hash: ^address_hash,
                    fetched_coin_balance: ^prev_value,
                    fetched_coin_balance_block_number: ^prev_block_number
                  }
                ]
              }} = run_block_consensus_change(block, true, options)
    end

    test "delete_address_current_token_balances deletes rows with matching block number when consensus is true",
         %{consensus_block: %{number: block_number} = block, options: options} do
      %Address.CurrentTokenBalance{address_hash: address_hash, token_contract_address_hash: token_contract_address_hash} =
        insert(:address_current_token_balance, block_number: block_number)

      assert count(Address.CurrentTokenBalance) == 1

      insert(:block, number: block_number, consensus: true)

      assert {:ok,
              %{
                delete_address_current_token_balances: [
                  %{address_hash: ^address_hash, token_contract_address_hash: ^token_contract_address_hash}
                ]
              }} = run_block_consensus_change(block, true, options)

      assert count(Address.CurrentTokenBalance) == 0
    end

    test "delete_address_current_token_balances does not delete rows with matching block number when consensus is false",
         %{consensus_block: %{number: block_number} = block, options: options} do
      %Address.CurrentTokenBalance{} = insert(:address_current_token_balance, block_number: block_number)

      count = 1

      assert count(Address.CurrentTokenBalance) == count

      assert {:ok,
              %{
                delete_address_current_token_balances: []
              }} = run_block_consensus_change(block, false, options)

      assert count(Address.CurrentTokenBalance) == count
    end

    test "derive_address_current_token_balances inserts rows if there is an address_token_balance left for the rows deleted by delete_address_current_token_balances",
         %{consensus_block: %{number: block_number} = block, options: options} do
      token = insert(:token)
      token_contract_address_hash = token.contract_address_hash

      %Address{hash: address_hash} =
        insert_address_with_token_balances(%{
          previous: %{value: 1},
          current: %{block_number: block_number, value: 2},
          token_contract_address_hash: token_contract_address_hash
        })

      # Token must exist with non-`nil` `holder_count` for `blocks_update_token_holder_counts` to update
      update_holder_count!(token_contract_address_hash, 1)

      assert count(Address.TokenBalance) == 2
      assert count(Address.CurrentTokenBalance) == 1

      previous_block_number = block_number - 1

      insert(:block, number: block_number, consensus: true)

      assert {:ok,
              %{
                delete_address_current_token_balances: [
                  %{
                    address_hash: ^address_hash,
                    token_contract_address_hash: ^token_contract_address_hash
                  }
                ],
                delete_address_token_balances: [
                  %{
                    address_hash: ^address_hash,
                    token_contract_address_hash: ^token_contract_address_hash,
                    block_number: ^block_number
                  }
                ],
                derive_address_current_token_balances: [
                  %{
                    address_hash: ^address_hash,
                    token_contract_address_hash: ^token_contract_address_hash,
                    block_number: ^previous_block_number
                  }
                ],
                # no updates because it both deletes and derives a holder
                blocks_update_token_holder_counts: []
              }} = run_block_consensus_change(block, true, options)

      assert count(Address.TokenBalance) == 1
      assert count(Address.CurrentTokenBalance) == 1

      previous_value = Decimal.new(1)

      assert %Address.CurrentTokenBalance{block_number: ^previous_block_number, value: ^previous_value} =
               Repo.get_by(Address.CurrentTokenBalance,
                 address_hash: address_hash,
                 token_contract_address_hash: token_contract_address_hash
               )
    end

    # The test checks that `derive_address_current_token_balances` function derives balances only for removed block numbers,
    # and not for all possible (address_hash, token_contract_address_hash) pairs, which would be very inefficient.
    #
    # Here, we intentionally insert an Address.TokenBalance entry but omit corresponding Address.CurrentTokenBalance
    # for the `_to_not_derive_address_hash`, as otherwise even if that Address.CurrentTokenBalance is derived it
    # still won't be inserted and returned due to on_conflict statement. In production it should be impossible
    # for the Address.CurrentTokenBalance to be missing if corresponding Address.TokenBalance exists.
    test "derive_address_current_token_balances only updates rows removed by delete_address_current_token_balances",
         %{consensus_block: %{number: block_number} = block, options: options} do
      # Setup

      token = insert(:token)
      token_contract_address_hash = token.contract_address_hash

      %Address.TokenBalance{
        address_hash: _to_not_derive_address_hash
      } =
        insert(:token_balance,
          token_contract_address_hash: token_contract_address_hash,
          block_number: block_number - 1,
          value: 1
        )

      %Address{hash: to_derive_address_hash} =
        insert_address_with_token_balances(%{
          previous: %{value: 1},
          current: %{block_number: block_number, value: 2},
          token_contract_address_hash: token_contract_address_hash
        })

      assert count(Address.TokenBalance) == 3
      assert count(Address.CurrentTokenBalance) == 1

      # Test and assert

      insert(:block, number: block_number, consensus: true)
      previous_block_number = block_number - 1

      assert {:ok,
              %{
                delete_address_current_token_balances: [
                  %{
                    address_hash: ^to_derive_address_hash,
                    token_contract_address_hash: ^token_contract_address_hash
                  }
                ],
                delete_address_token_balances: [
                  %{
                    address_hash: ^to_derive_address_hash,
                    token_contract_address_hash: ^token_contract_address_hash,
                    block_number: ^block_number
                  }
                ],
                # the main assertion: should not be any other derived values
                derive_address_current_token_balances: [
                  %{
                    address_hash: ^to_derive_address_hash,
                    token_contract_address_hash: ^token_contract_address_hash,
                    block_number: ^previous_block_number
                  }
                ],
                blocks_update_token_holder_counts: []
              }} = run_block_consensus_change(block, true, options)

      assert count(Address.TokenBalance) == 2
      assert count(Address.CurrentTokenBalance) == 1
    end

    test "derive_address_current_token_balances derives balances from latest token balances",
         %{consensus_block: %{number: block_number} = block, options: options} do
      # Setup

      token = insert(:token)
      token_contract_address_hash = token.contract_address_hash

      address =
        insert_address_with_token_balances(%{
          previous: %{value: 2},
          current: %{block_number: block_number, value: 3},
          token_contract_address_hash: token_contract_address_hash
        })

      insert(:token_balance,
        address: address,
        token_contract_address_hash: token_contract_address_hash,
        block_number: block_number - 2,
        value: 1
      )

      assert count(Address.TokenBalance) == 3
      assert count(Address.CurrentTokenBalance) == 1

      initial_value = Decimal.new("3")

      assert %Address.CurrentTokenBalance{block_number: ^block_number, value: ^initial_value} =
               Repo.one(Address.CurrentTokenBalance)

      # Test and assert

      insert(:block, number: block_number, consensus: true)

      run_block_consensus_change(block, true, options)

      assert count(Address.TokenBalance) == 2
      assert count(Address.CurrentTokenBalance) == 1

      previous_block_number = block_number - 1
      expected_value = Decimal.new("2")

      assert %Address.CurrentTokenBalance{block_number: ^previous_block_number, value: ^expected_value} =
               Repo.one(Address.CurrentTokenBalance)
    end

    test "derive_address_current_token_balances derives the latest balance of every token id",
         %{consensus_block: %{number: block_number} = block, options: options} do
      token_contract_address_hash = insert(:token, type: "ERC-1155").contract_address_hash
      address = insert(:address)

      Enum.each(
        [
          {1, block_number - 2, 1},
          {1, block_number - 1, 2},
          {1, block_number, 3},
          {2, block_number - 2, 10},
          {2, block_number, 30}
        ],
        fn {token_id, number, value} ->
          insert(:token_balance,
            address: address,
            token_contract_address_hash: token_contract_address_hash,
            token_id: Decimal.new(token_id),
            token_type: "ERC-1155",
            block_number: number,
            value: value
          )
        end
      )

      Enum.each([{1, 3}, {2, 30}], fn {token_id, value} ->
        insert(:address_current_token_balance,
          address: address,
          token_contract_address_hash: token_contract_address_hash,
          token_id: Decimal.new(token_id),
          token_type: "ERC-1155",
          block_number: block_number,
          value: value
        )
      end)

      insert(:block, number: block_number, consensus: true)

      run_block_consensus_change(block, true, options)

      assert count(Address.TokenBalance) == 3

      assert [{1, previous_block_number, previous_value}, {2, first_block_number, first_value}] =
               Address.CurrentTokenBalance
               |> Repo.all()
               |> Enum.map(&{Decimal.to_integer(&1.token_id), &1.block_number, Decimal.to_integer(&1.value)})
               |> Enum.sort()

      assert {previous_block_number, previous_value} == {block_number - 1, 2}
      assert {first_block_number, first_value} == {block_number - 2, 10}
    end

    test "a non-holder reverting to a holder increases the holder_count",
         %{consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number}, options: options} do
      token = insert(:token)
      token_contract_address_hash = token.contract_address_hash

      non_holder_reverts_to_holder(%{
        current: %{block_number: block_number},
        token_contract_address_hash: token_contract_address_hash
      })

      # Token must exist with non-`nil` `holder_count` for `blocks_update_token_holder_counts` to update
      update_holder_count!(token_contract_address_hash, 0)

      insert(:block, number: block_number, consensus: true)

      block_params = params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: true)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
      changes_list = [block_changes]

      assert {:ok,
              %{
                blocks_update_token_holder_counts: [
                  %{
                    contract_address_hash: ^token_contract_address_hash,
                    holder_count: 1
                  }
                ]
              }} =
               Multi.new()
               |> Blocks.run(changes_list, options)
               |> Repo.transaction()
    end

    test "a holder reverting to a non-holder decreases the holder_count",
         %{consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number}, options: options} do
      token = insert(:token)
      token_contract_address_hash = token.contract_address_hash

      holder_reverts_to_non_holder(%{
        current: %{block_number: block_number},
        token_contract_address_hash: token_contract_address_hash
      })

      # Token must exist with non-`nil` `holder_count` for `blocks_update_token_holder_counts` to update
      update_holder_count!(token_contract_address_hash, 1)

      insert(:block, number: block_number, consensus: true)

      block_params = params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: true)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
      changes_list = [block_changes]

      assert {:ok,
              %{
                blocks_update_token_holder_counts: [
                  %{
                    contract_address_hash: ^token_contract_address_hash,
                    holder_count: 0
                  }
                ]
              }} =
               Multi.new()
               |> Blocks.run(changes_list, options)
               |> Repo.transaction()
    end

    test "a non-holder becoming and a holder becoming while a holder becomes a non-holder cancels out and holder_count does not change",
         %{consensus_block: %{number: block_number} = block, options: options} do
      token = insert(:token)
      token_contract_address_hash = token.contract_address_hash

      non_holder_reverts_to_holder(%{
        current: %{block_number: block_number},
        token_contract_address_hash: token_contract_address_hash
      })

      holder_reverts_to_non_holder(%{
        current: %{block_number: block_number},
        token_contract_address_hash: token_contract_address_hash
      })

      # Token must exist with non-`nil` `holder_count` for `blocks_update_token_holder_counts` to update
      update_holder_count!(token_contract_address_hash, 1)

      assert {:ok,
              %{
                # cancels out to no change
                blocks_update_token_holder_counts: []
              }} = run_block_consensus_change(block, true, options)
    end

    test "internal transactions are inserted to delete queue if some blocks lost consensus",
         %{consensus_block: %{number: block_number} = block, options: options} do
      insert(:block, number: block_number, consensus: true)

      assert {:ok,
              %{
                save_internal_transactions_for_delete: [^block_number]
              }} = run_block_consensus_change(block, true, options)

      assert %{block_number: ^block_number} = Repo.one(InternalTransactionDeleteQueue)
    end

    test "forked transactions keep their type and fee fields",
         %{consensus_block: %{number: block_number} = block, options: options} do
      max_priority_fee_per_gas = %Wei{value: Decimal.new(1_000_000_000)}
      max_fee_per_gas = %Wei{value: Decimal.new(3_000_000_000)}

      old_block = insert(:block, number: block_number, consensus: true)

      %Transaction{hash: transaction_hash} =
        :transaction
        |> insert(type: 2, max_priority_fee_per_gas: max_priority_fee_per_gas, max_fee_per_gas: max_fee_per_gas)
        |> with_block(old_block)

      assert {:ok, %{fork_transactions: [%{hash: ^transaction_hash}]}} =
               run_block_consensus_change(block, true, options)

      # the transaction of the block that lost consensus becomes pending, but the fields of the signed transaction stay
      assert %{block_hash: nil, type: 2} = pending_transaction = Repo.get_by(Transaction, hash: transaction_hash)
      assert Decimal.eq?(pending_transaction.max_priority_fee_per_gas.value, max_priority_fee_per_gas.value)
      assert Decimal.eq?(pending_transaction.max_fee_per_gas.value, max_fee_per_gas.value)
    end

    # The test must not touch the `logs` table before `with_table_locked/2`
    test "the heights of the blocks which lost consensus are queued instead of deleting logs while the logs table is locked",
         %{consensus_block: %{number: block_number, hash: new_block_hash} = block, options: options} do
      initial_config = Application.get_env(:explorer, WriteLock) || []
      Application.put_env(:explorer, WriteLock, Keyword.merge(initial_config, lock_timeout: 100))
      :persistent_term.erase({WriteLock, "logs"})

      on_exit(fn ->
        Application.put_env(:explorer, WriteLock, initial_config)
        :persistent_term.erase({WriteLock, "logs"})
      end)

      %Block{hash: old_block_hash} = insert(:block, number: block_number, consensus: true)

      with_table_locked("logs", fn ->
        assert {:ok, %{lose_consensus: [{^block_number, ^old_block_hash}], delete_logs: []}} =
                 run_block_consensus_change(block, true, options)
      end)

      assert [%DeferredImportQueue{block_number: ^block_number, kind: :logs}] = Repo.all(DeferredImportQueue)
      assert %Block{consensus: false} = Repo.get(Block, old_block_hash)
      assert %Block{consensus: true} = Repo.get(Block, new_block_hash)
    end

    # Regression test for https://github.com/poanetwork/blockscout/issues/1644
    test "discards neighboring blocks if they aren't related to the current one because of reorg and/or import timeout",
         %{consensus_block: %{number: block_number, hash: block_hash, miner_hash: miner_hash}, options: options} do
      insert(:block, %{number: block_number, hash: block_hash})
      old_block1 = params_for(:block, miner_hash: miner_hash, parent_hash: block_hash, number: block_number + 1)

      new_block1 = params_for(:block, miner_hash: miner_hash, parent_hash: block_hash, number: block_number + 1)
      new_block2 = params_for(:block, miner_hash: miner_hash, parent_hash: new_block1.hash, number: block_number + 2)

      range = block_number..(block_number + 2)

      insert_block(new_block1, options)
      insert_block(new_block2, options)
      assert Chain.missing_block_number_ranges(range) == []

      insert_block(old_block1, options)
      assert Chain.missing_block_number_ranges(range) == [(block_number + 2)..(block_number + 2)]

      insert_block(new_block2, options)
      assert Chain.missing_block_number_ranges(range) == [(block_number + 1)..(block_number + 1)]

      insert_block(new_block1, options)
      assert Chain.missing_block_number_ranges(range) == []
    end

    # Regression test for https://github.com/poanetwork/blockscout/issues/1911
    test "forces block refetch if transaction is re-collated in a different block",
         %{consensus_block: %{number: block_number, hash: block_hash, miner_hash: miner_hash}, options: options} do
      insert(:block, %{number: block_number, hash: block_hash})
      new_block1 = params_for(:block, miner_hash: miner_hash, parent_hash: block_hash, number: block_number + 1)
      new_block2 = params_for(:block, miner_hash: miner_hash, parent_hash: new_block1.hash, number: block_number + 2)

      range = block_number..(block_number + 2)

      insert_block(new_block1, options)
      insert_block(new_block2, options)
      assert Chain.missing_block_number_ranges(range) == []

      trans_hash = transaction_hash()

      transaction1 = transaction_params_with_block([hash: trans_hash], new_block1)
      insert_transaction(transaction1, options)
      assert Chain.missing_block_number_ranges(range) == []

      transaction2 = transaction_params_with_block([hash: trans_hash], new_block2)
      insert_transaction(transaction2, options)
      assert Chain.missing_block_number_ranges(range) == [(block_number + 1)..(block_number + 1)]
    end

    test "removes duplicate blocks (by hash) before inserting",
         %{consensus_block: %{number: _, hash: _block_hash, miner_hash: miner_hash}, options: options} do
      new_block = params_for(:block, miner_hash: miner_hash, consensus: true)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, new_block)

      result =
        Multi.new()
        |> Blocks.run([block_changes, block_changes], options)
        |> Repo.transaction()

      assert {:ok, %{blocks: [%{hash: _block_hash, consensus: true}]}} = result
    end

    test "re-import of an unchanged block that was last written long ago refreshes its updated_at",
         %{consensus_block: block_params, options: options} do
      two_days_ago = DateTime.add(DateTime.utc_now(), -2, :day)
      old_options = %{timestamps: %{inserted_at: two_days_ago, updated_at: two_days_ago}}

      assert {:ok, %{blocks: [_]}} = insert_block(block_params, old_options)
      assert %Block{updated_at: ^two_days_ago} = Repo.get(Block, block_params.hash)

      # the block is fetched again and nothing in it differs from what is stored
      assert {:ok, %{blocks: [%{hash: hash}]}} = insert_block(block_params, options)
      assert hash == block_params.hash

      assert %Block{inserted_at: ^two_days_ago, updated_at: updated_at} = Repo.get(Block, block_params.hash)
      assert updated_at == options.timestamps.updated_at
    end

    test "re-import of an unchanged block that was written recently does not write it again",
         %{consensus_block: block_params, options: options} do
      a_minute_ago = DateTime.add(options.timestamps.updated_at, -1, :minute)
      recent_options = %{timestamps: %{inserted_at: a_minute_ago, updated_at: a_minute_ago}}

      assert {:ok, %{blocks: [_]}} = insert_block(block_params, recent_options)
      assert {:ok, %{blocks: []}} = insert_block(block_params, options)

      assert %Block{updated_at: ^a_minute_ago} = Repo.get(Block, block_params.hash)
    end

    test "inserts missing ranges if there are blocks that lost consensus",
         %{consensus_block: %{number: block_number} = block, options: options} do
      block1 = params_for(:block, consensus: true, miner_hash: insert(:address).hash)

      block2 =
        params_for(:block,
          consensus: true,
          miner_hash: insert(:address).hash,
          parent_hash: block1.hash,
          number: block.number + 1
        )

      insert_block(block, options)
      insert_block(block2, options)

      Process.sleep(200)

      assert %{from_number: ^block_number, to_number: ^block_number} = Repo.one(MissingBlockRange)
    end

    test "change instance owner if was token transfer in older blocks",
         %{consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number}, options: options} do
      block_number = block_number + 2
      consensus_block = insert(:block, %{hash: block_hash, number: block_number})

      transaction =
        :transaction
        |> insert()
        |> with_block(consensus_block)

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address, type: "ERC-721")
      id = Decimal.new(1)

      tt =
        insert(:token_transfer,
          token_ids: [id],
          token_type: "ERC-721",
          transaction: transaction,
          token_contract_address: token_address,
          block_number: block_number,
          block: consensus_block,
          log_index: 123
        )

      %{hash: hash_1} = params_for(:block, consensus: true, miner_hash: miner_hash)
      consensus_block_1 = insert(:block, %{hash: hash_1, number: block_number - 1})

      transaction =
        :transaction
        |> insert()
        |> with_block(consensus_block_1)

      for _ <- 0..10 do
        insert(:token_transfer,
          token_ids: [id],
          token_type: "ERC-721",
          transaction: transaction,
          token_contract_address: tt.token_contract_address,
          block_number: consensus_block_1.number,
          block: consensus_block_1
        )
      end

      tt_1 =
        insert(:token_transfer,
          token_ids: [id],
          token_type: "ERC-721",
          transaction: transaction,
          token_contract_address: tt.token_contract_address,
          block_number: consensus_block_1.number,
          block: consensus_block_1
        )

      %{hash: hash_2} = params_for(:block, consensus: true, miner_hash: miner_hash)
      consensus_block_2 = insert(:block, %{hash: hash_2, number: block_number - 2})

      for _ <- 0..10 do
        transaction =
          :transaction
          |> insert()
          |> with_block(consensus_block_2)

        insert(:token_transfer,
          token_ids: [id],
          token_type: "ERC-721",
          transaction: transaction,
          token_contract_address: tt.token_contract_address,
          block_number: consensus_block_2.number,
          block: consensus_block_2
        )
      end

      instance =
        insert(:token_instance,
          token_contract_address_hash: token_address.hash,
          token_id: id,
          owner_updated_at_block: tt.block_number,
          owner_updated_at_log_index: tt.log_index,
          owner_address_hash: insert(:address).hash
        )

      block_params =
        params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: false)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
      changes_list = [block_changes]
      error = instance.error
      block_number = tt_1.block_number
      log_index = tt_1.log_index
      owner_address_hash = tt_1.to_address_hash
      token_address_hash = token_address.hash

      assert {:ok,
              %{
                update_token_instances_owner: [
                  %Explorer.Chain.Token.Instance{
                    token_id: ^id,
                    error: ^error,
                    owner_updated_at_block: ^block_number,
                    owner_updated_at_log_index: ^log_index,
                    owner_address_hash: ^owner_address_hash,
                    token_contract_address_hash: ^token_address_hash
                  }
                ]
              }} = Multi.new() |> Blocks.run(changes_list, options) |> Repo.transaction()
    end

    test "change instance owner if there was no more token transfers",
         %{consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number}, options: options} do
      block_number = block_number + 1
      consensus_block = insert(:block, %{hash: block_hash, number: block_number})

      transaction =
        :transaction
        |> insert()
        |> with_block(consensus_block)

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address, type: "ERC-721")
      id = Decimal.new(1)

      tt =
        insert(:token_transfer,
          token_ids: [id],
          token_type: "ERC-721",
          transaction: transaction,
          token_contract_address: token_address,
          block_number: block_number,
          block: consensus_block
        )

      instance =
        insert(:token_instance,
          token_contract_address_hash: token_address.hash,
          token_id: id,
          owner_updated_at_block: tt.block_number,
          owner_updated_at_log_index: tt.log_index,
          owner_address_hash: insert(:address).hash
        )

      block_params =
        params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: false)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
      changes_list = [block_changes]
      error = instance.error
      owner_address_hash = tt.from_address_hash
      token_address_hash = token_address.hash

      assert {:ok,
              %{
                update_token_instances_owner: [
                  %Explorer.Chain.Token.Instance{
                    token_id: ^id,
                    error: ^error,
                    owner_updated_at_block: -1,
                    owner_updated_at_log_index: -1,
                    owner_address_hash: ^owner_address_hash,
                    token_contract_address_hash: ^token_address_hash
                  }
                ]
              }} = Multi.new() |> Blocks.run(changes_list, options) |> Repo.transaction()
    end

    test "change instance owner when the previous transfer is a batch transfer with several token ids",
         %{consensus_block: %{hash: block_hash, miner_hash: miner_hash, number: block_number}, options: options} do
      block_number = block_number + 1
      consensus_block = insert(:block, %{hash: block_hash, number: block_number})

      transaction =
        :transaction
        |> insert()
        |> with_block(consensus_block)

      token_address = insert(:contract_address)
      insert(:token, contract_address: token_address, type: "ERC-721")
      id = Decimal.new(7)
      other_id = Decimal.new(3)

      tt =
        insert(:token_transfer,
          token_ids: [id],
          token_type: "ERC-721",
          transaction: transaction,
          token_contract_address: token_address,
          block_number: block_number,
          block: consensus_block
        )

      %{hash: hash_1} = params_for(:block, consensus: true, miner_hash: miner_hash)
      consensus_block_1 = insert(:block, %{hash: hash_1, number: block_number - 1})

      transaction_1 =
        :transaction
        |> insert()
        |> with_block(consensus_block_1)

      # the forked token id is not the first element of the historical transfer's `token_ids`
      batch_tt =
        insert(:token_transfer,
          token_ids: [other_id, id],
          amounts: [Decimal.new(1), Decimal.new(1)],
          token_type: "ERC-1155",
          transaction: transaction_1,
          token_contract_address: token_address,
          block_number: consensus_block_1.number,
          block: consensus_block_1
        )

      instance =
        insert(:token_instance,
          token_contract_address_hash: token_address.hash,
          token_id: id,
          owner_updated_at_block: tt.block_number,
          owner_updated_at_log_index: tt.log_index,
          owner_address_hash: insert(:address).hash
        )

      block_params =
        params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: false)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
      changes_list = [block_changes]
      error = instance.error
      batch_block_number = batch_tt.block_number
      batch_log_index = batch_tt.log_index
      owner_address_hash = batch_tt.to_address_hash
      token_address_hash = token_address.hash

      assert {:ok,
              %{
                update_token_instances_owner: [
                  %Explorer.Chain.Token.Instance{
                    token_id: ^id,
                    error: ^error,
                    owner_updated_at_block: ^batch_block_number,
                    owner_updated_at_log_index: ^batch_log_index,
                    owner_address_hash: ^owner_address_hash,
                    token_contract_address_hash: ^token_address_hash
                  }
                ]
              }} = Multi.new() |> Blocks.run(changes_list, options) |> Repo.transaction()
    end

    if @chain_identity == {:optimism, :celo} do
      test "removes celo epoch rewards and sets fetched? = false when starting block loses consensus", %{
        consensus_block: %{miner_hash: miner_hash} = parent_block,
        options: options
      } do
        start_processing_block = insert(:block, number: 1, consensus: true, parent_hash: parent_block.hash)
        end_processing_block = insert(:block, number: 2, consensus: true, parent_hash: start_processing_block.hash)
        address = insert(:address)

        epoch = %{
          number: 1,
          start_processing_block_hash: start_processing_block.hash,
          end_processing_block_hash: end_processing_block.hash,
          fetched?: true
        }

        election_reward = %{
          epoch_number: epoch.number,
          account_address_hash: address.hash,
          amount: 100,
          associated_account_address_hash: address.hash,
          type: :validator
        }

        distribution = %{
          epoch_number: epoch.number,
          community_transfer_log_index: 1
        }

        {:ok, _imported} =
          Chain.import(%{
            celo_epochs: %{params: [epoch]},
            celo_election_rewards: %{params: [election_reward]},
            celo_epoch_rewards: %{params: [distribution]}
          })

        assert Repo.get_by(Explorer.Chain.Celo.Epoch, number: epoch.number)
        assert Repo.get_by(Explorer.Chain.Celo.EpochReward, epoch_number: epoch.number)
        assert Repo.get_by(Explorer.Chain.Celo.ElectionReward, epoch_number: epoch.number)

        block_params =
          params_for(:block,
            number: start_processing_block.number,
            miner_hash: miner_hash,
            parent_hash: parent_block.hash
          )

        start_processing_block_hash = start_processing_block.hash
        start_processing_block_number = start_processing_block.number
        end_processing_block_hash = end_processing_block.hash
        end_processing_block_number = end_processing_block.number

        assert {:ok,
                %{
                  celo_delete_epoch_rewards: [
                    %Explorer.Chain.Celo.Epoch{
                      number: 1,
                      fetched?: false,
                      start_processing_block_hash: ^start_processing_block_hash,
                      end_processing_block_hash: ^end_processing_block_hash
                    }
                  ],
                  lose_consensus: [
                    {^start_processing_block_number, ^start_processing_block_hash},
                    {^end_processing_block_number, ^end_processing_block_hash}
                  ]
                }} = insert_block(block_params, options)

        assert Repo.get_by(Explorer.Chain.Celo.Epoch, number: epoch.number).fetched? == false
        assert Repo.get_by(Explorer.Chain.Celo.EpochReward, epoch_number: epoch.number) == nil
        assert Repo.get_by(Explorer.Chain.Celo.ElectionReward, epoch_number: epoch.number) == nil
      end

      test "removes celo epoch rewards and sets fetched? = false when ending block loses consensus", %{
        consensus_block: %{miner_hash: miner_hash},
        options: options
      } do
        start_processing_block = insert(:block, number: 0, consensus: true)
        intermediate_block = insert(:block, number: 1, consensus: true)
        end_processing_block = insert(:block, number: 2, consensus: true, parent_hash: intermediate_block.hash)
        address = insert(:address)

        epoch = %{
          number: 1,
          start_processing_block_hash: start_processing_block.hash,
          end_processing_block_hash: end_processing_block.hash,
          fetched?: true
        }

        election_reward = %{
          epoch_number: epoch.number,
          account_address_hash: address.hash,
          amount: 100,
          associated_account_address_hash: address.hash,
          type: :validator
        }

        distribution = %{
          epoch_number: epoch.number,
          community_transfer_log_index: 1
        }

        {:ok, _imported} =
          Chain.import(%{
            celo_epochs: %{params: [epoch]},
            celo_election_rewards: %{params: [election_reward]},
            celo_epoch_rewards: %{params: [distribution]}
          })

        assert Repo.get_by(Explorer.Chain.Celo.Epoch, number: epoch.number)
        assert Repo.get_by(Explorer.Chain.Celo.EpochReward, epoch_number: epoch.number)
        assert Repo.get_by(Explorer.Chain.Celo.ElectionReward, epoch_number: epoch.number)

        block_params =
          params_for(:block,
            number: end_processing_block.number,
            miner_hash: miner_hash,
            parent_hash: intermediate_block.hash
          )

        start_processing_block_hash = start_processing_block.hash
        end_processing_block_hash = end_processing_block.hash
        end_processing_block_number = end_processing_block.number

        assert {:ok,
                %{
                  celo_delete_epoch_rewards: [
                    %Explorer.Chain.Celo.Epoch{
                      number: 1,
                      fetched?: false,
                      start_processing_block_hash: ^start_processing_block_hash,
                      end_processing_block_hash: ^end_processing_block_hash
                    }
                  ],
                  lose_consensus: [
                    {^end_processing_block_number, ^end_processing_block_hash}
                  ]
                }} = insert_block(block_params, options)

        assert Repo.get_by(Explorer.Chain.Celo.Epoch, number: epoch.number).fetched? == false
        assert Repo.get_by(Explorer.Chain.Celo.EpochReward, epoch_number: epoch.number) == nil
        assert Repo.get_by(Explorer.Chain.Celo.ElectionReward, epoch_number: epoch.number) == nil
      end
    end
  end

  describe "lose_consensus/5" do
    test "loses consensus only for consensus=true blocks" do
      insert(:block, consensus: true, number: 0)
      insert(:block, consensus: true, number: 1)
      insert(:block, consensus: false, number: 2)

      new_block0 = params_for(:block, miner_hash: insert(:address).hash, number: 0)
      new_block1 = params_for(:block, miner_hash: insert(:address).hash, parent_hash: new_block0.hash, number: 1)

      %Ecto.Changeset{valid?: true, changes: new_block1_changes} = Block.changeset(%Block{}, new_block1)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      assert {:ok, [{0, _}, {1, _}]} = Blocks.process_blocks_consensus([new_block1_changes], Repo, opts)
    end

    test "marks data of a block that lost consensus as non-consensus and removes contracts created in it" do
      %{hash: old_block_hash} = old_block = insert(:block, consensus: true, number: 0)
      smart_contract = insert(:smart_contract)

      transaction =
        :transaction
        |> insert()
        |> with_block(old_block)
        |> with_contract_creation(Repo.get!(Address, smart_contract.address_hash))

      token_transfer = insert(:token_transfer, transaction: transaction, block: old_block, block_number: 0)

      new_block = params_for(:block, miner_hash: insert(:address).hash, number: 0)
      %Ecto.Changeset{valid?: true, changes: new_block_changes} = Block.changeset(%Block{}, new_block)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      assert {:ok, [{0, ^old_block_hash}]} = Blocks.process_blocks_consensus([new_block_changes], Repo, opts)

      assert Repo.get!(Transaction, transaction.hash).block_consensus == false

      assert Repo.get_by!(TokenTransfer, transaction_hash: transaction.hash, log_index: token_transfer.log_index).block_consensus ==
               false

      assert Repo.get_by(SmartContract, address_hash: smart_contract.address_hash) == nil
      assert Repo.get!(Address, smart_contract.address_hash).contract_code == nil
    end

    test "keeps transactions and contracts of a re-imported block" do
      block = insert(:block, consensus: true, number: 0)
      smart_contract = insert(:smart_contract)

      transaction =
        :transaction
        |> insert()
        |> with_block(block)
        |> with_contract_creation(Repo.get!(Address, smart_contract.address_hash))

      block_params =
        params_for(:block, hash: block.hash, parent_hash: block.parent_hash, miner_hash: block.miner_hash, number: 0)

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      assert {:ok, []} = Blocks.process_blocks_consensus([block_changes], Repo, opts)

      assert Repo.get!(Transaction, transaction.hash).block_consensus == true
      assert %SmartContract{} = Repo.get_by(SmartContract, address_hash: smart_contract.address_hash)
      assert Repo.get!(Address, smart_contract.address_hash).contract_code != nil
    end

    test "leaves the data of an invalid neighbor block to the re-fetch of its height" do
      %{hash: neighbor_hash} = neighbor_block = insert(:block, consensus: true, number: 0)
      smart_contract = insert(:smart_contract)

      transaction =
        :transaction
        |> insert()
        |> with_block(neighbor_block)
        |> with_contract_creation(Repo.get!(Address, smart_contract.address_hash))

      # the parent hash of the new block does not match the stored block 0
      new_block = params_for(:block, miner_hash: insert(:address).hash, number: 1)
      %Ecto.Changeset{valid?: true, changes: new_block_changes} = Block.changeset(%Block{}, new_block)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      assert {:ok, [{0, ^neighbor_hash}]} = Blocks.process_blocks_consensus([new_block_changes], Repo, opts)

      refute Repo.get!(Block, neighbor_hash).consensus
      assert [%MissingBlockRange{from_number: 0, to_number: 0}] = Repo.all(MissingBlockRange)

      assert Repo.get!(Transaction, transaction.hash).block_consensus == true
      assert %SmartContract{} = Repo.get_by(SmartContract, address_hash: smart_contract.address_hash)
      assert Repo.get!(Address, smart_contract.address_hash).contract_code != nil
    end

    test "keeps contracts of an imported non-consensus block when no block loses consensus" do
      block = insert(:block, consensus: true, number: 0)
      smart_contract = insert(:smart_contract)

      transaction =
        :transaction
        |> insert()
        |> with_block(block)
        |> with_contract_creation(Repo.get!(Address, smart_contract.address_hash))

      block_params =
        params_for(:block,
          hash: block.hash,
          parent_hash: block.parent_hash,
          miner_hash: block.miner_hash,
          number: 0,
          consensus: false
        )

      %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      assert {:ok, []} = Blocks.process_blocks_consensus([block_changes], Repo, opts)

      assert Repo.get!(Transaction, transaction.hash).block_consensus == true
      assert %SmartContract{} = Repo.get_by(SmartContract, address_hash: smart_contract.address_hash)
      assert Repo.get!(Address, smart_contract.address_hash).contract_code != nil
    end

    test "does not trigger beacon deposit reorg handling on old blocks" do
      Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: true)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: false)
      end)

      BlockNumber.set_max(100)

      Process.register(self(), Indexer.Fetcher.Beacon.Deposit)

      insert(:block, consensus: true, number: 0)
      insert(:block, consensus: true, number: 1)
      insert(:block, consensus: false, number: 2)

      new_block0 = params_for(:block, miner_hash: insert(:address).hash, number: 0)
      new_block1 = params_for(:block, miner_hash: insert(:address).hash, parent_hash: new_block0.hash, number: 1)

      %Ecto.Changeset{valid?: true, changes: new_block1_changes} = Block.changeset(%Block{}, new_block1)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      Blocks.process_blocks_consensus([new_block1_changes], Repo, opts)
      refute_received {:"$gen_cast", {:lost_consensus, _}}
    end

    test "returns empty list and skips cleanup when no blocks lose consensus" do
      existing_block = insert(:block, consensus: true, number: 5)

      new_block =
        params_for(:block,
          miner_hash: insert(:address).hash,
          parent_hash: existing_block.hash,
          number: 6
        )

      %Ecto.Changeset{valid?: true, changes: new_block_changes} = Block.changeset(%Block{}, new_block)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      assert {:ok, []} = Blocks.process_blocks_consensus([new_block_changes], Repo, opts)
    end

    test "triggers beacon deposit reorg handling on fresh blocks" do
      Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: true)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: false)
      end)

      BlockNumber.set_max(50)

      Process.register(self(), Indexer.Fetcher.Beacon.Deposit)

      insert(:block, consensus: true, number: 0)
      insert(:block, consensus: true, number: 1)
      insert(:block, consensus: false, number: 2)

      new_block0 = params_for(:block, miner_hash: insert(:address).hash, number: 0)
      new_block1 = params_for(:block, miner_hash: insert(:address).hash, parent_hash: new_block0.hash, number: 1)

      %Ecto.Changeset{valid?: true, changes: new_block1_changes} = Block.changeset(%Block{}, new_block1)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      Blocks.process_blocks_consensus([new_block1_changes], Repo, opts)
      assert_received {:"$gen_cast", {:lost_consensus, _}}
    end

    test "does not trigger beacon deposit reorg handling for blocks that were already non-consensus" do
      Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: true)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: false)
      end)

      BlockNumber.set_max(50)

      Process.register(self(), Indexer.Fetcher.Beacon.Deposit)

      block0 = insert(:block, consensus: true, number: 0)
      insert(:block, consensus: false, number: 1)

      new_block1 = params_for(:block, miner_hash: insert(:address).hash, parent_hash: block0.hash, number: 1)

      %Ecto.Changeset{valid?: true, changes: new_block1_changes} = Block.changeset(%Block{}, new_block1)

      opts = %{
        timeout: 60_000,
        timestamps: %{updated_at: DateTime.utc_now()}
      }

      # the old fork block is still reported for the cleanup steps of the import
      assert {:ok, [{1, _}]} = Blocks.process_blocks_consensus([new_block1_changes], Repo, opts)
      refute_received {:"$gen_cast", {:lost_consensus, _}}
    end

    test "run/3 reports the reorg block number instead of notifying the beacon deposit fetcher from the transaction" do
      Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: true)

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Chain.Cache.BlockNumber, enabled: false)
      end)

      BlockNumber.set_max(50)

      Process.register(self(), Indexer.Fetcher.Beacon.Deposit)

      insert(:block, consensus: true, number: 0)
      insert(:block, consensus: true, number: 1)
      insert(:block, consensus: false, number: 2)

      miner = insert(:address)
      new_block0 = params_for(:block, miner_hash: miner.hash, number: 0)
      new_block1 = params_for(:block, miner_hash: miner.hash, parent_hash: new_block0.hash, number: 1)

      %Ecto.Changeset{valid?: true, changes: new_block1_changes} = Block.changeset(%Block{}, new_block1)

      timestamp = DateTime.utc_now()
      options = %{timestamps: %{inserted_at: timestamp, updated_at: timestamp}}

      assert {:ok,
              %{
                blocks_consensus: %{
                  beacon_deposit_reorg_block_number: 0,
                  nonconsensus_blocks: nonconsensus_blocks
                },
                lose_consensus: lose_consensus
              }} =
               Multi.new()
               |> Blocks.run([new_block1_changes], options)
               |> Repo.transaction()

      assert [{0, _}, {1, _}] = Enum.sort(nonconsensus_blocks)
      assert Enum.sort(lose_consensus) == Enum.sort(nonconsensus_blocks)

      # the notification is sent by `Explorer.Chain.Import.all/1` after the commit
      refute_received {:"$gen_cast", {:lost_consensus, _}}
    end
  end

  defp insert_block(block_params, options) do
    %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)

    Multi.new()
    |> Blocks.run([block_changes], options)
    |> Repo.transaction()
  end

  defp transaction_params_with_block(transaction_params, block_params) do
    params_for(:transaction, transaction_params)
    |> Map.merge(%{
      block_hash: block_params.hash,
      block_number: block_params.number,
      cumulative_gas_used: 50_000,
      error: nil,
      gas_used: 50_000,
      index: 0,
      from_address_hash: insert(:address).hash
    })
  end

  defp insert_transaction(transaction_params, options) do
    %Ecto.Changeset{valid?: true, changes: transaction_changes} =
      Transaction.changeset(%Transaction{}, transaction_params)

    Multi.new()
    |> Transactions.run([transaction_changes], options)
    |> Repo.transaction()
  end

  defp count(schema) do
    Repo.one!(select(schema, fragment("COUNT(*)")))
  end

  defp holder_reverts_to_non_holder(%{
         current: %{block_number: current_block_number},
         token_contract_address_hash: token_contract_address_hash
       }) do
    insert_address_with_token_balances(%{
      previous: %{value: 0},
      current: %{block_number: current_block_number, value: 1},
      token_contract_address_hash: token_contract_address_hash
    })
  end

  defp non_holder_reverts_to_holder(%{
         current: %{block_number: current_block_number},
         token_contract_address_hash: token_contract_address_hash
       }) do
    insert_address_with_token_balances(%{
      previous: %{value: 1},
      current: %{block_number: current_block_number, value: 0},
      token_contract_address_hash: token_contract_address_hash
    })
  end

  defp run_block_consensus_change(
         %{hash: block_hash, miner_hash: miner_hash, number: block_number},
         consensus,
         options
       ) do
    block_params =
      params_for(:block, hash: block_hash, miner_hash: miner_hash, number: block_number, consensus: consensus)

    %Ecto.Changeset{valid?: true, changes: block_changes} = Block.changeset(%Block{}, block_params)
    changes_list = [block_changes]

    Multi.new()
    |> Blocks.run(changes_list, options)
    |> Repo.transaction()
  end
end
