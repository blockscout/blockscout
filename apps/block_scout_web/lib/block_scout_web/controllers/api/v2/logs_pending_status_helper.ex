# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.LogsPendingStatusHelper do
  @moduledoc """
  Helpers for calculating whether the logs API responses should report that
  the logs within the requested scope are not yet processed: the block import
  deferred them while the `logs` table was locked (see
  `Explorer.Utility.DeferredImportQueue`).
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
  A pending transaction (without a block) has no deferred logs.
  """
  @spec transaction_logs_pending?(non_neg_integer() | nil) :: boolean()
  def transaction_logs_pending?(nil), do: false

  def transaction_logs_pending?(block_number) do
    DeferredImportQueue.block_numbers_pending?(:logs, [block_number], @api_true)
  end

  @doc """
  Checks whether the scope of a page of the address logs contains heights with
  not yet processed logs.

  - an empty page carries no block range, so the whole queue is checked;
  - the first page reaches the chain head, so everything from the lowest block
    of the page is checked;
  - the following pages check the block range of the page.
  """
  @spec address_logs_pending?(list(), PagingOptions.t() | nil) :: boolean()
  def address_logs_pending?(logs, paging_options) do
    {min_block_number, max_block_number} = block_range_to_check(logs, paging_options)

    block_range_pending?(min_block_number, max_block_number)
  end

  @doc """
  Checks whether any height within the given block range has not yet processed
  logs. A `nil` bound means the range is not bounded from that side.
  """
  @spec block_range_pending?(non_neg_integer() | nil, non_neg_integer() | nil) :: boolean()
  def block_range_pending?(from_block, to_block) do
    DeferredImportQueue.block_range_pending?(:logs, from_block, to_block, @api_true)
  end

  defp block_range_to_check(logs, paging_options) do
    case logs |> Enum.map(& &1.block_number) |> Enum.reject(&is_nil/1) do
      [] ->
        {nil, nil}

      block_numbers ->
        {min_block_number, max_block_number} = Enum.min_max(block_numbers)

        if first_page?(paging_options) do
          {min_block_number, nil}
        else
          {min_block_number, max_block_number}
        end
    end
  end

  defp first_page?(%PagingOptions{key: nil}), do: true
  defp first_page?(nil), do: true
  defp first_page?(_paging_options), do: false
end
