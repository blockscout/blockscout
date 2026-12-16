# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Plug.GraphQLSchemaIntrospection do
  @moduledoc """
  A plug that handles GraphQL introspection queries by returning a pre-computed
  schema.

  This plug intercepts GraphQL introspection queries and returns a cached JSON
  response of the schema, avoiding the need to recompute the introspection
  result for each request.

  The cached response is returned only for the standard introspection query: the single
  operation of the document is named `IntrospectionQuery` and selects the whole schema
  without aliases and directives. Versions of this query differ between GraphQL clients,
  so a few optional fields (such as descriptions) are not compared with the cached
  response. Any other query is executed as usual.

  GraphiQL does not send the `operationName` parameter, so it is not required.
  """
  import Plug.Conn
  alias Absinthe.Language.{Document, Field, Fragment, FragmentSpread, OperationDefinition}
  alias Absinthe.Phase.Parse
  alias Absinthe.Schema

  @operation_name "IntrospectionQuery"

  # The standard query has less than 300 tokens
  @token_limit 1_000

  # The fields which all versions of the standard introspection query select
  @required_fields MapSet.new(
                     ~w(__schema queryType mutationType types directives kind name fields args type isDeprecated
                        deprecationReason inputFields defaultValue interfaces enumValues possibleTypes ofType locations)
                   )

  @introspection_json BlockScoutWeb.GraphQL.Schema
                      |> Schema.introspect()
                      |> (case do
                            {:ok, data} -> Utils.JSON.encode!(data)
                            {:error, _} -> raise "Failed to introspect schema"
                          end)

  def init(opts), do: opts

  def call(conn, _opts) do
    if introspection_query?(conn.params) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, @introspection_json)
      |> halt()
    else
      conn
    end
  end

  defp introspection_query?(%{"operationName" => name}) when name not in [nil, "", @operation_name], do: false

  # The name is searched for first to parse only the queries which may match
  defp introspection_query?(%{"query" => query}) when is_binary(query) do
    with true <- String.contains?(query, @operation_name),
         {:ok, %{input: %Document{definitions: definitions}}} <- Parse.run(query, token_limit: @token_limit),
         {[%OperationDefinition{operation: :query, name: @operation_name, directives: []} = operation], fragments} <-
           Enum.split_with(definitions, &is_struct(&1, OperationDefinition)),
         true <- Enum.all?(fragments, &is_struct(&1, Fragment)),
         [%Field{name: "__schema"}] <- operation.selection_set.selections do
      nodes = Enum.flat_map([operation | fragments], &selected_nodes/1)

      Enum.all?(nodes, &plain_selection?/1) and
        MapSet.subset?(@required_fields, for(%Field{name: name} <- nodes, into: MapSet.new(), do: name))
    else
      _ -> false
    end
  end

  defp introspection_query?(_params), do: false

  defp selected_nodes(%{selection_set: %{selections: selections}}),
    do: Enum.flat_map(selections, &[&1 | selected_nodes(&1)])

  defp selected_nodes(_node), do: []

  defp plain_selection?(%Field{alias: nil, directives: []}), do: true
  defp plain_selection?(%FragmentSpread{directives: []}), do: true
  defp plain_selection?(_node), do: false
end
