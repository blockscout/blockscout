# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Arbitrum.Utils.Db.Common do
  @moduledoc """
    Provides chain-agnostic database utility functions for block-related operations.

    This module contains general-purpose functions for querying data that are not
    specific to Arbitrum and can be used across different blockchain implementations.
    Functions in this module operate only on common database table shared across all
    chain types.

    Note: Consider relocating these functions to a more general utility module if they
    are needed by non-Arbitrum fetchers, as their current placement in the Arbitrum
    namespace may be misleading.
  """

  alias Explorer.Chain.Arbitrum.Reader.Indexer.General, as: ArbitrumReader
  alias Explorer.Chain.Block, as: FullBlock
  alias Explorer.Chain.Block.Reader.General, as: BlockGeneralReader
  alias Explorer.Utility.MissingBlockRange

  @doc """
    Determines whether a given range of block numbers has been fully indexed without any missing blocks.

    ## Parameters
    - `start_block`: The starting block number of the range to check for completeness in indexing.
    - `end_block`: The ending block number of the range.

    ## Returns
    - `true` if the entire range from `start_block` to `end_block` is indexed and contains no missing
      blocks, indicating no intersection with missing block ranges; `false` otherwise.
  """
  @spec indexed_blocks?(FullBlock.block_number(), FullBlock.block_number()) :: boolean()
  def indexed_blocks?(start_block, end_block)
      when is_integer(start_block) and start_block >= 0 and
             is_integer(end_block) and start_block <= end_block do
    is_nil(MissingBlockRange.intersects_with_range(start_block, end_block))
  end

  @doc """
    Retrieves the block number for the closest block immediately after a given timestamp.

    ## Parameters
    - `timestamp`: The `DateTime` timestamp for which the closest subsequent block number is sought.

    ## Returns
    - `{:ok, block_number}` where `block_number` is the number of the closest block that occurred
      after the specified timestamp.
    - `{:error, :not_found}` if no block is found after the specified timestamp.
  """
  @spec closest_block_after_timestamp(DateTime.t()) :: {:error, :not_found} | {:ok, FullBlock.block_number()}
  def closest_block_after_timestamp(timestamp) do
    BlockGeneralReader.timestamp_to_block_number(timestamp, :after, false, true)
  end

  @default_db_chunk_size 1_000

  @doc """
    Retrieves rollup block numbers and their associated transaction hashes for each block
    number specified in the input list.

    ## Parameters
    - `list_of_block_numbers`: A list of block numbers to retrieve.
    - `chunk_size`: Optional maximum number of blocks per database query chunk. Defaults to 1,000.

    ## Returns
    - A map from block number to a list of transaction hashes.
  """
  @spec rollup_blocks_with_transactions_hashes([FullBlock.block_number()], pos_integer()) :: %{
          FullBlock.block_number() => [Explorer.Chain.Hash.Full.t()]
        }
  def rollup_blocks_with_transactions_hashes(list_of_block_numbers, chunk_size \\ @default_db_chunk_size),
    do: ArbitrumReader.rollup_blocks_with_transactions_hashes(list_of_block_numbers, chunk_size)

  @doc """
    Retrieves transaction hashes and gas values for a single rollup block.

    ## Parameters
    - `block_number`: The rollup block number to query.

    ## Returns
    - `{:ok, transactions}` when the block exists.
    - `{:error, :block_not_found}` when the block does not exist.
  """
  @spec rollup_block_transactions_for_receipts(FullBlock.block_number()) ::
          {:ok, [%{hash: Explorer.Chain.Hash.Full.t(), gas: any()}]} | {:error, :block_not_found}
  def rollup_block_transactions_for_receipts(block_number),
    do: ArbitrumReader.rollup_block_transactions_for_receipts(block_number)

  @doc """
    Retrieves block numbers within a range that are missing Arbitrum-specific fields.

    Identifies rollup blocks that lack one or more of the following fields:
    `send_count`, `send_root`, or `l1_block_number`.

    ## Parameters
    - `start_block_number`: The lower bound of the block range to check.
    - `end_block_number`: The upper bound of the block range to check.

    ## Returns
    - A list of block numbers that are missing one or more required fields.
  """
  @spec blocks_with_missing_fields(FullBlock.block_number(), FullBlock.block_number()) :: [FullBlock.block_number()]
  def blocks_with_missing_fields(start_block_number, end_block_number) do
    ArbitrumReader.blocks_with_missing_fields(start_block_number, end_block_number)
  end
end
