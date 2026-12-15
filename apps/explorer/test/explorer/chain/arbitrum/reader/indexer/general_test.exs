# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Arbitrum.Reader.Indexer.GeneralTest do
  use Explorer.DataCase

  alias Explorer.Chain.Arbitrum.Reader.Indexer.General, as: ArbitrumGeneralReader

  describe "rollup_blocks_with_transactions_hashes/2" do
    test "returns empty map when given an empty list of block numbers" do
      assert ArbitrumGeneralReader.rollup_blocks_with_transactions_hashes([]) == %{}
      assert ArbitrumGeneralReader.rollup_blocks_with_transactions_hashes([], 10) == %{}
    end

    test "retrieves blocks with empty tx list when block has no transactions" do
      _b1 = insert(:block, number: 100)
      _b2 = insert(:block, number: 101)

      result = ArbitrumGeneralReader.rollup_blocks_with_transactions_hashes([100, 101], 1_000)

      assert result == %{100 => [], 101 => []}
    end

    test "chunks queries and combines results when block list exceeds chunk_size" do
      _b1 = insert(:block, number: 200)
      _b2 = insert(:block, number: 201)
      _b3 = insert(:block, number: 202)
      _b4 = insert(:block, number: 203)
      _b5 = insert(:block, number: 204)

      # Using chunk_size of 2 with 5 blocks forces 3 database query chunks
      result = ArbitrumGeneralReader.rollup_blocks_with_transactions_hashes([200, 201, 202, 203, 204], 2)

      assert Enum.sort(Map.keys(result)) == [200, 201, 202, 203, 204]
    end

    test "returns transaction hashes across multiple chunks" do
      block1 = insert(:block, number: 300)
      block2 = insert(:block, number: 301)
      tx1 = insert(:transaction, block: block1, block_number: block1.number)
      tx2 = insert(:transaction, block: block2, block_number: block2.number)

      result = ArbitrumGeneralReader.rollup_blocks_with_transactions_hashes([300, 301], 1)

      assert result[300] == [tx1.hash]
      assert result[301] == [tx2.hash]
    end

    test "ignores block numbers that do not exist in the database" do
      _b1 = insert(:block, number: 400)

      result = ArbitrumGeneralReader.rollup_blocks_with_transactions_hashes([400, 401, 402, 403], 2)

      assert result == %{400 => []}
    end

    test "deduplicates repeated block numbers across separate chunks" do
      block1 = insert(:block, number: 500)
      _b2 = insert(:block, number: 501)
      tx1 = insert(:transaction, block: block1, block_number: block1.number)

      # [500, 501, 500] with chunk_size 2 would span 2 chunks; deduplication ensures block 500 is only queried once
      result = ArbitrumGeneralReader.rollup_blocks_with_transactions_hashes([500, 501, 500], 2)

      assert result == %{500 => [tx1.hash], 501 => []}
    end
  end

  describe "rollup_block_transactions_for_receipts/1" do
    test "returns {:error, :block_not_found} when block does not exist" do
      assert ArbitrumGeneralReader.rollup_block_transactions_for_receipts(999_999) == {:error, :block_not_found}
    end

    test "returns {:ok, []} when block exists with no transactions" do
      _block = insert(:block, number: 600)

      assert ArbitrumGeneralReader.rollup_block_transactions_for_receipts(600) == {:ok, []}
    end

    test "returns {:ok, transactions} with hash and gas when block has transactions" do
      block = insert(:block, number: 601)
      tx = insert(:transaction, block: block, block_number: block.number)

      assert {:ok, [tx_data]} = ArbitrumGeneralReader.rollup_block_transactions_for_receipts(601)
      assert tx_data.hash == tx.hash
      assert tx_data.gas == tx.gas
    end
  end
end
