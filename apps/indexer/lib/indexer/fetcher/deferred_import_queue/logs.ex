# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.DeferredImportQueue.Logs do
  @moduledoc """
  The step of `Indexer.Fetcher.DeferredImportQueue` for the `:logs` kind.

  Replaces the logs stored for the queued heights with the logs of their
  consensus blocks fetched from the node: the block import didn't insert the
  logs of these blocks, or didn't delete the logs of the blocks which lost
  consensus at these heights, because the `logs` table was locked.
  """

  use Utils.RuntimeEnvHelper, chain_type: [:explorer, :chain_type]

  import Ecto.Query, only: [from: 2]

  alias EthereumJSONRPC.Blocks
  alias Explorer.Chain.{Block, Import, Log}
  alias Explorer.Chain.Import.Runner.Logs, as: LogsRunner
  alias Explorer.Chain.Import.WriteLock
  alias Explorer.Repo
  alias Explorer.Utility.DeferredImportQueue
  alias Indexer.Block.Fetcher, as: BlockFetcher
  alias Indexer.Block.Fetcher.Receipts
  alias Indexer.Fetcher.Celo.EpochLogs, as: CeloEpochLogs
  alias Indexer.Transform.Blocks, as: TransformBlocks

  require Logger

  @timeout :timer.seconds(60)

  @typedoc """
  The data prepared for `apply/2`:
  - `hashes_by_number` - the consensus block hashes the logs are fetched for;
  - `logs` - the logs params of these blocks.
  """
  @type prepared :: %{hashes_by_number: %{non_neg_integer() => String.t()}, logs: [map()]}

  @doc """
  The table the step writes to.
  """
  @spec table() :: module()
  def table, do: Log

  @doc """
  Fetches the logs of the consensus blocks at the given heights from the node,
  outside of any transaction.

  The blocks are requested by the hashes of the consensus blocks stored in the
  DB. When the node doesn't know a block (`result: nil`), the stored block is
  from a stale fork: it is marked for refetch, and the height is left in the
  queue. Any other error of a block request fails the whole batch.

  A fetched block is marked for refetch and left in the queue in the same way
  when the data fetched for it doesn't match it (a transaction of the block has
  no receipt, or a receipt or a log has the hash of another block or none): its
  stored logs must not be replaced with the logs of another block. A transaction
  without a receipt doesn't fail the batch: the receipts of the other blocks are
  requested again without the transactions of its block.
  """
  @spec prepare([non_neg_integer()], BlockFetcher.t(module())) :: {:ok, prepared()} | {:error, term()}
  def prepare(block_numbers, %BlockFetcher{json_rpc_named_arguments: json_rpc_named_arguments} = block_fetcher) do
    hashes_by_number = consensus_hashes_by_number(Repo, block_numbers, false)

    if hashes_by_number == %{} do
      {:ok, %{hashes_by_number: %{}, logs: []}}
    else
      fetch_logs(hashes_by_number, block_fetcher, json_rpc_named_arguments)
    end
  end

  @doc """
  Replaces the logs of the prepared heights within the current transaction of
  `repo`.

  The consensus blocks of the heights are locked with `FOR SHARE` first, so that
  they can't lose consensus until the transaction ends, and the `logs` table
  after them, the same order as in `Explorer.Chain.Import.Runner.Logs`. The
  heights whose consensus block changed since `prepare/2` are skipped and stay in
  the queue.

  On Zilliqa, the processed heights are queued for the `:zilliqa_zrc2_tokens`
  kind in the same transaction, so that the ZRC-2 token transfers and adapters
  are derived from their logs.

  ## Returns
  - `{:ok, block_numbers}` - the processed heights.
  - `{:error, :locked}` - the `logs` table is locked again.
  - `{:error, reason}` - the logs import failed.
  """
  @spec apply(Ecto.Repo.t(), prepared()) :: {:ok, [non_neg_integer()]} | {:error, term()}
  def apply(_repo, %{hashes_by_number: hashes_by_number}) when hashes_by_number == %{}, do: {:ok, []}

  def apply(repo, %{hashes_by_number: hashes_by_number, logs: logs}) do
    current_hashes_by_number = consensus_hashes_by_number(repo, Map.keys(hashes_by_number), true)

    kept_hashes_by_number =
      Map.filter(hashes_by_number, fn {number, hash} -> Map.get(current_hashes_by_number, number) == hash end)

    if kept_hashes_by_number == %{} do
      {:ok, []}
    else
      with :ok <- lock_table(repo),
           {:ok, block_numbers} <- replace_logs(repo, kept_hashes_by_number, logs) do
        :ok = queue_derived_data(repo, block_numbers)
        {:ok, block_numbers}
      end
    end
  end

  defp lock_table(repo) do
    case WriteLock.acquire(repo, table(), nowait: true) do
      :ok -> :ok
      :locked -> {:error, :locked}
    end
  end

  defp fetch_logs(hashes_by_number, block_fetcher, json_rpc_named_arguments) do
    with {:ok, %Blocks{blocks_params: blocks_params, transactions_params: transactions_params, errors: errors}} <-
           EthereumJSONRPC.fetch_blocks_by_hash(Map.values(hashes_by_number), json_rpc_named_arguments),
         :ok <- check_block_errors(errors),
         fetched_hashes = MapSet.new(blocks_params, &normalize_hash(&1.hash)),
         {fetched_hashes_by_number, missing_hashes_by_number} =
           Map.split_with(hashes_by_number, fn {_number, hash} -> MapSet.member?(fetched_hashes, hash) end),
         :ok <- refetch_blocks(missing_hashes_by_number, "are unknown to the node"),
         {:ok, %{logs: receipt_logs, receipts: receipts}} <- fetch_receipts(block_fetcher, transactions_params),
         celo_epoch_logs =
           blocks_params |> TransformBlocks.transform_blocks() |> CeloEpochLogs.fetch(json_rpc_named_arguments),
         {valid_hashes_by_number, mismatched_hashes_by_number} =
           split_by_fetched_data(
             fetched_hashes_by_number,
             transactions_params,
             receipts,
             receipt_logs ++ celo_epoch_logs
           ),
         :ok <- refetch_blocks(mismatched_hashes_by_number, "don't match the receipts or logs fetched for them") do
      {:ok,
       %{
         hashes_by_number: valid_hashes_by_number,
         logs: BlockFetcher.maybe_set_new_log_index(receipt_logs) ++ celo_epoch_logs
       }}
    end
  end

  # The node returns `null` for the receipt of a transaction it doesn't have in
  # its canonical chain (e.g. the block is from a stale fork, which the node still
  # serves by hash), and such a receipt fails the whole receipts request. The
  # receipts are requested again without the transactions of its block, so
  # `split_by_fetched_data/4` marks the block for refetch as a block with a
  # transaction without a receipt, and the other blocks of the batch go on. Every
  # retry drops at least one block. Any other error fails the whole batch.
  defp fetch_receipts(block_fetcher, transactions_params) do
    with {:error, reasons} when is_list(reasons) <- Receipts.fetch(block_fetcher, transactions_params) do
      case Enum.flat_map(reasons, &null_receipt_block_number/1) do
        [] ->
          {:error, reasons}

        block_numbers ->
          transactions_params
          |> Enum.reject(&(&1.block_number in block_numbers))
          |> then(&fetch_receipts(block_fetcher, &1))
      end
    end
  end

  # The error of a `null` receipt of a transaction, or of `null` receipts of a
  # block requested by its number (`ETHEREUM_JSONRPC_RECEIPTS_BY_BLOCK=true`),
  # see `EthereumJSONRPC.Receipts`
  defp null_receipt_block_number(%{code: -32602, message: "Not Found", data: %{block_number: block_number}}),
    do: [block_number]

  defp null_receipt_block_number(%{code: -32602, message: "Not Found", data: block_number})
       when is_integer(block_number),
       do: [block_number]

  defp null_receipt_block_number(_reason), do: []

  # Splits the fetched blocks into the blocks the fetched receipts and logs match
  # and the other ones. They don't match a block when a transaction of the block
  # has no receipt, or a receipt or a log has the hash of another block: e.g. the
  # receipts are fetched by the block number (`ETHEREUM_JSONRPC_RECEIPTS_BY_BLOCK=true`),
  # as the Celo epoch logs are, from a node having another block at this height,
  # or a transaction got into another block. A receipt or a log without a block
  # hash (e.g. the receipt of a transaction the node considers pending) can't be
  # checked, so it doesn't match the block either.
  #
  # A receipt is related to the block of its transaction. The receipts of other
  # transactions are skipped: such a block is revealed by the missing receipts of
  # its own transactions. A log is related to the block of its transaction, a log
  # without one (a Celo epoch log) to its own block number.
  defp split_by_fetched_data(hashes_by_number, transactions_params, receipts, logs) do
    block_number_by_transaction_hash = Map.new(transactions_params, &{normalize_hash(&1.hash), &1.block_number})
    receipt_transaction_hashes = MapSet.new(receipts, &normalize_hash(&1.transaction_hash))

    numbers_without_receipts =
      transactions_params
      |> Enum.reject(&MapSet.member?(receipt_transaction_hashes, normalize_hash(&1.hash)))
      |> Enum.map(& &1.block_number)

    receipt_block_hashes =
      receipts
      |> Enum.map(&{Map.get(block_number_by_transaction_hash, normalize_hash(&1.transaction_hash)), &1.block_hash})
      |> Enum.reject(fn {number, _block_hash} -> is_nil(number) end)

    log_block_hashes =
      Enum.map(logs, fn log ->
        {Map.get(block_number_by_transaction_hash, normalize_hash(log.transaction_hash), log.block_number),
         log.block_hash}
      end)

    numbers_with_foreign_data =
      (receipt_block_hashes ++ log_block_hashes)
      |> Enum.reject(fn {number, block_hash} -> Map.get(hashes_by_number, number) == normalize_hash(block_hash) end)
      |> Enum.map(fn {number, _block_hash} -> number end)

    mismatched_numbers = MapSet.new(numbers_without_receipts ++ numbers_with_foreign_data)

    Map.split_with(hashes_by_number, fn {number, _hash} -> not MapSet.member?(mismatched_numbers, number) end)
  end

  # Only the blocks the node doesn't know (`result: nil`) are refetched. Any
  # other error of a block request may be transient, so the whole batch fails
  # and is retried with a backoff instead of a full refetch of its blocks.
  defp check_block_errors(errors) do
    case Enum.reject(errors, &match?(%{code: 404}, &1)) do
      [] -> :ok
      other_errors -> {:error, {:blocks, other_errors}}
    end
  end

  defp refetch_blocks(hashes_by_number, _reason) when hashes_by_number == %{}, do: :ok

  defp refetch_blocks(hashes_by_number, reason) do
    Logger.info(fn ->
      [
        "The consensus blocks ",
        inspect(hashes_by_number),
        " with deferred logs ",
        reason,
        ", marking them for refetch"
      ]
    end)

    Block.set_refetch_needed(Map.keys(hashes_by_number))
  end

  defp replace_logs(repo, hashes_by_number, logs) do
    block_numbers = Map.keys(hashes_by_number)

    {_count, _} = repo.delete_all(Log.delete_by_block_numbers_query(block_numbers), timeout: @timeout)

    logs_to_insert =
      Enum.filter(logs, fn log ->
        Map.get(hashes_by_number, log.block_number) == normalize_hash(log.block_hash)
      end)

    with {:ok, multi} <- Import.all_single_multi([LogsRunner], %{logs: %{params: logs_to_insert}}),
         {:ok, _} <- repo.transaction(multi, timeout: @timeout) do
      {:ok, block_numbers}
    else
      {:error, step, reason, _changes_so_far} -> {:error, {step, reason}}
      {:error, reason} -> {:error, reason}
    end
  end

  # On Zilliqa, the ZRC-2 token transfers and adapters are derived from the
  # imported logs by the `:zilliqa_zrc2_tokens` kind, see
  # `Indexer.Fetcher.DeferredImportQueue.ZilliqaZrc2Tokens`. The block fetcher
  # derives them only from the logs returned by its own import, so it skipped the
  # deferred logs, and a refetch of the blocks wouldn't help: their re-import
  # doesn't return the logs which are already stored. The heights are queued in
  # the transaction of the logs import, so the derivation can't be lost.
  defp queue_derived_data(repo, block_numbers) do
    if chain_type() == :zilliqa do
      DeferredImportQueue.enqueue(repo, :zilliqa_zrc2_tokens, block_numbers, Import.timestamps())
    else
      :ok
    end
  end

  # Returns the hashes (as lower case strings) of the consensus blocks at the given heights
  defp consensus_hashes_by_number(repo, block_numbers, lock?) do
    query =
      from(
        block in Block,
        where: block.number in ^block_numbers and block.consensus == true,
        select: {block.number, block.hash},
        # Enforce Block ShareLocks order (see docs: sharelocks.md)
        order_by: [asc: block.hash]
      )

    query = if lock?, do: from(block in query, lock: "FOR SHARE"), else: query

    query
    |> repo.all(timeout: @timeout)
    |> Map.new(fn {number, hash} -> {number, normalize_hash(hash)} end)
  end

  defp normalize_hash(hash), do: hash |> to_string() |> String.downcase()
end
