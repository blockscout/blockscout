# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.PendingTransactionOperationTest do
  use Explorer.DataCase

  alias Explorer.Chain.PendingTransactionOperation

  describe "min_block_number/0" do
    test "returns nil when there are no pending transaction operations" do
      :transaction |> insert() |> with_block(insert(:block, number: 3))

      assert PendingTransactionOperation.min_block_number() == nil
    end

    test "returns the lowest block number of the transactions with pending operations" do
      for block_number <- [9, 4, 6] do
        transaction = :transaction |> insert() |> with_block(insert(:block, number: block_number))
        insert(:pending_transaction_operation, transaction_hash: transaction.hash)
      end

      # a transaction of a lower block without a pending operation
      :transaction |> insert() |> with_block(insert(:block, number: 2))

      assert PendingTransactionOperation.min_block_number() == 4
    end
  end

  describe "unfetched_transactions_page/3" do
    setup do
      initial_order = Application.get_env(:indexer, :internal_transactions_fetch_order)
      on_exit(fn -> Application.put_env(:indexer, :internal_transactions_fetch_order, initial_order) end)
    end

    test "splits transactions of the same block between pages" do
      hashes = insert_pending_transactions()

      Application.put_env(:indexer, :internal_transactions_fetch_order, :asc)
      assert collect_pages(nil) == hashes

      Application.put_env(:indexer, :internal_transactions_fetch_order, :desc)
      assert collect_pages(nil) == Enum.reverse(hashes)
    end

    test "does not include transactions without a block" do
      insert(:pending_transaction_operation, transaction_hash: insert(:transaction).hash)

      assert PendingTransactionOperation.unfetched_transactions_page(nil, 10) == []
    end
  end

  defp insert_pending_transactions do
    for number <- [10, 11], block = insert(:block, number: number), _ <- 1..3 do
      transaction = :transaction |> insert() |> with_block(block)
      insert(:pending_transaction_operation, transaction_hash: transaction.hash)
      transaction.hash
    end
  end

  defp collect_pages(last_transaction) do
    case PendingTransactionOperation.unfetched_transactions_page(last_transaction, 2) do
      [] -> []
      page -> Enum.map(page, & &1.hash) ++ collect_pages(List.last(page))
    end
  end
end
