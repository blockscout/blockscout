# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.DeferredImportQueueTest do
  use EthereumJSONRPC.Case, async: false
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.{Block, Import, Log}
  alias Explorer.Chain.Cache.CeloCoreContracts
  alias Explorer.Chain.Import.WriteLock
  alias Explorer.Utility.DeferredImportQueue, as: Queue
  alias Indexer.Block.Fetcher, as: BlockFetcher
  alias Indexer.Fetcher.DeferredImportQueue
  alias Indexer.Fetcher.DeferredImportQueue.Logs

  @moduletag [capture_log: true, no_geth: true]

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{json_rpc_named_arguments: json_rpc_named_arguments} do
    initial_config = Application.get_env(:explorer, WriteLock) || []
    Application.put_env(:explorer, WriteLock, Keyword.merge(initial_config, lock_timeout: 100))
    :persistent_term.erase({WriteLock, "logs"})

    # on Celo, the epoch logs of the contracts without addresses are not requested
    initial_core_contracts = Application.get_env(:explorer, CeloCoreContracts) || []
    core_contracts = %{"addresses" => %{"GasPriceMinimum" => []}}
    Application.put_env(:explorer, CeloCoreContracts, Keyword.merge(initial_core_contracts, contracts: core_contracts))

    on_exit(fn ->
      Application.put_env(:explorer, WriteLock, initial_config)
      :persistent_term.erase({WriteLock, "logs"})
      Application.put_env(:explorer, CeloCoreContracts, initial_core_contracts)
    end)

    block_fetcher = %BlockFetcher{
      json_rpc_named_arguments: json_rpc_named_arguments,
      task_supervisor: nil,
      receipts_batch_size: 10,
      receipts_concurrency: 1
    }

    %{block_fetcher: block_fetcher}
  end

  describe "process_kind/2 for :logs" do
    test "replaces the logs of the queued heights with the logs from the node", %{block_fetcher: block_fetcher} do
      block = insert(:block, consensus: true)
      transaction = :transaction |> insert() |> with_block(block, index: 0)

      # a stale log, e.g. of the block that lost consensus at this height
      insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)

      enqueue([block.number])

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash", params: [hash, true]}], _options ->
        assert hash == to_string(block.hash)
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getTransactionReceipt", params: [hash]}], _options ->
        assert hash == to_string(transaction.hash)
        {:ok, [%{id: id, jsonrpc: "2.0", result: receipt_json(transaction, block, [log_json(transaction, block, 0)])}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      transaction_index = transaction.index

      assert [%Log{index: 0, transaction_index: ^transaction_index}] =
               Repo.all(from(log in Log, where: log.block_number == ^block.number))

      refute Queue.block_numbers_pending?(:logs, [block.number])

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :done
    end

    # The test must not touch the `logs` table before `with_table_locked/2`
    test "doesn't request the node while the logs table is locked", %{block_fetcher: block_fetcher} do
      block = insert(:block, consensus: true)
      enqueue([block.number])

      with_table_locked("logs", fn ->
        # no expectations: any request fails the test
        assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :locked
      end)

      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "marks the block for refetch when the node doesn't have it", %{block_fetcher: block_fetcher} do
      block = insert(:block, consensus: true, refetch_needed: false)
      enqueue([block.number])

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: nil}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number

      # the height waits for the refetch, it is not taken again meanwhile
      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :done
    end

    test "doesn't mark the block for refetch on other errors of the block request", %{block_fetcher: block_fetcher} do
      block = insert(:block, consensus: true, refetch_needed: false)
      enqueue([block.number])

      expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", error: %{code: -32005, message: "limit exceeded"}}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :error

      assert %Block{refetch_needed: false} = Repo.get(Block, block.hash)
      assert Repo.aggregate(Queue, :count) == 1
    end

    test "marks the block for refetch when the receipts by its number are of another block", %{
      block_fetcher: block_fetcher
    } do
      initial_receipts_by_block? = Application.get_env(:ethereum_jsonrpc, :receipts_by_block?)
      Application.put_env(:ethereum_jsonrpc, :receipts_by_block?, true)
      on_exit(fn -> Application.put_env(:ethereum_jsonrpc, :receipts_by_block?, initial_receipts_by_block?) end)

      block = insert(:block, consensus: true, refetch_needed: false)
      transaction = :transaction |> insert() |> with_block(block, index: 0)
      insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)

      enqueue([block.number])

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockReceipts", params: [number]}], _options ->
        assert number == EthereumJSONRPC.integer_to_quantity(block.number)

        # the node has an empty block at this height
        {:ok, [%{id: id, jsonrpc: "2.0", result: []}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      # the stored logs are kept, and the height waits for the refetch
      assert [%Log{index: 7}] = Repo.all(from(log in Log, where: log.block_number == ^block.number))
      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "marks only the block with a transaction without a receipt for refetch", %{block_fetcher: block_fetcher} do
      [{block, transaction}, {other_block, other_transaction}] =
        Enum.map(1..2, fn _ ->
          block = insert(:block, consensus: true, refetch_needed: false)
          transaction = :transaction |> insert() |> with_block(block, index: 0)
          insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)
          {block, transaction}
        end)

      enqueue([block.number, other_block.number])

      blocks_by_hash = %{
        to_string(block.hash) => block_json(block, [transaction_json(transaction, block)]),
        to_string(other_block.hash) => block_json(other_block, [transaction_json(other_transaction, other_block)])
      }

      other_receipt = receipt_json(other_transaction, other_block, [log_json(other_transaction, other_block, 0)])

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn requests, _options ->
        {:ok,
         Enum.map(requests, fn %{id: id, method: "eth_getBlockByHash", params: [hash, true]} ->
           %{id: id, jsonrpc: "2.0", result: Map.fetch!(blocks_by_hash, hash)}
         end)}
      end)
      # the node has no receipt for the transaction of the first block, e.g. the
      # block is from a stale fork, which fails the whole request
      |> expect(:json_rpc, fn requests, _options ->
        {:ok,
         Enum.map(requests, fn %{id: id, method: "eth_getTransactionReceipt", params: [hash]} ->
           %{id: id, jsonrpc: "2.0", result: if(hash == to_string(transaction.hash), do: nil, else: other_receipt)}
         end)}
      end)
      # so the receipts are requested again without the transactions of the first block
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getTransactionReceipt", params: [hash]}], _options ->
        assert hash == to_string(other_transaction.hash)
        {:ok, [%{id: id, jsonrpc: "2.0", result: other_receipt}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      # the first block keeps its stored logs and waits for the refetch
      assert [%Log{index: 7}] = Repo.all(from(log in Log, where: log.block_number == ^block.number))
      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert Queue.block_numbers_pending?(:logs, [block.number])

      # the other block is processed
      assert [%Log{index: 0}] = Repo.all(from(log in Log, where: log.block_number == ^other_block.number))
      assert %Block{refetch_needed: false} = Repo.get(Block, other_block.hash)
      refute Queue.block_numbers_pending?(:logs, [other_block.number])
    end

    test "marks the block for refetch when the node has no receipts by its number", %{
      block_fetcher: block_fetcher
    } do
      initial_receipts_by_block? = Application.get_env(:ethereum_jsonrpc, :receipts_by_block?)
      Application.put_env(:ethereum_jsonrpc, :receipts_by_block?, true)
      on_exit(fn -> Application.put_env(:ethereum_jsonrpc, :receipts_by_block?, initial_receipts_by_block?) end)

      block = insert(:block, consensus: true, refetch_needed: false)
      transaction = :transaction |> insert() |> with_block(block, index: 0)
      insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)

      enqueue([block.number])

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockReceipts"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: nil}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      assert [%Log{index: 7}] = Repo.all(from(log in Log, where: log.block_number == ^block.number))
      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "marks the block for refetch when the logs of its receipts are of another block", %{
      block_fetcher: block_fetcher
    } do
      block = insert(:block, consensus: true, refetch_needed: false)
      transaction = :transaction |> insert() |> with_block(block, index: 0)
      insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)

      enqueue([block.number])

      # the node has the transaction in another block at this height
      other_block = %Block{block | hash: block_hash()}

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getTransactionReceipt"}], _options ->
        receipt = receipt_json(transaction, other_block, [log_json(transaction, other_block, 0)])
        {:ok, [%{id: id, jsonrpc: "2.0", result: receipt}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      assert [%Log{index: 7}] = Repo.all(from(log in Log, where: log.block_number == ^block.number))
      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "marks the block for refetch when a receipt without logs is of another block", %{
      block_fetcher: block_fetcher
    } do
      block = insert(:block, consensus: true, refetch_needed: false)
      transaction = :transaction |> insert() |> with_block(block, index: 0)
      insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)

      enqueue([block.number])

      # the node has the transaction in another block at this height, where it emits no logs
      other_block = %Block{block | hash: block_hash()}

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getTransactionReceipt"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: receipt_json(transaction, other_block, [])}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      assert [%Log{index: 7}] = Repo.all(from(log in Log, where: log.block_number == ^block.number))
      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "marks the block for refetch when a receipt without logs has no block hash", %{
      block_fetcher: block_fetcher
    } do
      block = insert(:block, consensus: true, refetch_needed: false)
      transaction = :transaction |> insert() |> with_block(block, index: 0)
      insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)

      enqueue([block.number])

      # the receipt can't be checked against the block, e.g. the node considers the transaction pending
      receipt = %{receipt_json(transaction, block, []) | "blockHash" => nil, "blockNumber" => nil}

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getTransactionReceipt"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: receipt}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      assert [%Log{index: 7}] = Repo.all(from(log in Log, where: log.block_number == ^block.number))
      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "marks the block for refetch when its Celo epoch logs are of another block", %{
      block_fetcher: block_fetcher
    } do
      gas_price_minimum_address_hash = to_string(address_hash())
      initial_chain_identity = Application.get_env(:explorer, :chain_identity)
      initial_core_contracts = Application.get_env(:explorer, CeloCoreContracts) || []

      Application.put_env(:explorer, :chain_identity, {:optimism, :celo})

      Application.put_env(
        :explorer,
        CeloCoreContracts,
        Keyword.merge(initial_core_contracts,
          contracts: %{
            "addresses" => %{
              "GasPriceMinimum" => [%{"address" => gas_price_minimum_address_hash, "updated_at_block_number" => 0}]
            }
          }
        )
      )

      on_exit(fn ->
        Application.put_env(:explorer, :chain_identity, initial_chain_identity)
        Application.put_env(:explorer, CeloCoreContracts, initial_core_contracts)
      end)

      # a block without transactions: only its epoch logs, which are fetched by
      # the block number, show that the node has another block at this height
      block = insert(:block, consensus: true, refetch_needed: false)
      other_block = %Block{block | hash: block_hash()}

      enqueue([block.number])

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getLogs"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: [epoch_log_json(other_block, gas_price_minimum_address_hash)]}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      assert Repo.all(from(log in Log, where: log.block_number == ^block.number)) == []
      assert %Block{refetch_needed: true} = Repo.get(Block, block.hash)
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "skips the height whose consensus block changed while the logs were fetched", %{
      block_fetcher: block_fetcher
    } do
      block = insert(:block, consensus: true)
      transaction = :transaction |> insert() |> with_block(block, index: 0)
      insert(:log, block: block, block_number: block.number, transaction: transaction, index: 7)

      enqueue([block.number])

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
        {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
      end)
      |> expect(:json_rpc, fn [%{id: id, method: "eth_getTransactionReceipt"}], _options ->
        # a reorg replaces the consensus block at this height meanwhile
        block |> Block.changeset(%{consensus: false}) |> Repo.update!()
        insert(:block, number: block.number, consensus: true)

        {:ok, [%{id: id, jsonrpc: "2.0", result: receipt_json(transaction, block, [log_json(transaction, block, 0)])}]}
      end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

      # nothing is deleted or inserted, the height stays in the queue for the new consensus block
      assert [%Log{index: 7}] = Repo.all(from(log in Log, where: log.block_number == ^block.number))
      assert [%Queue{block_number: block_number}] = Repo.all(Queue)
      assert block_number == block.number
    end

    test "doesn't take the heights without a consensus block", %{block_fetcher: block_fetcher} do
      block = insert(:block, consensus: false)
      enqueue([block.number, block.number + 1])

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :done
      assert Repo.aggregate(Queue, :count) == 2
    end

    test "keeps the queue on a transport error", %{block_fetcher: block_fetcher} do
      block = insert(:block, consensus: true)
      enqueue([block.number])

      expect(EthereumJSONRPC.Mox, :json_rpc, fn _requests, _options -> {:error, :timeout} end)

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :error
      assert Repo.aggregate(Queue, :count) == 1
    end

    # The test must not touch the `logs` table before `with_table_locked/2`
    test "writes nothing when the logs table is locked again after the logs were fetched" do
      block = insert(:block, consensus: true)
      prepared = %{hashes_by_number: %{block.number => to_string(block.hash)}, logs: []}

      with_table_locked("logs", fn ->
        assert Repo.transaction(fn -> Logs.apply(Repo, prepared) end) == {:ok, {:error, :locked}}
      end)
    end

    test "reports the age of the oldest queued height in seconds", %{block_fetcher: block_fetcher} do
      inserted_at = DateTime.add(DateTime.utc_now(), -100, :second)

      # no consensus block at the height, so nothing is processed
      :ok = Queue.enqueue(Repo, :logs, [1], %{inserted_at: inserted_at, updated_at: inserted_at})

      assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :done

      age = :prometheus_gauge.value(:deferred_import_queue_oldest_entry_age_seconds, [:logs])

      assert age >= 100 and age < 200
    end
  end

  describe "next_attempt/3" do
    test "starts the next batch immediately while the kind has more heights" do
      assert {0, 0} = DeferredImportQueue.next_attempt(:more, 3, 10_000)
    end

    test "waits for the interval when the queue is processed" do
      assert {10_000, 0} = DeferredImportQueue.next_attempt(:done, 3, 10_000)
    end

    test "backs off on failures up to 2 minutes and resets on success" do
      {delays, exponent} =
        Enum.map_reduce([:locked, :error, :locked, :locked, :locked, :locked], 0, fn result, exponent ->
          DeferredImportQueue.next_attempt(result, exponent, 10_000)
        end)

      assert delays == [20_000, 40_000, 80_000, 120_000, 120_000, 120_000]
      assert {10_000, 0} = DeferredImportQueue.next_attempt(:done, exponent, 10_000)
    end
  end

  describe "handle_info/2" do
    test "processes only the given kind and keeps the backoff of the other kinds", %{block_fetcher: block_fetcher} do
      initial_config = Application.get_env(:indexer, DeferredImportQueue) || []
      Application.put_env(:indexer, DeferredImportQueue, Keyword.merge(initial_config, interval: 0))
      on_exit(fn -> Application.put_env(:indexer, DeferredImportQueue, initial_config) end)

      # the logs table is locked, while the queue of the other kind is empty
      state = %DeferredImportQueue{block_fetcher: block_fetcher, backoff: %{logs: 3}, results: %{logs: :locked}}

      assert {:noreply, %DeferredImportQueue{backoff: backoff, results: results}} =
               DeferredImportQueue.handle_info({:process, :zilliqa_zrc2_tokens}, state)

      assert backoff == %{logs: 3, zilliqa_zrc2_tokens: 0}
      assert results == %{logs: :locked, zilliqa_zrc2_tokens: :done}
      assert_receive {:process, :zilliqa_zrc2_tokens}
      refute_received {:process, :logs}
    end
  end

  if Application.compile_env(:explorer, :chain_type) == :zilliqa do
    alias Explorer.Chain.SmartContract
    alias Explorer.Chain.Zilliqa.Zrc2.TokenTransfer, as: Zrc2TokenTransfer

    @zrc2_minted_event "0x845020906442ad0651b44a75d9767153912bfa586416784cf8ead41b37b1dbf5"

    describe "process_kind/2 on Zilliqa" do
      test "derives the ZRC-2 token transfers from the imported logs", %{block_fetcher: block_fetcher} do
        block = insert(:block, consensus: true)
        transaction = :transaction |> insert() |> with_block(block, index: 0)
        recipient_address_hash = to_string(insert(:address).hash)

        enqueue([block.number])

        minted_log =
          transaction
          |> log_json(block, 0)
          |> Map.merge(%{
            "data" => zrc2_event_data("Minted", recipient: recipient_address_hash, amount: "1000"),
            "topics" => [@zrc2_minted_event]
          })

        EthereumJSONRPC.Mox
        |> expect(:json_rpc, fn [%{id: id, method: "eth_getBlockByHash"}], _options ->
          {:ok, [%{id: id, jsonrpc: "2.0", result: block_json(block, [transaction_json(transaction, block)])}]}
        end)
        |> expect(:json_rpc, fn [%{id: id, method: "eth_getTransactionReceipt"}], _options ->
          {:ok, [%{id: id, jsonrpc: "2.0", result: receipt_json(transaction, block, [minted_log])}]}
        end)

        assert DeferredImportQueue.process_kind(:logs, block_fetcher) == :more

        # the derivation is queued with the logs import
        assert [%Queue{block_number: block_number, kind: :zilliqa_zrc2_tokens}] = Repo.all(Queue)
        assert block_number == block.number
        assert Repo.all(Zrc2TokenTransfer) == []

        assert DeferredImportQueue.process_kind(:zilliqa_zrc2_tokens, block_fetcher) == :more

        # the adapter of the ZRC-2 token is unknown, so the transfer waits for it
        # in `zilliqa_zrc2_token_transfers`
        assert [
                 %Zrc2TokenTransfer{
                   log_index: 0,
                   from_address_hash: from_address_hash,
                   to_address_hash: to_address_hash,
                   zrc2_address_hash: zrc2_address_hash,
                   amount: amount,
                   block_hash: block_hash
                 }
               ] = Repo.all(Zrc2TokenTransfer)

        assert to_string(from_address_hash) == SmartContract.burn_address_hash_string()
        assert to_string(to_address_hash) == recipient_address_hash
        assert zrc2_address_hash == transaction.to_address_hash
        assert Decimal.equal?(amount, 1000)
        assert block_hash == block.hash
        refute Repo.get!(Block, block.hash).refetch_needed
        assert Repo.all(Queue) == []

        assert DeferredImportQueue.process_kind(:zilliqa_zrc2_tokens, block_fetcher) == :done
      end
    end

    # The data of a Scilla event: a JSON object ABI-encoded as a string
    defp zrc2_event_data(event_name, params) do
      json =
        Utils.JSON.encode!(%{
          "_eventname" => event_name,
          "params" => Enum.map(params, fn {name, value} -> %{"vname" => to_string(name), "value" => value} end)
        })

      "0x" <> Base.encode16(ABI.TypeEncoder.encode([json], [:string]), case: :lower)
    end
  end

  defp enqueue(block_numbers), do: Queue.enqueue(Repo, :logs, block_numbers, Import.timestamps())

  defp block_json(block, transactions) do
    %{
      "author" => to_string(block.miner_hash),
      "difficulty" => "0x1",
      "extraData" => "0x",
      "gasLimit" => "0x69fe20",
      "gasUsed" => "0xc512",
      "hash" => to_string(block.hash),
      "logsBloom" => "0x" <> String.duplicate("0", 512),
      "miner" => to_string(block.miner_hash),
      "number" => EthereumJSONRPC.integer_to_quantity(block.number),
      "parentHash" => to_string(block.parent_hash),
      "receiptsRoot" => "0x" <> String.duplicate("0", 64),
      "sha3Uncles" => "0x" <> String.duplicate("0", 64),
      "size" => "0x2cf",
      "stateRoot" => "0x" <> String.duplicate("0", 64),
      "timestamp" => EthereumJSONRPC.integer_to_quantity(DateTime.to_unix(block.timestamp)),
      "totalDifficulty" => "0x1",
      "transactions" => transactions,
      "transactionsRoot" => "0x" <> String.duplicate("0", 64),
      "uncles" => []
    }
  end

  defp transaction_json(transaction, block) do
    %{
      "blockHash" => to_string(block.hash),
      "blockNumber" => EthereumJSONRPC.integer_to_quantity(block.number),
      "from" => to_string(transaction.from_address_hash),
      "gas" => "0x47b760",
      "gasPrice" => "0x174876e800",
      "hash" => to_string(transaction.hash),
      "input" => "0x",
      "nonce" => EthereumJSONRPC.integer_to_quantity(transaction.nonce),
      "r" => "0xa7f8f45cce375bb7af8750416e1b03e0473f93c256da2285d1134fc97a700e01",
      "s" => "0x1f87a076f13824f4be8963e3dffd7300dae64d5f23c9a062af0c6ead347c135f",
      "to" => to_string(transaction.to_address_hash),
      "transactionIndex" => "0x0",
      "v" => "0xbe",
      "value" => "0x0"
    }
  end

  defp receipt_json(transaction, block, logs) do
    %{
      "blockHash" => to_string(block.hash),
      "blockNumber" => EthereumJSONRPC.integer_to_quantity(block.number),
      "contractAddress" => nil,
      "cumulativeGasUsed" => "0xc512",
      "gasUsed" => "0xc512",
      "logs" => logs,
      "logsBloom" => "0x" <> String.duplicate("0", 512),
      "status" => "0x1",
      "transactionHash" => to_string(transaction.hash),
      "transactionIndex" => "0x0"
    }
  end

  # a block-level Celo log: its transaction hash is the hash of its block
  defp epoch_log_json(block, address_hash) do
    %{
      "address" => address_hash,
      "blockHash" => to_string(block.hash),
      "blockNumber" => EthereumJSONRPC.integer_to_quantity(block.number),
      "data" => "0x01",
      "logIndex" => "0x0",
      # GasPriceMinimumUpdated
      "topics" => ["0x6e53b2f8b69496c2a175588ad1326dbabe2f66df4d82f817aeca52e3474807fb"],
      "transactionHash" => to_string(block.hash),
      "transactionIndex" => "0x0"
    }
  end

  defp log_json(transaction, block, index) do
    %{
      "address" => to_string(transaction.to_address_hash),
      "blockHash" => to_string(block.hash),
      "blockNumber" => EthereumJSONRPC.integer_to_quantity(block.number),
      "data" => "0x01",
      "logIndex" => EthereumJSONRPC.integer_to_quantity(index),
      "topics" => ["0x600bcf04a13e752d1e3670a5a9f1c21177ca2a93c6f5391d4f1298d098097c22"],
      "transactionHash" => to_string(transaction.hash),
      "transactionIndex" => "0x0"
    }
  end
end
