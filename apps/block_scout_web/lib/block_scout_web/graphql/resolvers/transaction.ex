# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Resolvers.Transaction do
  @moduledoc false

  alias Absinthe.Relay.Connection
  alias Explorer.Chain.{Address, TokenTransfer, Transaction}
  alias Explorer.{GraphQL, Repo}

  def get_by(_, %{hash: hash}, _),
    do: GraphQL.get_transaction_by_hash(hash)

  def get_by(%Address{hash: address_hash}, args, _) do
    connection_args = Map.take(args, [:after, :before, :first, :last])

    # `Connection.from_query/4` is not used because the query needs the limit and the offset in its subqueries
    with {:ok, offset, limit} <- Connection.offset_and_limit_for_query(connection_args, options(args)) do
      # One more transaction shows whether there is a next page
      transactions =
        address_hash
        |> GraphQL.address_to_transactions_query(args.order, limit + 1, offset)
        |> Repo.replica().all()

      transactions
      |> Enum.take(limit)
      |> Connection.from_slice(offset, has_previous_page: offset > 0, has_next_page: length(transactions) > limit)
    end
  end

  def get_by(%TokenTransfer{transaction_hash: hash}, _, _),
    do: GraphQL.get_transaction_by_hash(hash)

  @doc """
  Resolves the nonce and signature fields of a transaction.

  Returns `nil` for OP Stack post-exec transactions, which have neither a nonce nor a signature.
  """
  @spec get_signed_field(Transaction.t(), map(), Absinthe.Resolution.t()) :: {:ok, any()}
  def get_signed_field(%Transaction{} = transaction, _, %{definition: %{schema_node: %{identifier: field}}}) do
    if Transaction.op_stack_post_exec_transaction?(transaction) do
      {:ok, nil}
    else
      {:ok, Map.get(transaction, field)}
    end
  end

  defp options(%{before: _}), do: []

  defp options(%{count: count}), do: [count: count]

  defp options(_), do: []
end
