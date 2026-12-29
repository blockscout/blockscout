# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.LogsTest do
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  alias Explorer.Chain
  alias Explorer.Chain.{Block, Log, TokenTransfer, Transaction}
  alias Explorer.Chain.Import.WriteLock
  alias Explorer.Utility.DeferredImportQueue

  describe "run/3" do
    test "does not insert the logs of the blocks that are not consensus anymore" do
      consensus_block = insert(:block, consensus: true)
      non_consensus_block = insert(:block, consensus: false)
      transaction = :transaction |> insert() |> with_block(consensus_block)
      address = insert(:address)

      log_params = fn block ->
        %{
          address_hash: to_string(address.hash),
          block_hash: block.hash,
          block_number: block.number,
          data: "0x01",
          index: 0,
          transaction_hash: transaction.hash,
          transaction_index: 0
        }
      end

      assert {:ok, %{logs: [%Log{block_number: block_number}]}} =
               Chain.import(%{logs: %{params: [log_params.(consensus_block), log_params.(non_consensus_block)]}})

      assert block_number == consensus_block.number
      assert Repo.aggregate(Log, :count) == 1
      assert Repo.aggregate(DeferredImportQueue, :count) == 0
    end

    # the opposite order deadlocks with the migrations which lock both tables
    test "locks the blocks before the logs table" do
      %{logs: logs, blocks: %{params: [%{number: block_number, hash: block_hash}]}} = import_data(37)
      insert(:block, number: block_number, hash: block_hash, consensus: true)

      handler_id = {__MODULE__, make_ref()}
      :telemetry.attach(handler_id, [:explorer, :repo, :query], &__MODULE__.send_lock/4, self())
      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:ok, %{logs: [_]}} = Chain.import(%{logs: logs})

      assert received_locks() == [:blocks, :logs]
    end

    test "updates the changed fields of a log on conflict" do
      block = insert(:block)
      transaction = :transaction |> insert() |> with_block(block)
      [address, other_address] = insert_list(2, :address)

      import_log(block, transaction, address, 0)
      [%Log{address_id: address_id}] = Repo.all(Log)
      import_log(block, transaction, other_address, 0)

      assert [%Log{address_id: other_address_id}] = Repo.all(Log)
      assert other_address_id != address_id
    end

    if @chain_identity == {:optimism, :celo} do
      test "updates the log when only its transaction index changes" do
        block = insert(:block)
        transaction = :transaction |> insert() |> with_block(block)
        address = insert(:address)

        import_log(block, transaction, address, 0)
        import_log(block, transaction, address, 1)

        assert [%Log{transaction_index: 1}] = Repo.all(Log)
      end
    end
  end

  def send_lock(_event, _measurements, %{query: query}, test_pid) do
    cond do
      query =~ "LOCK TABLE logs" -> send(test_pid, {:lock, :logs})
      query =~ ~r/FROM "blocks".*FOR SHARE/ -> send(test_pid, {:lock, :blocks})
      true -> :ok
    end
  end

  defp import_log(block, transaction, address, transaction_index) do
    params = %{
      address_hash: to_string(address.hash),
      block_hash: block.hash,
      block_number: block.number,
      data: "0x01",
      index: 0,
      transaction_hash: transaction.hash,
      transaction_index: transaction_index
    }

    assert {:ok, _} = Chain.import(%{logs: %{params: [params]}})
  end

  defp received_locks do
    receive do
      {:lock, table} -> [table | received_locks()]
    after
      0 -> []
    end
  end

  describe "run/3 while the logs table is locked" do
    setup do
      initial_config = Application.get_env(:explorer, WriteLock) || []
      Application.put_env(:explorer, WriteLock, Keyword.merge(initial_config, lock_timeout: 100))
      :persistent_term.erase({WriteLock, "logs"})

      on_exit(fn ->
        Application.put_env(:explorer, WriteLock, initial_config)
        :persistent_term.erase({WriteLock, "logs"})
      end)

      :ok
    end

    # The test must not touch the `logs` table before `with_table_locked/2`
    test "imports everything except the logs and queues the heights of the logs" do
      block_number = 37
      import_data = import_data(block_number)

      with_table_locked("logs", fn ->
        assert {:ok, %{logs: [], blocks: [_], transactions: [_], token_transfers: [_]}} = Chain.import(import_data)

        assert WriteLock.locked?(Log)
      end)

      assert [%Block{number: ^block_number, consensus: true}] = Repo.all(Block)
      assert [%Transaction{block_number: ^block_number}] = Repo.all(Transaction)
      assert [%TokenTransfer{block_number: ^block_number}] = Repo.all(TokenTransfer)
      assert Repo.aggregate(Log, :count) == 0

      assert [%DeferredImportQueue{block_number: ^block_number, kind: :logs}] = Repo.all(DeferredImportQueue)

      # once the table is writable again, the logs are inserted directly
      assert {:ok, %{logs: [%Log{block_number: ^block_number}]}} =
               Chain.import(%{logs: import_data.logs})

      refute WriteLock.locked?(Log)
    end
  end

  defp import_data(block_number) do
    block_hash = "0xf6b4b8c88df3ebd252ec476328334dc026cf66606a84fb769b3d3cbccc8471bd"
    transaction_hash = "0x53bd884872de3e488692881baeec262e7b95234d3965248c39fe992fffd433e5"
    token_address_hash = "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
    from_address_hash = "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca"
    to_address_hash = "0x515c09c5bba1ed566b02a5b0599ec5d5d0aee73d"

    %{
      addresses: %{
        params: [%{hash: token_address_hash}, %{hash: from_address_hash}, %{hash: to_address_hash}]
      },
      blocks: %{
        params: [
          %{
            consensus: true,
            difficulty: 340_282_366_920_938_463_463_374_607_431_768_211_454,
            gas_limit: 6_946_336,
            gas_used: 50450,
            hash: block_hash,
            miner_hash: from_address_hash,
            nonce: 0,
            number: block_number,
            parent_hash: "0xc37bbad7057945d1bf128c1ff009fb1ad632110bf6a000aac025a80f7766b66e",
            size: 719,
            timestamp: ~U[2017-12-15 21:06:30.000000Z],
            total_difficulty: 12_590_447_576_074_723_148_144_860_474_975_121_280_509
          }
        ]
      },
      transactions: %{
        params: [
          %{
            block_hash: block_hash,
            block_number: block_number,
            cumulative_gas_used: 50450,
            from_address_hash: from_address_hash,
            gas: 4_700_000,
            gas_price: 100_000_000_000,
            gas_used: 50450,
            hash: transaction_hash,
            index: 0,
            input: "0x10855269000000000000000000000000862d67cb0773ee3f8ce7ea89b328ffea861ab3ef",
            nonce: 4,
            r: 0xA7F8F45CCE375BB7AF8750416E1B03E0473F93C256DA2285D1134FC97A700E01,
            s: 0x1F87A076F13824F4BE8963E3DFFD7300DAE64D5F23C9A062AF0C6EAD347C135F,
            status: :ok,
            to_address_hash: token_address_hash,
            v: 0xBE,
            value: 0
          }
        ]
      },
      logs: %{
        params: [
          %{
            block_hash: block_hash,
            block_number: block_number,
            address_hash: token_address_hash,
            data: "0x0000000000000000000000000000000000000000000000000de0b6b3a7640000",
            first_topic: "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef",
            second_topic: "0x000000000000000000000000e8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
            third_topic: "0x000000000000000000000000515c09c5bba1ed566b02a5b0599ec5d5d0aee73d",
            fourth_topic: nil,
            index: 0,
            transaction_hash: transaction_hash,
            transaction_index: 0
          }
        ]
      },
      tokens: %{
        on_conflict: :nothing,
        params: [%{contract_address_hash: token_address_hash, type: "ERC-20"}]
      },
      token_transfers: %{
        params: [
          %{
            amount: Decimal.new(1_000_000_000_000_000_000),
            block_number: block_number,
            block_hash: block_hash,
            log_index: 0,
            from_address_hash: from_address_hash,
            to_address_hash: to_address_hash,
            token_contract_address_hash: token_address_hash,
            token_type: "ERC-20",
            transaction_hash: transaction_hash
          }
        ]
      }
    }
  end
end
