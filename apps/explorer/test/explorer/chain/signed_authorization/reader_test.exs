# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.SignedAuthorization.ReaderTest do
  use Explorer.DataCase

  alias Explorer.Chain.SignedAuthorization.Reader

  describe "blocks_with_missing_statuses_page/2" do
    test "returns unique blocks with missing statuses page by page" do
      blocks = Enum.map(1..3, &insert(:block, number: &1))

      Enum.each(blocks, fn block ->
        insert_authorization(block, nil)
        insert_authorization(block, nil)
      end)

      insert_authorization(insert(:block, number: 4), :ok)
      insert_authorization(insert(:block, number: 5, refetch_needed: true), nil)

      [entry_1, entry_2, entry_3] = Enum.map(blocks, &%{block_hash: &1.hash, block_number: &1.number})

      assert Reader.blocks_with_missing_statuses_page(nil, 2) == [entry_1, entry_2]
      assert Reader.blocks_with_missing_statuses_page(entry_2, 2) == [entry_3]
      assert Reader.blocks_with_missing_statuses_page(entry_3, 2) == []
    end
  end

  defp insert_authorization(block, status) do
    transaction = :transaction |> insert() |> with_block(block)
    insert(:signed_authorization, transaction: transaction, status: status)
  end
end
