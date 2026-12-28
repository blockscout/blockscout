# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.TransactionsTest do
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper,
    chain_type: [:explorer, :chain_type],
    chain_identity: [:explorer, :chain_identity]

  alias Ecto.Multi
  alias Explorer.Chain.{Address, Block, Transaction, Wei}
  alias Explorer.Chain.Import.Runner.Transactions

  describe "run/1" do
    test "transaction's created_contract_code_indexed_at is modified on update" do
      %Address{hash: address_hash} = insert(:address)

      transaction =
        insert(:transaction,
          created_contract_address_hash: address_hash,
          created_contract_code_indexed_at: DateTime.utc_now()
        )

      assert not is_nil(transaction.created_contract_code_indexed_at)

      non_indexed_transaction_params = %{
        from_address_hash: transaction.from_address.hash,
        gas: transaction.gas,
        gas_price: transaction.gas_price,
        hash: transaction.hash,
        input: transaction.input,
        nonce: transaction.nonce,
        r: transaction.r,
        s: transaction.s,
        to_address_hash: transaction.to_address.hash,
        v: transaction.v,
        value: transaction.value,
        created_contract_address_hash: address_hash,
        created_contract_code_indexed_at: nil
      }

      assert {:ok, _} = run_transactions([non_indexed_transaction_params])

      assert is_nil(Repo.get(Transaction, transaction.hash).created_contract_code_indexed_at)
    end

    test "recollated transactions replaced with empty data" do
      reorg = insert(:block)
      reorg_transaction = :transaction |> insert() |> with_block(reorg)
      transaction = :transaction |> insert() |> with_block(reorg)
      reorg |> Block.changeset(%{consensus: false}) |> Repo.update()
      block = insert(:block, consensus: true, number: reorg.number)

      transaction_params = %{
        block_hash: block.hash,
        block_number: block.number,
        gas_used: transaction.gas_used,
        cumulative_gas_used: transaction.cumulative_gas_used,
        index: transaction.index,
        from_address_hash: transaction.from_address.hash,
        gas: transaction.gas,
        gas_price: transaction.gas_price,
        hash: transaction.hash,
        input: transaction.input,
        nonce: transaction.nonce,
        r: transaction.r,
        s: transaction.s,
        to_address_hash: transaction.to_address.hash,
        v: transaction.v,
        value: transaction.value
      }

      assert {:ok, _} = run_transactions([transaction_params])

      assert %{
               block_hash: nil,
               block_number: nil,
               gas_used: nil,
               cumulative_gas_used: nil,
               index: nil,
               status: nil,
               error: nil
             } = Repo.get_by(Transaction, hash: reorg_transaction.hash)

      assert not is_nil(Repo.get_by(Transaction, hash: transaction.hash).block_hash)
    end

    test "recollated transactions keep their type and fee fields" do
      max_priority_fee_per_gas = %Wei{value: Decimal.new(1_000_000_000)}
      max_fee_per_gas = %Wei{value: Decimal.new(3_000_000_000)}

      reorg = insert(:block)

      reorg_transaction =
        :transaction
        |> insert(type: 2, max_priority_fee_per_gas: max_priority_fee_per_gas, max_fee_per_gas: max_fee_per_gas)
        |> with_block(reorg)

      transaction = :transaction |> insert() |> with_block(reorg)
      reorg |> Block.changeset(%{consensus: false}) |> Repo.update()
      block = insert(:block, consensus: true, number: reorg.number)

      transaction_params = %{
        block_hash: block.hash,
        block_number: block.number,
        gas_used: transaction.gas_used,
        cumulative_gas_used: transaction.cumulative_gas_used,
        index: transaction.index,
        from_address_hash: transaction.from_address.hash,
        gas: transaction.gas,
        gas_price: transaction.gas_price,
        hash: transaction.hash,
        input: transaction.input,
        nonce: transaction.nonce,
        r: transaction.r,
        s: transaction.s,
        to_address_hash: transaction.to_address.hash,
        v: transaction.v,
        value: transaction.value
      }

      assert {:ok, _} = run_transactions([transaction_params])

      # the transaction of the discarded block becomes pending, but the fields of the signed transaction stay
      assert %{block_hash: nil, type: 2} = pending_transaction = Repo.get_by(Transaction, hash: reorg_transaction.hash)
      assert Decimal.eq?(pending_transaction.max_priority_fee_per_gas.value, max_priority_fee_per_gas.value)
      assert Decimal.eq?(pending_transaction.max_fee_per_gas.value, max_fee_per_gas.value)
    end

    test "sets has_token_transfers when a pending transaction is mined" do
      transaction = insert(:transaction)
      params = transaction_params(transaction)

      assert {:ok, _} = run_transactions([params])
      assert %{has_token_transfers: false} = Repo.get(Transaction, transaction.hash)

      token_transfers = %{params: [%{transaction_hash: to_string(transaction.hash)}]}

      assert {:ok, _} = run_transactions([params], %{token_transfers: token_transfers})
      assert %{has_token_transfers: true} = Repo.get(Transaction, transaction.hash)
    end

    if @chain_type == :optimism do
      test "updates the OP Stack fee fields on conflict" do
        transaction = insert(:transaction)

        params =
          transaction
          |> transaction_params()
          |> Map.merge(%{
            l1_fee: %Wei{value: Decimal.new(1)},
            operator_fee_scalar: Decimal.new(2),
            operator_fee_constant: Decimal.new(3),
            da_footprint_gas_scalar: Decimal.new(4)
          })

        assert {:ok, _} = run_transactions([params])

        imported = Repo.get(Transaction, transaction.hash)

        assert Decimal.eq?(imported.l1_fee.value, 1)
        assert Decimal.eq?(imported.operator_fee_scalar, 2)
        assert Decimal.eq?(imported.operator_fee_constant, 3)
        assert Decimal.eq?(imported.da_footprint_gas_scalar, 4)
      end
    end

    if @chain_identity == {:optimism, :celo} do
      test "updates a transaction when only a Celo field changes" do
        transaction = insert(:transaction)
        params = transaction_params(transaction)

        assert {:ok, _} = run_transactions([params])
        assert {:ok, _} = run_transactions([Map.put(params, :gateway_fee, %Wei{value: Decimal.new(5)})])

        assert Decimal.eq?(Repo.get(Transaction, transaction.hash).gateway_fee.value, 5)
      end
    end
  end

  defp transaction_params(transaction) do
    %{
      from_address_hash: transaction.from_address.hash,
      gas: transaction.gas,
      gas_price: transaction.gas_price,
      hash: transaction.hash,
      input: transaction.input,
      nonce: transaction.nonce,
      r: transaction.r,
      s: transaction.s,
      to_address_hash: transaction.to_address.hash,
      v: transaction.v,
      value: transaction.value
    }
  end

  defp run_transactions(changes_list, options \\ %{}) when is_list(changes_list) do
    Multi.new()
    |> Transactions.run(
      changes_list,
      Map.merge(options, %{
        timeout: :infinity,
        timestamps: %{inserted_at: DateTime.utc_now(), updated_at: DateTime.utc_now()}
      })
    )
    |> Repo.transaction()
  end
end
