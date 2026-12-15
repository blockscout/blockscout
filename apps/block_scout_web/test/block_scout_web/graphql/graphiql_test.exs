# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.GraphiQLTest do
  use BlockScoutWeb.ConnCase

  setup do
    graphql_config = Application.get_env(:block_scout_web, Api.GraphQL)
    Application.put_env(:block_scout_web, Api.GraphQL, Keyword.put(graphql_config, :rate_limit_disabled?, true))
    on_exit(fn -> Application.put_env(:block_scout_web, Api.GraphQL, graphql_config) end)
  end

  test "executes a query within the limits", %{conn: conn} do
    block = insert(:block)

    assert %{"data" => %{"block" => %{"number" => number}}} =
             conn
             |> post("/graphiql", query: "{ block(number: #{block.number}) { number } }")
             |> json_response(200)

    assert number == block.number
  end

  test "rejects a too complex query", %{conn: conn} do
    query = """
    {
      token_transfers(token_contract_address_hash: "#{insert(:address).hash}", first: 1000) {
        edges { node { amount } }
      }
    }
    """

    assert %{"errors" => [%{"message" => message} | _]} =
             conn |> post("/graphiql", query: query) |> json_response(200)

    assert message =~ "Field token_transfers is too complex"
  end

  test "rejects a query with too many tokens", %{conn: conn} do
    query = "{ block(number: 1) { #{String.duplicate("number ", 2000)} } }"

    assert %{"errors" => [%{"message" => message} | _]} =
             conn |> post("/graphiql", query: query) |> json_response(200)

    assert message =~ "Token limit exceeded"
  end

  # GraphiQL sends the introspection query without `operationName`
  for params <- [[], [operationName: "IntrospectionQuery"]] do
    test "returns the schema for the introspection query with params #{inspect(params)}", %{conn: conn} do
      # The aliases make the query exceed the complexity limit
      fields = Enum.map_join(1..100, " ", &"name#{&1}: name")
      params = [query: "\n  query IntrospectionQuery { __schema { types { #{fields} } } }"] ++ unquote(params)

      assert %{"data" => %{"__schema" => %{"types" => [_ | _]}}} =
               conn |> post("/graphiql", params) |> json_response(200)
    end
  end

  test "does not treat another operation as the introspection query", %{conn: conn} do
    block = insert(:block)
    query = "query IntrospectionQuery { __typename } query Other { block(number: #{block.number}) { number } }"

    assert %{"data" => %{"block" => %{"number" => _}}} =
             conn |> post("/graphiql", query: query, operationName: "Other") |> json_response(200)
  end
end
