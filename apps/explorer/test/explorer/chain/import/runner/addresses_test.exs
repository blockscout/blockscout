# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.AddressesTest do
  use Explorer.DataCase

  alias Ecto.Multi
  alias Explorer.Chain.{Address, Data, Transaction, Wei}
  alias Explorer.Chain.Import.Runner.Addresses
  alias Explorer.Repo

  describe "run/1" do
    test "does not update fetched_coin_balance if original value is not nil but new value is nil" do
      block_number = 5
      original_address = insert(:address, fetched_coin_balance: 5, fetched_coin_balance_block_number: block_number)

      new_params = %{
        fetched_coin_balance: nil,
        fetched_coin_balance_block_number: block_number,
        hash: to_string(original_address.hash)
      }

      changeset = Address.balance_changeset(%Address{}, new_params)

      wei = original_address.fetched_coin_balance

      assert {:ok,
              %{
                addresses: [
                  %Address{
                    fetched_coin_balance: ^wei,
                    fetched_coin_balance_block_number: 5
                  }
                ]
              }} = run([changeset.changes])
    end

    test "updates fetched_coin_balance if original value is nil and new value is not nil" do
      block_number = 5
      original_address = insert(:address, fetched_coin_balance: nil, fetched_coin_balance_block_number: block_number)

      new_params = %{
        fetched_coin_balance: 5,
        fetched_coin_balance_block_number: block_number,
        hash: to_string(original_address.hash)
      }

      changeset = Address.balance_changeset(%Address{}, new_params)

      wei = %Wei{value: Decimal.new(new_params.fetched_coin_balance)}

      assert {:ok,
              %{
                addresses: [
                  %Address{
                    fetched_coin_balance: ^wei,
                    fetched_coin_balance_block_number: 5
                  }
                ]
              }} = run([changeset.changes])
    end

    test "marks contract creation transaction when the address already has the same contract code" do
      address = insert(:contract_address)

      transaction =
        :transaction
        |> insert(created_contract_address_hash: address.hash, created_contract_code_indexed_at: nil)
        |> with_block(status: :ok)

      assert {:ok, %{addresses: []}} = run([%{hash: address.hash, contract_code: address.contract_code}])

      assert Repo.get!(Transaction, transaction.hash).created_contract_code_indexed_at
    end

    test "marks contract creation transaction when the address gets contract code for the first time" do
      address = insert(:address, contract_code: nil)
      {:ok, contract_code} = Data.cast("0x6080604052")

      transaction =
        :transaction
        |> insert(created_contract_address_hash: address.hash, created_contract_code_indexed_at: nil)
        |> with_block(status: :ok)

      assert {:ok, %{addresses: [%Address{contract_code: ^contract_code}]}} =
               run([%{hash: address.hash, contract_code: contract_code}])

      assert Repo.get!(Transaction, transaction.hash).created_contract_code_indexed_at
    end

    test "keeps created_contract_code_indexed_at of already marked transaction" do
      address = insert(:contract_address)
      indexed_at = ~U[2024-01-01 00:00:00.000000Z]

      transaction =
        :transaction
        |> insert(created_contract_address_hash: address.hash, created_contract_code_indexed_at: indexed_at)
        |> with_block(status: :ok)

      assert {:ok, _} = run([%{hash: address.hash, contract_code: address.contract_code}])

      assert Repo.get!(Transaction, transaction.hash).created_contract_code_indexed_at == indexed_at
    end

    test "does not mark contract creation transaction when contract code is not imported" do
      address = insert(:contract_address)

      transaction =
        :transaction
        |> insert(created_contract_address_hash: address.hash, created_contract_code_indexed_at: nil)
        |> with_block(status: :ok)

      assert {:ok, _} = run([%{hash: address.hash, nonce: 1}])

      refute Repo.get!(Transaction, transaction.hash).created_contract_code_indexed_at
    end

    # Regression guard for https://github.com/blockscout/blockscout/pull/7843: a
    # balance update of a contract address must not touch its creation
    # transaction.
    test "does not query transactions on coin balance update of a contract address" do
      address = insert(:contract_address, fetched_coin_balance: 1, fetched_coin_balance_block_number: 1)
      indexed_at = ~U[2024-01-01 00:00:00.000000Z]

      transaction =
        :transaction
        |> insert(created_contract_address_hash: address.hash, created_contract_code_indexed_at: indexed_at)
        |> with_block(status: :ok)

      test_pid = self()
      handler_id = "addresses-runner-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:explorer, :repo, :query],
        fn _event, _measurements, %{query: query}, _config -> send(test_pid, {:query, query}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      changes =
        %Address{}
        |> Address.balance_changeset(%{
          fetched_coin_balance: 2,
          fetched_coin_balance_block_number: 2,
          hash: to_string(address.hash)
        })
        |> Map.fetch!(:changes)

      assert {:ok, %{addresses: [%Address{fetched_coin_balance_block_number: 2}]}} = run([changes])

      :telemetry.detach(handler_id)

      refute_received {:query, "UPDATE \"transactions\"" <> _}
      assert Repo.get!(Transaction, transaction.hash).created_contract_code_indexed_at == indexed_at
    end
  end

  defp run(changes) do
    timestamp = DateTime.utc_now()
    options = %{timestamps: %{inserted_at: timestamp, updated_at: timestamp}}

    Multi.new()
    |> Addresses.run(changes, options)
    |> Repo.transaction()
  end
end
