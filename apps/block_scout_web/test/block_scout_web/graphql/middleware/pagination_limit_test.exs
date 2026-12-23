# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Middleware.PaginationLimitTest do
  use BlockScoutWeb.ConnCase
  use Utils.CompileTimeEnvHelper, chain_identity: [:explorer, :chain_identity]

  alias Absinthe.Relay.Connection

  @max_offset 3

  @root_query """
  query ($hash: AddressHash!, $first: Int, $last: Int, $count: Int, $after: String, $before: String) {
    token_transfers(
      token_contract_address_hash: $hash, first: $first, last: $last, count: $count, after: $after, before: $before
    ) {
      edges { node { transaction_hash } }
    }
  }
  """

  setup do
    graphql_config = Application.get_env(:block_scout_web, Api.GraphQL)

    Application.put_env(
      :block_scout_web,
      Api.GraphQL,
      Keyword.merge(graphql_config, max_offset: @max_offset, rate_limit_disabled?: true)
    )

    on_exit(fn -> Application.put_env(:block_scout_web, Api.GraphQL, graphql_config) end)
  end

  describe "token_transfers" do
    setup do
      token_address = insert(:contract_address)

      newest_first =
        for _ <- 1..6 do
          transaction = :transaction |> insert() |> with_block(insert(:block))

          insert(:token_transfer,
            transaction: transaction,
            block_number: transaction.block_number,
            token_contract_address: token_address
          )

          to_string(transaction.hash)
        end
        |> Enum.reverse()

      %{hash: to_string(token_address.hash), expected: Enum.at(newest_first, @max_offset)}
    end

    for {name, at_limit, above_limit} <- [
          {"'last' and 'count'", %{"last" => 1, "count" => 4}, %{"last" => 1, "count" => 5}},
          {"'first' and 'after'", %{"first" => 1, "after" => Connection.offset_to_cursor(2)},
           %{"first" => 1, "after" => Connection.offset_to_cursor(3)}},
          {"'last' and 'before'", %{"last" => 1, "before" => Connection.offset_to_cursor(4)},
           %{"last" => 1, "before" => Connection.offset_to_cursor(5)}}
        ] do
      test "returns the page at the maximum offset with #{name}", %{conn: conn, hash: hash, expected: expected} do
        variables = Map.put(unquote(Macro.escape(at_limit)), "hash", hash)

        assert %{"data" => %{"token_transfers" => %{"edges" => [edge]}}} = request(conn, @root_query, variables)
        assert edge["node"]["transaction_hash"] == expected
      end

      test "rejects an offset above the maximum with #{name}", %{conn: conn, hash: hash} do
        variables = Map.put(unquote(Macro.escape(above_limit)), "hash", hash)

        {response, sources} = with_queried_sources(fn -> request(conn, @root_query, variables) end)

        assert_rejected(response)
        refute "token_transfers" in sources
      end
    end

    test "ignores 'count' when 'before' is present", %{conn: conn, hash: hash, expected: expected} do
      variables = %{"hash" => hash, "last" => 1, "before" => Connection.offset_to_cursor(4), "count" => 1_000_000}

      assert %{"data" => %{"token_transfers" => %{"edges" => [edge]}}} = request(conn, @root_query, variables)
      assert edge["node"]["transaction_hash"] == expected
    end

    test "keeps the Relay errors", %{conn: conn, hash: hash} do
      assert %{"errors" => [%{"message" => message}]} =
               request(conn, @root_query, %{"hash" => hash, "first" => 1, "after" => "invalid"})

      assert message =~ "Invalid cursor"

      assert %{"errors" => [%{"message" => message}]} = request(conn, @root_query, %{"hash" => hash, "last" => 1})
      assert message =~ "You must supply a count"
    end
  end

  describe "normalized arguments" do
    setup do
      address = insert(:contract_address)
      transaction = :transaction |> insert() |> with_block()

      for index <- 1..5 do
        insert(:log,
          address: address,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          index: index
        )

        insert(:internal_transaction,
          transaction: transaction,
          from_address: address,
          index: index,
          block_number: transaction.block_number,
          transaction_index: transaction.index
        )
      end

      %{address_hash: to_string(address.hash), transaction_hash: to_string(transaction.hash)}
    end

    for {parent, type, field, expected} <- [
          {"address", "AddressHash", "logs", [5, 4, 3, 2, 1]},
          {"address", "AddressHash", "internal_transactions", [5, 4, 3, 2, 1]},
          {"transaction", "FullHash", "logs", [1, 2, 3, 4, 5]}
        ] do
      @nested_query """
      query ($hash: #{type}!, $first: Int, $last: Int, $count: Int, $after: String, $before: String) {
        #{parent}(hash: $hash) {
          #{field}(first: $first, last: $last, count: $count, after: $after, before: $before) {
            pageInfo { hasNextPage hasPreviousPage }
            edges { node { index } }
          }
        }
      }
      """

      for {name, variables, {start, count}, has_next?, has_previous?} <- [
            {"'first' and a close 'before'", %{"first" => 5, "before" => Connection.offset_to_cursor(2)}, {0, 2}, true,
             false},
            {"'first' and a distant 'before'", %{"first" => 1, "before" => Connection.offset_to_cursor(3)}, {0, 1},
             true, false},
            {"'first', 'after' and 'before'",
             %{"first" => 5, "after" => Connection.offset_to_cursor(0), "before" => Connection.offset_to_cursor(3)},
             {1, 2}, true, true},
            {"'before' preceding 'after'",
             %{"first" => 5, "after" => Connection.offset_to_cursor(2), "before" => Connection.offset_to_cursor(1)},
             {0, 0}, true, true},
            {"'before' above the maximum offset", %{"first" => 2, "before" => Connection.offset_to_cursor(100)}, {0, 2},
             true, false},
            {"'last' and 'before'", %{"last" => 1, "before" => Connection.offset_to_cursor(2)}, {1, 1}, true, true},
            {"'before' given as null", %{"first" => nil, "last" => 2, "count" => 5, "before" => nil}, {3, 2}, false,
             true},
            {"'last' given as null", %{"first" => 2, "last" => nil, "after" => nil}, {0, 2}, true, false}
          ] do
        test "#{parent}.#{field} with #{name}", %{conn: conn} = context do
          hash = Map.fetch!(context, unquote(:"#{parent}_hash"))
          variables = Map.put(unquote(Macro.escape(variables)), "hash", hash)

          assert %{"data" => %{unquote(parent) => %{unquote(field) => connection}}} =
                   request(conn, unquote(@nested_query), variables)

          assert Enum.map(connection["edges"], & &1["node"]["index"]) ==
                   Enum.slice(unquote(expected), unquote(start), unquote(count))

          assert connection["pageInfo"] == %{
                   "hasNextPage" => unquote(has_next?),
                   "hasPreviousPage" => unquote(has_previous?)
                 }
        end
      end

      test "#{parent}.#{field} returns an error without 'first' and 'last'", %{conn: conn} = context do
        variables = %{"hash" => Map.fetch!(context, unquote(:"#{parent}_hash")), "first" => nil, "last" => nil}

        assert %{"errors" => [%{"message" => message}]} = request(conn, unquote(@nested_query), variables)
        assert message =~ "You must either supply"
      end

      test "#{parent}.#{field} checks the offset if 'before' is null", %{conn: conn} = context do
        variables = %{
          "hash" => Map.fetch!(context, unquote(:"#{parent}_hash")),
          "last" => 1,
          "count" => 5,
          "before" => nil
        }

        conn |> request(unquote(@nested_query), variables) |> assert_rejected()
      end
    end
  end

  describe "transaction.internal_transactions with 'first' and 'before'" do
    test "ignores 'count'", %{conn: conn} do
      transaction = :transaction |> insert() |> with_block()

      for index <- 1..5 do
        insert(:internal_transaction,
          transaction: transaction,
          index: index,
          block_number: transaction.block_number,
          transaction_index: transaction.index
        )
      end

      query = """
      query ($hash: FullHash!, $before: String!, $count: Int) {
        transaction(hash: $hash) {
          internal_transactions(first: 5, before: $before, count: $count) {
            pageInfo { hasNextPage }
            edges { node { index } }
          }
        }
      }
      """

      variables = %{"hash" => to_string(transaction.hash), "before" => Connection.offset_to_cursor(2)}

      for variables <- [variables, Map.put(variables, "count", 1)] do
        assert %{"data" => %{"transaction" => %{"internal_transactions" => connection}}} =
                 request(conn, query, variables)

        assert Enum.map(connection["edges"], & &1["node"]["index"]) == [1, 2]
        assert connection["pageInfo"]["hasNextPage"]
      end
    end
  end

  describe "nested connections" do
    for field <- ~w(transactions token_transfers logs internal_transactions) do
      test "rejects an offset above the maximum in address.#{field}", %{conn: conn} do
        query = """
        query ($hash: AddressHash!) {
          address(hash: $hash) {
            #{unquote(field)}(last: 1, count: 5) { edges { cursor } }
          }
        }
        """

        conn |> request(query, %{"hash" => to_string(insert(:address).hash)}) |> assert_rejected()
      end
    end

    for field <- ~w(internal_transactions logs token_transfers) do
      test "rejects an offset above the maximum in transaction.#{field}", %{conn: conn} do
        transaction = :transaction |> insert() |> with_block()

        query = """
        query ($hash: FullHash!) {
          transaction(hash: $hash) {
            #{unquote(field)}(last: 1, count: 5) { edges { cursor } }
          }
        }
        """

        conn |> request(query, %{"hash" => to_string(transaction.hash)}) |> assert_rejected()
      end
    end
  end

  if @chain_identity == {:optimism, :celo} do
    describe "Celo connections" do
      test "rejects an offset above the maximum in token_transfer_txs", %{conn: conn} do
        query = """
        query ($hash: AddressHash!, $after: String) {
          token_transfer_txs(address_hash: $hash, first: 1, after: $after) { edges { cursor } }
        }
        """

        variables = %{"hash" => to_string(insert(:address).hash), "after" => Connection.offset_to_cursor(3)}

        conn |> request(query, variables) |> assert_rejected()
      end

      test "rejects an offset above the maximum in token_transfer_txs.token_transfer", %{conn: conn} do
        transaction = :transaction |> insert() |> with_block()
        address = insert(:address)

        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          from_address: address
        )

        query = """
        query ($hash: AddressHash!) {
          token_transfer_txs(address_hash: $hash, first: 1) {
            edges { node { token_transfer(last: 1, count: 5) { edges { cursor } } } }
          }
        }
        """

        conn |> request(query, %{"hash" => to_string(address.hash)}) |> assert_rejected()
      end
    end
  end

  defp request(conn, query, variables) do
    conn
    |> post("/api/v1/graphql", query: query, variables: variables)
    |> json_response(200)
  end

  defp assert_rejected(response) do
    assert %{"errors" => [%{"message" => message}]} = response
    assert message == "Pagination offset is too large: offset is 4 and maximum is #{@max_offset}."
  end

  # Returns the result of `fun` and the tables of the queries it made.
  defp with_queried_sources(fun) do
    test_pid = self()
    ref = make_ref()
    handler_id = {__MODULE__, ref}
    events = for repo <- [Explorer.Repo, Explorer.Repo.replica()], do: repo.config()[:telemetry_prefix] ++ [:query]

    :telemetry.attach_many(
      handler_id,
      Enum.uniq(events),
      fn _event, _measurements, metadata, _config -> send(test_pid, {ref, metadata.source}) end,
      nil
    )

    result = fun.()
    :telemetry.detach(handler_id)

    {result, collect_sources(ref, [])}
  end

  defp collect_sources(ref, acc) do
    receive do
      {^ref, source} -> collect_sources(ref, [source | acc])
    after
      0 -> acc
    end
  end
end
