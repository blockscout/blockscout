# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.LogsPendingStatusHelper do
  @moduledoc """
  Helpers for calculating whether the logs API responses should report that
  the logs within the requested scope are not yet processed: the block import
  deferred them while the `logs` table was locked (see
  `Explorer.Utility.DeferredImportQueue`).

  The logs stored at these heights are not returned: they may be left from a
  block that lost consensus, and are matched to the transactions of the current
  block by their position.

  The queue is read before the logs: the deferred logs imported between the two
  reads are then reported as not yet processed, while the opposite order would
  report a response missing them as complete.
  """

  alias Explorer.PagingOptions
  alias Explorer.Utility.DeferredImportQueue

  @api_true [api?: true]

  @doc """
  Returns the standard message used when the logs are not yet processed.
  """
  @spec pending_message() :: String.t()
  def pending_message, do: DeferredImportQueue.pending_message(:logs)

  @doc """
  Checks whether the logs of the block of a transaction are not yet processed.
  A transaction without a block (pending, or dropped from its block by a reorg)
  has no logs, so it has no deferred logs either.
  """
  @spec transaction_logs_pending?(non_neg_integer() | nil) :: boolean()
  def transaction_logs_pending?(nil), do: false

  def transaction_logs_pending?(block_number) do
    DeferredImportQueue.block_numbers_pending?(:logs, [block_number], @api_true)
  end

  @doc """
  Returns the highest height with not yet processed logs which may belong to
  the scope of the requested page of the address logs: below the cursor of the
  page, including the cursor block when the cursor index is positive (the page
  then contains the logs of this block with lower indices), any height on the
  first page. `nil` means there is no such height, as for the `{0, 0}` cursor,
  whose page is empty.

  It is read before the page, see the module docs, and the page is checked with
  `address_logs_pending?/3` once it is read.
  """
  @spec highest_pending_block_number(PagingOptions.t() | nil) :: non_neg_integer() | nil
  def highest_pending_block_number(%PagingOptions{key: {0, 0}}), do: nil

  def highest_pending_block_number(paging_options) do
    DeferredImportQueue.highest_block_number(:logs, max_block_number(paging_options), @api_true)
  end

  @doc """
  Checks whether the scope of a page of the address logs contains a height with
  not yet processed logs, given `highest_pending_block_number/1` read before
  the page.

  The scope spans from the cursor of the page (the chain head on the first
  page), see `highest_pending_block_number/1`, down to the lowest block of the
  page, or down to the genesis on the last page: the logs of the heights below
  its lowest block would belong to it.
  """
  @spec address_logs_pending?(non_neg_integer() | nil, list(), map() | nil) :: boolean()
  def address_logs_pending?(nil, _logs, _next_page_params), do: false

  def address_logs_pending?(_highest_pending_block_number, _logs, nil), do: true

  def address_logs_pending?(highest_pending_block_number, logs, _next_page_params) do
    highest_pending_block_number >= logs |> Enum.map(& &1.block_number) |> Enum.min()
  end

  @doc """
  Checks whether any height within the given block range has not yet processed
  logs. A `nil` bound means the range is not bounded from that side.
  """
  @spec block_range_pending?(non_neg_integer() | nil, non_neg_integer() | nil) :: boolean()
  def block_range_pending?(from_block, to_block) do
    DeferredImportQueue.block_range_pending?(:logs, from_block, to_block, @api_true)
  end

  # The highest height of the page of the address logs with the given
  # `{block_number, index}` cursor: the page starts right below the cursor, so
  # it contains the logs of the cursor block with lower indices, if any, see
  # `Explorer.Chain.address_to_logs/3`
  defp max_block_number(%PagingOptions{key: {block_number, 0}}), do: block_number - 1
  defp max_block_number(%PagingOptions{key: {block_number, _index}}), do: block_number
  defp max_block_number(_paging_options), do: nil
end
