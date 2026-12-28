# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.PendingBlockOperationTest do
  use Explorer.DataCase

  alias Explorer.Chain.PendingBlockOperation

  describe "unfetched_block_numbers_page/3" do
    setup do
      initial_order = Application.get_env(:indexer, :internal_transactions_fetch_order)
      on_exit(fn -> Application.put_env(:indexer, :internal_transactions_fetch_order, initial_order) end)
    end

    test "returns pages in the configured direction" do
      Enum.each(1..5, &insert_pending_block(&1))

      Application.put_env(:indexer, :internal_transactions_fetch_order, :asc)
      assert PendingBlockOperation.unfetched_block_numbers_page(nil, 2) == [1, 2]
      assert PendingBlockOperation.unfetched_block_numbers_page(2, 2) == [3, 4]
      assert PendingBlockOperation.unfetched_block_numbers_page(4, 2) == [5]
      assert PendingBlockOperation.unfetched_block_numbers_page(5, 2) == []

      Application.put_env(:indexer, :internal_transactions_fetch_order, :desc)
      assert PendingBlockOperation.unfetched_block_numbers_page(nil, 2) == [5, 4]
      assert PendingBlockOperation.unfetched_block_numbers_page(4, 2) == [3, 2]
    end

    test "returns only blocks with priority when requested" do
      insert_pending_block(1)
      insert_pending_block(2, priority: 1)

      assert PendingBlockOperation.unfetched_block_numbers_page(nil, 10, true) == [2]
    end
  end

  defp insert_pending_block(number, params \\ []) do
    block = insert(:block, number: number)
    insert(:pending_block_operation, [block_hash: block.hash, block_number: number] ++ params)
  end
end
