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

  @introspection_query [:code.priv_dir(:absinthe), "graphql", "introspection.graphql"] |> Path.join() |> File.read!()

  # GraphiQL sends the introspection query without `operationName`
  for params <- [[], [operationName: "IntrospectionQuery"]] do
    test "returns the schema for the introspection query with params #{inspect(params)}", %{conn: conn} do
      params = [query: "\n  " <> @introspection_query] ++ unquote(params)

      assert %{"data" => %{"__schema" => %{"types" => [_ | _]}}} =
               conn |> post("/graphiql", params) |> json_response(200)
    end
  end

  for path <- ["/graphiql", "/api/v1/graphql"], params <- [[], [operationName: "IntrospectionQuery"]] do
    describe "#{path} with params #{inspect(params)} executes a query named as the introspection one" do
      test "which selects another field", %{conn: conn} do
        block = insert(:block)
        query = "query IntrospectionQuery { block(number: #{block.number}) { number } }"

        assert execute(conn, unquote(path), [query: query] ++ unquote(params)) ==
                 %{"data" => %{"block" => %{"number" => block.number}}}
      end

      test "which selects a part of the schema", %{conn: conn} do
        query = "query IntrospectionQuery { __schema { queryType { name } } }"

        assert execute(conn, unquote(path), [query: query] ++ unquote(params)) ==
                 %{"data" => %{"__schema" => %{"queryType" => %{"name" => "RootQueryType"}}}}
      end

      test "which uses an alias", %{conn: conn} do
        query = "query IntrospectionQuery { schema: __schema { queryType { title: name } } }"

        assert execute(conn, unquote(path), [query: query] ++ unquote(params)) ==
                 %{"data" => %{"schema" => %{"queryType" => %{"title" => "RootQueryType"}}}}
      end

      test "which selects another field next to the whole schema", %{conn: conn} do
        query = String.replace(@introspection_query, "__schema {", "block(number: -1) { number } __schema {")
        params = [query: query] ++ unquote(params)

        # The query is too complex to be executed, so it did not get the cached schema
        assert %{"errors" => [_ | _]} = execute(conn, unquote(path), params)
      end

      test "which is malformed", %{conn: conn} do
        params = [query: "query IntrospectionQuery { __schema {"] ++ unquote(params)
        assert %{"errors" => [_ | _]} = execute(conn, unquote(path), params)
      end
    end
  end

  defp execute(conn, path, params) do
    conn = post(conn, path, params)
    assert conn.status in [200, 400]
    Utils.JSON.decode!(conn.resp_body)
  end

  test "does not treat another operation as the introspection query", %{conn: conn} do
    block = insert(:block)
    query = "query IntrospectionQuery { __typename } query Other { block(number: #{block.number}) { number } }"

    assert %{"data" => %{"block" => %{"number" => _}}} =
             conn |> post("/graphiql", query: query, operationName: "Other") |> json_response(200)
  end
end
