# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Resolvers.Log do
  @moduledoc false

  alias Absinthe.Relay.Connection
  alias Explorer.Chain.{Address, Transaction}
  alias Explorer.{GraphQL, Repo}

  def get_by(%{block_number: _, index: _, transaction_hash: _} = args, _), do: GraphQL.get_log(args)

  def get_by(%Address{hash: address_hash}, args, _) do
    connection_args = Map.take(args, [:after, :before, :first, :last])

    # One more log shows whether there is a next page
    with {:ok, offset, limit} <- Connection.offset_and_limit_for_query(connection_args, options(args)),
         {:ok, logs} <- GraphQL.address_to_logs(address_hash, limit + 1, offset) do
      logs
      |> Enum.take(limit)
      |> Connection.from_slice(offset, has_previous_page: offset > 0, has_next_page: length(logs) > limit)
    end
  end

  def get_by(%Transaction{} = transaction, args, _) do
    connection_args = Map.take(args, [:after, :before, :first, :last])

    with :ok <- GraphQL.check_logs_processed(transaction.block_number) do
      transaction
      |> GraphQL.transaction_to_logs_query()
      |> Connection.from_query(
        fn query -> query |> Repo.replica().all() |> GraphQL.prepare_logs() end,
        connection_args,
        options(args)
      )
    end
  end

  defp options(%{before: _}), do: []

  defp options(%{count: count}), do: [count: count]

  defp options(_), do: []
end
