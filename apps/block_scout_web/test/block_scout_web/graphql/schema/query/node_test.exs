# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Schema.Query.NodeTest do
  use BlockScoutWeb.ConnCase

  alias Explorer.Chain.Import
  alias Explorer.Repo
  alias Explorer.Utility.DeferredImportQueue

  describe "node field" do
    test "with valid argument 'id' for a transaction", %{conn: conn} do
      transaction = insert(:transaction)

      query = """
      query($id: ID!) {
        node(id: $id) {
          ... on Transaction {
            id
            hash
          }
        }
      }
      """

      id = Base.encode64("Transaction:#{transaction.hash}")

      variables = %{"id" => id}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "node" => %{
                   "id" => id,
                   "hash" => to_string(transaction.hash)
                 }
               }
             }
    end

    test "with 'id' for non-existent transaction", %{conn: conn} do
      transaction = build(:transaction)

      query = """
      query($id: ID!) {
        node(id: $id) {
          ... on Transaction {
            id
            hash
          }
        }
      }
      """

      id = Base.encode64("Transaction:#{transaction.hash}")

      variables = %{"id" => id}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      %{"errors" => [error]} = json_response(conn, 200)

      assert error["message"] == "Transaction not found."
    end

    test "with valid argument 'id' for an internal transaction", %{conn: conn} do
      transaction = insert(:transaction) |> with_block()

      internal_transaction =
        insert(:internal_transaction,
          transaction: transaction,
          transaction_index: transaction.index,
          index: 0,
          block_number: transaction.block_number
        )

      query = """
      query($id: ID!) {
        node(id: $id) {
          ... on InternalTransaction {
            id
            transaction_hash
            index
          }
        }
      }
      """

      id =
        %{transaction_hash: to_string(transaction.hash), index: internal_transaction.index}
        |> Utils.JSON.encode!()
        |> (fn unique_id -> "InternalTransaction:#{unique_id}" end).()
        |> Base.encode64()

      variables = %{"id" => id}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "node" => %{
                   "id" => id,
                   "transaction_hash" => to_string(transaction.hash),
                   "index" => internal_transaction.index
                 }
               }
             }
    end

    test "with 'id' for non-existent internal transaction", %{conn: conn} do
      transaction = insert(:transaction) |> with_block()

      internal_transaction =
        build(:internal_transaction,
          transaction: transaction,
          transaction_index: transaction.index,
          index: 0,
          block_number: transaction.block_number
        )

      query = """
      query($id: ID!) {
        node(id: $id) {
          ... on InternalTransaction {
            id
            transaction_hash
            index
          }
        }
      }
      """

      id =
        %{transaction_hash: to_string(transaction.hash), index: internal_transaction.index}
        |> Utils.JSON.encode!()
        |> (fn unique_id -> "InternalTransaction:#{unique_id}" end).()
        |> Base.encode64()

      variables = %{"id" => id}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      %{"errors" => [error]} = json_response(conn, 200)

      assert error["message"] == "Internal transaction not found."
    end

    test "with valid argument 'id' for a token_transfer", %{conn: conn} do
      transaction = insert(:transaction)
      token_transfer = insert(:token_transfer, transaction: transaction)

      query = """
      query($id: ID!) {
        node(id: $id) {
          ... on TokenTransfer {
            id
            transaction_hash
            log_index
          }
        }
      }
      """

      id =
        %{transaction_hash: to_string(token_transfer.transaction_hash), log_index: token_transfer.log_index}
        |> Utils.JSON.encode!()
        |> (fn unique_id -> "TokenTransfer:#{unique_id}" end).()
        |> Base.encode64()

      variables = %{"id" => id}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "node" => %{
                   "id" => id,
                   "transaction_hash" => to_string(token_transfer.transaction_hash),
                   "log_index" => token_transfer.log_index
                 }
               }
             }
    end

    test "with id for non-existent token transfer", %{conn: conn} do
      transaction = build(:transaction)

      query = """
      query($id: ID!) {
        node(id: $id) {
          ... on TokenTransfer {
            id
            transaction_hash
            log_index
          }
        }
      }
      """

      id =
        %{transaction_hash: to_string(transaction.hash), log_index: 0}
        |> Utils.JSON.encode!()
        |> (fn unique_id -> "TokenTransfer:#{unique_id}" end).()
        |> Base.encode64()

      variables = %{"id" => id}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      %{"errors" => [error]} = json_response(conn, 200)

      assert error["message"] == "Token transfer not found."
    end
  end

  describe "node field for logs" do
    @log_query "query ($id: ID!) { node(id: $id) { ... on Log { id index transaction_hash } } }"

    test "with the 'id' returned by a connection", %{conn: conn} do
      transaction = :transaction |> insert() |> with_block()
      log = insert(:log, transaction: transaction, block: transaction.block, block_number: transaction.block_number)

      query = "query ($hash: FullHash!) { transaction(hash: $hash) { logs(first: 1) { edges { node { id } } } } }"

      response =
        conn
        |> get("/api/v1/graphql", query: query, variables: %{"hash" => to_string(transaction.hash)})
        |> json_response(200)

      assert %{"data" => %{"transaction" => %{"logs" => %{"edges" => [%{"node" => %{"id" => id}}]}}}} = response

      conn = get(conn, "/api/v1/graphql", query: @log_query, variables: %{"id" => id})

      assert json_response(conn, 200)["data"]["node"] == %{
               "id" => id,
               "index" => log.index,
               "transaction_hash" => to_string(transaction.hash)
             }
    end

    for {name, id} <- [
          {"malformed JSON", "{"},
          {"JSON which is not an object", "1"},
          {"a missing field", ~s({"block_number": 1, "index": 0})},
          {"a field of a wrong type", ~s({"block_number": "1", "index": 0, "transaction_hash": null})},
          {"a too large number", ~s({"block_number": 2147483648, "index": 0, "transaction_hash": null})},
          {"an invalid transaction hash", ~s({"block_number": 1, "index": 0, "transaction_hash": "0x1"})},
          {"a transaction hash which is not a string", ~s({"block_number": 1, "index": 0, "transaction_hash": 1})}
        ] do
      test "returns an error for an 'id' with #{name}", %{conn: conn} do
        conn =
          get(conn, "/api/v1/graphql",
            query: @log_query,
            variables: %{"id" => Base.encode64("Log:" <> unquote(id))}
          )

        assert %{"errors" => [%{"message" => "Invalid log ID."}]} = json_response(conn, 200)
      end
    end

    test "with 'id' for a non-existent log", %{conn: conn} do
      id =
        Base.encode64("Log:" <> Utils.JSON.encode!(%{block_number: 1, index: 0, transaction_hash: nil}))

      conn = get(conn, "/api/v1/graphql", query: @log_query, variables: %{"id" => id})

      assert %{"errors" => [%{"message" => "Log not found."}]} = json_response(conn, 200)
    end

    test "with 'id' of a log in a block whose logs are not processed yet", %{conn: conn} do
      DeferredImportQueue.enqueue(Repo, :logs, [1], Import.timestamps())

      id =
        Base.encode64("Log:" <> Utils.JSON.encode!(%{block_number: 1, index: 0, transaction_hash: nil}))

      conn = get(conn, "/api/v1/graphql", query: @log_query, variables: %{"id" => id})

      assert %{"errors" => [%{"message" => "Some logs within this block range have not yet been processed"}]} =
               json_response(conn, 200)
    end
  end
end
