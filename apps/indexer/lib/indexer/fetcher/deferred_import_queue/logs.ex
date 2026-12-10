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
  alias Explorer.Repo
  alias Indexer.Block.Fetcher, as: BlockFetcher
  alias Indexer.Block.Fetcher.Receipts
  alias Indexer.Fetcher.Celo.EpochLogs, as: CeloEpochLogs
  alias Indexer.Fetcher.Zilliqa.Zrc2Tokens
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
  `repo`, which must already hold the `logs` table lock.

  The consensus blocks of the heights are locked with `FOR SHARE` first (the
  same order as in the block import: blocks, then logs), so that they can't
  lose consensus until the transaction ends. The heights whose consensus block
  changed since `prepare/2` are skipped and stay in the queue.

  ## Returns
  - `{:ok, block_numbers}` - the processed heights.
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
      replace_logs(repo, kept_hashes_by_number, logs)
    end
  end

  @doc """
  Runs the actions required after the logs of the given heights are committed.

  On Zilliqa, the ZRC-2 token transfers and adapters are derived from the
  committed logs. The block fetcher derives them only from the logs returned by
  its own import, so it skipped the deferred logs, and a refetch of the blocks
  wouldn't help: their re-import doesn't return the logs which are already
  stored.
  """
  @spec after_commit([non_neg_integer()]) :: :ok
  def after_commit([]), do: :ok

  def after_commit(block_numbers) do
    if chain_type() == :zilliqa do
      Enum.each(block_numbers, &Zrc2Tokens.fetch_block_zrc2_token_transfers_and_adapters(&1, __MODULE__))
    end

    :ok
  end

  defp fetch_logs(hashes_by_number, block_fetcher, json_rpc_named_arguments) do
    with {:ok, %Blocks{blocks_params: blocks_params, transactions_params: transactions_params, errors: errors}} <-
           EthereumJSONRPC.fetch_blocks_by_hash(Map.values(hashes_by_number), json_rpc_named_arguments),
         :ok <- check_block_errors(errors),
         fetched_hashes = MapSet.new(blocks_params, &normalize_hash(&1.hash)),
         {fetched_hashes_by_number, missing_hashes_by_number} =
           Map.split_with(hashes_by_number, fn {_number, hash} -> MapSet.member?(fetched_hashes, hash) end),
         :ok <- refetch_missing_blocks(missing_hashes_by_number),
         {:ok, %{logs: receipt_logs}} <- Receipts.fetch(block_fetcher, transactions_params) do
      celo_epoch_logs =
        blocks_params
        |> TransformBlocks.transform_blocks()
        |> CeloEpochLogs.fetch(json_rpc_named_arguments)

      {:ok,
       %{
         hashes_by_number: fetched_hashes_by_number,
         logs: BlockFetcher.maybe_set_new_log_index(receipt_logs) ++ celo_epoch_logs
       }}
    end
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

  defp refetch_missing_blocks(missing_hashes_by_number) when missing_hashes_by_number == %{}, do: :ok

  defp refetch_missing_blocks(missing_hashes_by_number) do
    block_numbers = Map.keys(missing_hashes_by_number)

    Logger.info(fn ->
      [
        "The node doesn't have the consensus blocks ",
        inspect(missing_hashes_by_number),
        " with deferred logs, marking them for refetch"
      ]
    end)

    Block.set_refetch_needed(block_numbers)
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
