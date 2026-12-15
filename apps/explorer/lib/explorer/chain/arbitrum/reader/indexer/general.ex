# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Arbitrum.Reader.Indexer.General do
  @moduledoc """
    Provides general-purpose blockchain data reading functionality that is currently
    not available in other chain-agnostic modules under `Explorer.Chain.*`.

    While these functions are located in the Arbitrum namespace, they are
    implementation-agnostic and contain no Arbitrum-specific logic. They are
    candidates for relocation to a general blockchain reader module when similar
    functionality is needed for other chains.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Explorer.Chain.Block, as: FullBlock
  alias Explorer.Chain.Hash
  alias Explorer.Repo

  @default_chunk_size 1_000
  @query_timeout :timer.seconds(30)

  @doc """
    Retrieves rollup block numbers and their associated transaction hashes for each
    block number specified in the input list.

    Only `block.number` and `transaction.hash` are selected to avoid loading large
    transaction columns such as `input`. The query is chunked into bounded batches
    (default: 1,000 blocks) and falls back to half-sized chunks on
    `DBConnection.ConnectionError` (#14749).

    ## Parameters
    - `list_of_block_numbers`: A list of block numbers to retrieve.
    - `chunk_size`: Optional maximum number of blocks per database query chunk. Defaults to 1,000.
    - `timeout`: Optional Ecto query timeout in milliseconds. Defaults to 30 seconds.

    ## Returns
    - A map from block number to a list of transaction hashes (`[]` when a block has no
      transactions). Block numbers not found in the database are omitted.
  """
  @spec rollup_blocks_with_transactions_hashes(
          [FullBlock.block_number()],
          pos_integer(),
          timeout()
        ) :: %{FullBlock.block_number() => [Hash.Full.t()]}
  def rollup_blocks_with_transactions_hashes(
        list_of_block_numbers,
        chunk_size \\ @default_chunk_size,
        timeout \\ @query_timeout
      )

  def rollup_blocks_with_transactions_hashes([], _chunk_size, _timeout), do: %{}

  def rollup_blocks_with_transactions_hashes(list_of_block_numbers, chunk_size, timeout)
      when is_integer(chunk_size) and chunk_size > 0 do
    list_of_block_numbers
    |> Enum.uniq()
    |> Enum.chunk_every(chunk_size)
    |> Enum.flat_map(&fetch_rollup_blocks_chunk_with_fallback(&1, timeout))
    |> Enum.reduce(%{}, fn {block_number, tx_hash}, acc ->
      case tx_hash do
        nil -> Map.put_new(acc, block_number, [])
        hash -> Map.update(acc, block_number, [hash], &[hash | &1])
      end
    end)
  end

  defp fetch_rollup_blocks_chunk_with_fallback(chunk, timeout) do
    query =
      from(
        block in FullBlock,
        left_join: tx in assoc(block, :transactions),
        where: block.number in ^chunk,
        select: {block.number, tx.hash}
      )

    Repo.all(query, timeout: timeout)
  rescue
    exception in DBConnection.ConnectionError ->
      if length(chunk) > 1 do
        next_chunk_size = div(length(chunk), 2)

        Logger.warning(fn ->
          "DBConnection.ConnectionError while fetching #{length(chunk)} rollup blocks " <>
            "(consider lowering INDEXER_ARBITRUM_DB_ROLLUP_BLOCKS_CHUNK_SIZE); " <>
            "retrying with chunk size #{next_chunk_size}"
        end)

        chunk
        |> Enum.chunk_every(next_chunk_size)
        |> Enum.flat_map(&fetch_rollup_blocks_chunk_with_fallback(&1, timeout))
      else
        reraise exception, __STACKTRACE__
      end
  end

  @doc """
    Retrieves transaction hashes and gas values for a single rollup block, preserving
    the distinction between a missing block and a block with zero transactions.

    ## Parameters
    - `block_number`: The rollup block number to query.
    - `timeout`: Optional Ecto query timeout in milliseconds. Defaults to 30 seconds.

    ## Returns
    - `{:ok, transactions}` where each item is `%{hash: Hash.Full.t(), gas: Decimal.t() | non_neg_integer()}`
      (empty list when the block exists with no transactions).
    - `{:error, :block_not_found}` when no block with `block_number` exists in the database.
  """
  @spec rollup_block_transactions_for_receipts(FullBlock.block_number(), timeout()) ::
          {:ok, [%{hash: Hash.Full.t(), gas: any()}]} | {:error, :block_not_found}
  def rollup_block_transactions_for_receipts(block_number, timeout \\ @query_timeout) do
    query =
      from(
        block in FullBlock,
        left_join: tx in assoc(block, :transactions),
        where: block.number == ^block_number,
        select: {tx.hash, tx.gas}
      )

    case Repo.all(query, timeout: timeout) do
      [] ->
        {:error, :block_not_found}

      rows ->
        transactions =
          rows
          |> Enum.reject(fn {hash, _gas} -> is_nil(hash) end)
          |> Enum.map(fn {hash, gas} -> %{hash: hash, gas: gas} end)

        {:ok, transactions}
    end
  end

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
    query =
      from(block in FullBlock,
        where:
          block.number >= ^start_block_number and block.number <= ^end_block_number and block.consensus == true and
            (is_nil(block.send_count) or is_nil(block.send_root) or is_nil(block.l1_block_number)),
        select: block.number
      )

    Repo.all(query)
  end
end
