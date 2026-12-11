# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.DeferredImportQueue.ZilliqaZrc2Tokens do
  @moduledoc """
  The step of `Indexer.Fetcher.DeferredImportQueue` for the
  `:zilliqa_zrc2_tokens` kind (Zilliqa only).

  Derives the ZRC-2 token transfers and adapters from the logs which
  `Indexer.Fetcher.DeferredImportQueue.Logs` imported at the queued heights.
  The heights are removed from the queue only after the derivation succeeds, so
  a failed derivation is retried. A height is derived again if the indexer
  stops between the derivation and the removal, which is harmless: the
  derivation upserts its data.
  """

  alias Explorer.Chain.Log
  alias Indexer.Block.Fetcher, as: BlockFetcher
  alias Indexer.Fetcher.Zilliqa.Zrc2Tokens

  @doc """
  The table the step reads the logs from: the derivation must not wait for the
  table while it is locked.
  """
  @spec table() :: module()
  def table, do: Log

  @doc """
  Derives the ZRC-2 token transfers and adapters of the given heights from the
  logs stored in the DB, outside of any transaction: the derivation imports
  its data with its own transactions and then requests the related token data
  asynchronously, like the block fetcher does.
  """
  @spec prepare([non_neg_integer()], BlockFetcher.t(module())) :: {:ok, [non_neg_integer()]}
  def prepare(block_numbers, _block_fetcher) do
    Enum.each(block_numbers, &Zrc2Tokens.fetch_block_zrc2_token_transfers_and_adapters(&1, __MODULE__))

    {:ok, block_numbers}
  end

  @doc """
  Writes nothing: the derived data is imported by `prepare/2`, so the heights
  are only removed from the queue.
  """
  @spec apply(Ecto.Repo.t(), [non_neg_integer()]) :: {:ok, [non_neg_integer()]}
  def apply(_repo, block_numbers), do: {:ok, block_numbers}
end
