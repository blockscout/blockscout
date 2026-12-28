# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Beacon.ReaderTest do
  use Explorer.DataCase

  alias Explorer.Chain.Beacon.Reader

  if Application.compile_env(:explorer, :chain_type) == :ethereum do
    doctest Reader

    describe "missed_blob_transactions_timestamps_page/4" do
      test "returns unique timestamps of blocks with missing blobs page by page" do
        blocks =
          Enum.map(1..3, &insert(:block, timestamp: DateTime.from_unix!(1_700_000_000 + &1, :second)))

        Enum.each(blocks, &insert_blob_transaction(&1, [blob_hash(), blob_hash()]))

        blob = insert(:blob)
        insert_blob_transaction(insert(:block), [blob.hash])

        block_number_2 = Enum.at(blocks, 1).number
        [timestamp_1, timestamp_2, timestamp_3] = Enum.map(blocks, & &1.timestamp)

        assert_timestamps(Reader.missed_blob_transactions_timestamps_page(nil, 2, nil, nil), [timestamp_1, timestamp_2])
        assert_timestamps(Reader.missed_blob_transactions_timestamps_page(timestamp_2, 2, nil, nil), [timestamp_3])

        assert_timestamps(Reader.missed_blob_transactions_timestamps_page(nil, 10, block_number_2, block_number_2), [
          timestamp_2
        ])
      end

      defp insert_blob_transaction(block, blob_hashes) do
        transaction = :transaction |> insert(type: 3) |> with_block(block)
        insert(:blob_transaction, hash: transaction.hash, blob_versioned_hashes: blob_hashes)
      end

      defp blob_hash, do: build(:blob).hash

      defp assert_timestamps(actual, expected) do
        assert Enum.map(actual, &DateTime.to_unix/1) == Enum.map(expected, &DateTime.to_unix/1)
      end
    end
  end
end
