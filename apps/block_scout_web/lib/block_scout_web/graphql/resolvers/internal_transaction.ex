# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Resolvers.InternalTransaction do
  @moduledoc false

  import Explorer.Chain, only: [hash_to_transaction: 2]

  alias Absinthe.Relay.Connection
  alias BlockScoutWeb.Chain
  alias Explorer.Chain.{Address, InternalTransaction, Transaction}
  alias Explorer.{GraphQL, PagingOptions}
  alias Indexer.Fetcher.OnDemand.InternalTransaction, as: InternalTransactionOnDemand

  def get_by(%{transaction_hash: transaction_hash, index: index} = args, _) do
    case hash_to_transaction(transaction_hash, api?: true) do
      {:ok, transaction} ->
        if InternalTransaction.present_in_db?(transaction.block_number) do
          GraphQL.get_internal_transaction(args)
        else
          options = [paging_options: %PagingOptions{page_size: index + 1}, api?: true]

          transaction
          |> InternalTransactionOnDemand.fetch_by_transaction(options)
          |> Enum.find(&(&1.index == index))
          # credo:disable-for-next-line Credo.Check.Refactor.Nesting
          |> case do
            nil -> {:error, "Internal transaction not found."}
            internal_transaction -> {:ok, internal_transaction}
          end
        end

      _ ->
        {:error, "Internal transaction not found."}
    end
  end

  def get_by(%Transaction{} = transaction, args, _) do
    transaction
    |> Chain.transaction_to_internal_transactions(options(args))
    |> Connection.from_list(args, options(args))
  end

  def get_by(%Address{hash: address_hash}, args, _) do
    connection_args = Map.take(args, [:after, :before, :first, :last])

    # One more internal transaction shows whether there is a next page
    with {:ok, offset, limit} <- Connection.offset_and_limit_for_query(connection_args, count_options(args)),
         {:ok, internal_transactions} <- GraphQL.address_to_internal_transactions(address_hash, limit + 1, offset) do
      internal_transactions
      |> Enum.take(limit)
      |> Connection.from_slice(
        offset,
        has_previous_page: offset > 0,
        has_next_page: length(internal_transactions) > limit
      )
    end
  end

  defp count_options(%{before: _}), do: []
  defp count_options(%{count: count}), do: [count: count]
  defp count_options(_), do: []

  defp options(%{before: _}), do: []

  defp options(%{count: count}), do: [paging_options: %PagingOptions{page_size: count}, api?: true]

  defp options(_), do: []
end
