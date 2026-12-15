# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Plug.GraphQLSchemaIntrospection do
  @moduledoc """
  A plug that handles GraphQL introspection queries by returning a pre-computed
  schema.

  This plug intercepts GraphQL introspection queries and returns a cached JSON
  response of the schema, avoiding the need to recompute the introspection
  result for each request.

  The query is recognized by the `IntrospectionQuery` operation name. GraphiQL does
  not send the `operationName` parameter, so without it the name is taken from the
  query itself.
  """
  import Plug.Conn
  alias Absinthe.Schema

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

  defp introspection_query?(%{"operationName" => name}) when name not in [nil, ""], do: name == "IntrospectionQuery"

  defp introspection_query?(%{"query" => query}) when is_binary(query),
    do: query =~ ~r/\A\s*query\s+IntrospectionQuery\b/

  defp introspection_query?(_params), do: false
end
