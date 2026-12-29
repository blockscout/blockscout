# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Schema.Query.AddressTest do
  use BlockScoutWeb.ConnCase

  alias Explorer.Chain.{Import, SmartContract, TokenTransfer}
  alias Explorer.Repo
  alias Explorer.Utility.{AddressIdToAddressHash, DeferredImportQueue}

  describe "address field" do
    test "with valid argument 'hash', returns all expected fields", %{conn: conn} do
      address = insert(:address, fetched_coin_balance: 100)

      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          hash
          fetched_coin_balance
          fetched_coin_balance_block_number
          contract_code
        }
      }
      """

      variables = %{"hash" => to_string(address.hash)}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "address" => %{
                   "hash" => to_string(address.hash),
                   "fetched_coin_balance" => to_string(address.fetched_coin_balance.value),
                   "fetched_coin_balance_block_number" => address.fetched_coin_balance_block_number,
                   "contract_code" => nil
                 }
               }
             }
    end

    test "with contract address, `contract_code` is serialized as expected", %{conn: conn} do
      address = insert(:contract_address, fetched_coin_balance: 100)

      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          contract_code
        }
      }
      """

      variables = %{"hash" => to_string(address.hash)}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "address" => %{
                   "contract_code" => to_string(address.contract_code)
                 }
               }
             }
    end

    test "smart_contract returns all expected fields", %{conn: conn} do
      address = insert(:address, fetched_coin_balance: 100)
      smart_contract = insert(:smart_contract, address_hash: address.hash, contract_code_md5: "123")

      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          fetched_coin_balance
          smart_contract {
            name
            compiler_version
            optimization
            contract_source_code
            abi
            address_hash
          }
        }
      }
      """

      variables = %{"hash" => to_string(address.hash)}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "address" => %{
                   "fetched_coin_balance" => to_string(address.fetched_coin_balance.value),
                   "smart_contract" => %{
                     "name" => smart_contract.name,
                     "compiler_version" => smart_contract.compiler_version,
                     "optimization" => smart_contract.optimization,
                     "contract_source_code" => smart_contract.contract_source_code,
                     "abi" => Utils.JSON.encode!(smart_contract.abi),
                     "address_hash" => to_string(address.hash)
                   }
                 }
               }
             }
    end

    test "errors for non-existent address hash", %{conn: conn} do
      address = build(:address)

      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          fetched_coin_balance
        }
      }
      """

      variables = %{"hash" => to_string(address.hash)}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert %{"errors" => [error]} = json_response(conn, 200)
      assert error["message"] =~ ~s(Address not found.)
    end

    test "errors if argument 'hash' is missing", %{conn: conn} do
      query = """
      query {
        address {
          fetched_coin_balance
        }
      }
      """

      variables = %{}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert %{"errors" => [error]} = json_response(conn, 200)
      assert error["message"] == ~s(In argument "hash": Expected type "AddressHash!", found null.)
    end

    test "errors if argument 'hash' is not a valid address hash", %{conn: conn} do
      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          fetched_coin_balance
        }
      }
      """

      variables = %{"hash" => "someInvalidHash"}

      conn = get(conn, "/api/v1/graphql", query: query, variables: variables)

      assert %{"errors" => [error]} = json_response(conn, 200)
      assert error["message"] =~ ~s(Argument "hash" has invalid value)
    end
  end

  describe "smart_contract language enum" do
    test "lists exactly the languages of SmartContract schema" do
      enum_values = Absinthe.Schema.lookup_type(BlockScoutWeb.GraphQL.Schema, :language).values

      assert enum_values |> Map.keys() |> Enum.sort() == SmartContract |> Ecto.Enum.values(:language) |> Enum.sort()
    end

    test "serializes a language beyond solidity/vyper/yul", %{conn: conn} do
      contract = insert(:smart_contract, contract_code_md5: "123", language: :geas)
      query = "query ($hash: AddressHash!) { address(hash: $hash) { smart_contract { language } } }"

      response =
        conn
        |> get("/api/v1/graphql", query: query, variables: %{"hash" => to_string(contract.address_hash)})
        |> json_response(200)

      assert get_in(response, ["data", "address", "smart_contract", "language"]) == "GEAS"
    end
  end

  describe "address transactions field" do
    test "returns all expected transaction fields", %{conn: conn} do
      address = insert(:address)

      transaction = insert(:transaction, from_address: address)

      query = """
      query ($hash: AddressHash!, $first: Int!) {
        address(hash: $hash) {
          transactions(first: $first) {
            edges {
              node {
                hash
                block_number
                cumulative_gas_used
                error
                gas
                gas_price
                gas_used
                index
                input
                nonce
                r
                s
                status
                v
                value
                from_address_hash
                to_address_hash
                created_contract_address_hash
              }
            }
          }
        }
      }
      """

      variables = %{
        "hash" => to_string(address.hash),
        "first" => 1
      }

      conn = post(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "address" => %{
                   "transactions" => %{
                     "edges" => [
                       %{
                         "node" => %{
                           "hash" => to_string(transaction.hash),
                           "block_number" => transaction.block_number,
                           "cumulative_gas_used" => nil,
                           "error" => transaction.error,
                           "gas" => to_string(transaction.gas),
                           "gas_price" => to_string(transaction.gas_price.value),
                           "gas_used" => nil,
                           "index" => transaction.index,
                           "input" => to_string(transaction.input),
                           "nonce" => to_string(transaction.nonce),
                           "r" => to_string(transaction.r),
                           "s" => to_string(transaction.s),
                           "status" => nil,
                           "v" => to_string(transaction.v),
                           "value" => to_string(transaction.value.value),
                           "from_address_hash" => to_string(transaction.from_address_hash),
                           "to_address_hash" => to_string(transaction.to_address_hash),
                           "created_contract_address_hash" => nil
                         }
                       }
                     ]
                   }
                 }
               }
             }
    end

    test "with address with zero transactions", %{conn: conn} do
      address = insert(:address)

      query = """
      query ($hash: AddressHash!, $first: Int!) {
        address(hash: $hash) {
          transactions(first: $first) {
            edges {
              node {
                hash
              }
            }
          }
        }
      }
      """

      variables = %{
        "hash" => to_string(address.hash),
        "first" => 1
      }

      conn = post(conn, "/api/v1/graphql", query: query, variables: variables)

      assert json_response(conn, 200) == %{
               "data" => %{
                 "address" => %{
                   "transactions" => %{
                     "edges" => []
                   }
                 }
               }
             }
    end

    test "transactions are ordered by descending block and index", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)

      address = insert(:address)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      query = """
      query ($hash: AddressHash!, $first: Int!) {
        address(hash: $hash) {
          transactions(first: $first) {
            edges {
              node {
                hash
                block_number
                index
              }
            }
          }
        }
      }
      """

      variables = %{
        "hash" => to_string(address.hash),
        "first" => 3
      }

      conn = post(conn, "/api/v1/graphql", query: query, variables: variables)

      %{
        "data" => %{
          "address" => %{
            "transactions" => %{
              "edges" => transactions
            }
          }
        }
      } = json_response(conn, 200)

      block_number_and_index_order =
        Enum.map(transactions, fn transaction ->
          {transaction["node"]["block_number"], transaction["node"]["index"]}
        end)

      assert block_number_and_index_order == Enum.sort(block_number_and_index_order, &(&1 >= &2))
      assert length(transactions) == 3
      assert Enum.all?(transactions, &(&1["node"]["block_number"] == third_block.number))
    end

    test "transactions are ordered by ascending block and index", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)

      address = insert(:address)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      query = """
      query ($hash: AddressHash!, $first: Int!) {
        address(hash: $hash) {
          transactions(first: $first, order: ASC) {
            edges {
              node {
                hash
                block_number
                index
              }
            }
          }
        }
      }
      """

      variables = %{
        "hash" => to_string(address.hash),
        "first" => 3
      }

      conn = post(conn, "/api/v1/graphql", query: query, variables: variables)

      %{
        "data" => %{
          "address" => %{
            "transactions" => %{
              "edges" => transactions
            }
          }
        }
      } = json_response(conn, 200)

      block_number_and_index_order =
        Enum.map(transactions, fn transaction ->
          {transaction["node"]["block_number"], transaction["node"]["index"]}
        end)

      assert block_number_and_index_order == Enum.sort(block_number_and_index_order, &(&1 < &2))
      assert length(transactions) == 3
      assert Enum.all?(transactions, &(&1["node"]["block_number"] == first_block.number))
    end

    test "complexity correlates to 'first' or 'last' arguments", %{conn: conn} do
      address = build(:address)

      query = """
      query ($hash: AddressHash!, $first: Int!) {
        address(hash: $hash) {
          transactions(first: $first) {
            edges {
              node {
                hash
              }
            }
          }
        }
      }
      """

      variables = %{
        "hash" => to_string(address.hash),
        # Add +5 because of the increase in complexity limit. For more info, see
        # https://github.com/blockscout/blockscout/pull/9630
        "first" => 67 + 5
      }

      conn = post(conn, "/api/v1/graphql", query: query, variables: variables)

      assert %{"errors" => [error1, error2, error3]} = json_response(conn, 200)
      assert error1["message"] =~ ~s(Field transactions is too complex)
      assert error2["message"] =~ ~s(Field address is too complex)
      assert error3["message"] =~ ~s(Operation is too complex)
    end

    test "with 'last' and 'count' arguments", %{conn: conn} do
      # "`last: N` must always be accompanied by either a `before:` argument to
      # the query, or an explicit `count:` option to the `from_query` call.
      # Otherwise it is impossible to derive the required offset."
      # https://hexdocs.pm/absinthe_relay/Absinthe.Relay.Connection.html#from_query/4
      #
      # This test ensures support of a 'count' argument.

      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)

      address = insert(:address)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      query = """
      query ($hash: AddressHash!, $last: Int!, $count: Int!) {
        address(hash: $hash) {
          transactions(last: $last, count: $count) {
            edges {
              node {
                hash
                block_number
              }
            }
          }
        }
      }
      """

      variables = %{
        "hash" => to_string(address.hash),
        "last" => 3,
        "count" => 9
      }

      conn = post(conn, "/api/v1/graphql", query: query, variables: variables)

      %{
        "data" => %{
          "address" => %{
            "transactions" => %{
              "edges" => transactions
            }
          }
        }
      } = json_response(conn, 200)

      assert length(transactions) == 3
      assert Enum.all?(transactions, &(&1["node"]["block_number"] == first_block.number))
    end

    test "pagination support with 'first' and 'after' arguments", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)

      address = insert(:address)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      3
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      query1 = """
      query ($hash: AddressHash!, $first: Int!) {
        address(hash: $hash) {
          transactions(first: $first) {
            page_info {
              has_next_page
              has_previous_page
            }
            edges {
              node {
                hash
                block_number
              }
              cursor
            }
          }
        }
      }
      """

      variables1 = %{
        "hash" => to_string(address.hash),
        "first" => 3
      }

      conn = post(conn, "/api/v1/graphql", query: query1, variables: variables1)

      %{"data" => %{"address" => %{"transactions" => page1}}} = json_response(conn, 200)

      assert page1["page_info"] == %{"has_next_page" => true, "has_previous_page" => false}
      assert Enum.all?(page1["edges"], &(&1["node"]["block_number"] == third_block.number))

      last_cursor_page1 =
        page1
        |> Map.get("edges")
        |> List.last()
        |> Map.get("cursor")

      query2 = """
      query ($hash: AddressHash!, $first: Int!, $after: String!) {
        address(hash: $hash) {
          transactions(first: $first, after: $after) {
            page_info {
              has_next_page
              has_previous_page
            }
            edges {
              node {
                hash
                block_number
              }
              cursor
            }
          }
        }
      }
      """

      variables2 = %{
        "hash" => to_string(address.hash),
        "first" => 3,
        "after" => last_cursor_page1
      }

      conn = post(conn, "/api/v1/graphql", query: query2, variables: variables2)

      %{"data" => %{"address" => %{"transactions" => page2}}} = json_response(conn, 200)

      assert page2["page_info"] == %{"has_next_page" => true, "has_previous_page" => true}
      assert Enum.all?(page2["edges"], &(&1["node"]["block_number"] == second_block.number))

      last_cursor_page2 =
        page2
        |> Map.get("edges")
        |> List.last()
        |> Map.get("cursor")

      variables3 = %{
        "hash" => to_string(address.hash),
        "first" => 3,
        "after" => last_cursor_page2
      }

      conn = post(conn, "/api/v1/graphql", query: query2, variables: variables3)

      %{"data" => %{"address" => %{"transactions" => page3}}} = json_response(conn, 200)

      assert page3["page_info"] == %{"has_next_page" => false, "has_previous_page" => true}
      assert Enum.all?(page3["edges"], &(&1["node"]["block_number"] == first_block.number))
    end
  end

  describe "address transactions field with several address roles" do
    setup do
      address = insert(:address)

      newest_first =
        for attrs <- [
              [from_address: address],
              [to_address: address],
              [created_contract_address: address],
              [from_address: address, to_address: address]
            ] do
          transaction = :transaction |> insert(attrs) |> with_block(insert(:block))
          to_string(transaction.hash)
        end
        |> Enum.reverse()

      %{address: address, newest_first: newest_first}
    end

    test "paginates backward with 'last' and 'before' arguments", %{
      conn: conn,
      address: address,
      newest_first: newest_first
    } do
      query = """
      query ($hash: AddressHash!, $first: Int, $last: Int, $before: String) {
        address(hash: $hash) {
          transactions(first: $first, last: $last, before: $before) {
            page_info { has_next_page has_previous_page }
            edges { cursor node { hash } }
          }
        }
      }
      """

      request = fn variables ->
        variables = Map.put(variables, "hash", to_string(address.hash))
        response = conn |> post("/api/v1/graphql", query: query, variables: variables) |> json_response(200)
        response["data"]["address"]["transactions"]
      end

      all = request.(%{"first" => 10})
      assert Enum.map(all["edges"], & &1["node"]["hash"]) == newest_first
      assert all["page_info"] == %{"has_next_page" => false, "has_previous_page" => false}

      page = request.(%{"last" => 2, "before" => List.last(all["edges"])["cursor"]})
      assert page["edges"] == Enum.slice(all["edges"], 1, 2)
      assert page["page_info"] == %{"has_next_page" => true, "has_previous_page" => true}
    end

    test "returns an error for 'last' without 'count' or 'before'", %{conn: conn, address: address} do
      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) { transactions(last: 1) { edges { cursor } } }
      }
      """

      conn = post(conn, "/api/v1/graphql", query: query, variables: %{"hash" => to_string(address.hash)})

      assert %{"errors" => [%{"message" => message}]} = json_response(conn, 200)
      assert message =~ "You must supply a count"
    end
  end

  describe "address token_transfers field" do
    setup do
      # the global GraphQL rate limit (10 req/s by default) is shared by all GraphQL tests
      graphql_config = Application.get_env(:block_scout_web, Api.GraphQL)
      Application.put_env(:block_scout_web, Api.GraphQL, Keyword.put(graphql_config, :rate_limit_disabled?, true))
      on_exit(fn -> Application.put_env(:block_scout_web, Api.GraphQL, graphql_config) end)

      address = insert(:address)

      # Incoming and outgoing transfers alternate, so every page takes rows from
      # both sides of the UNION.
      transactions =
        for participant <- [:to_address, :from_address, :to_address, :from_address, :to_address, :from_address] do
          transaction = :transaction |> insert() |> with_block(insert(:block))

          insert(:token_transfer, [
            {participant, address},
            transaction: transaction,
            block_number: transaction.block_number
          ])

          transaction
        end

      %{address: address, newest_first: transactions |> Enum.reverse() |> Enum.map(&to_string(&1.hash))}
    end

    test "pagination support with 'first' and 'after' arguments", %{
      conn: conn,
      address: address,
      newest_first: newest_first
    } do
      query = """
      query ($hash: AddressHash!, $first: Int!, $after: String) {
        address(hash: $hash) {
          token_transfers(first: $first, after: $after) {
            page_info {
              has_next_page
            }
            edges {
              node {
                transaction_hash
              }
              cursor
            }
          }
        }
      }
      """

      pages =
        Stream.unfold(%{"hash" => to_string(address.hash), "first" => 2}, fn
          nil ->
            nil

          variables ->
            %{"data" => %{"address" => %{"token_transfers" => page}}} =
              conn
              |> post("/api/v1/graphql", query: query, variables: variables)
              |> json_response(200)

            next_variables =
              if page["page_info"]["has_next_page"] do
                Map.put(variables, "after", page["edges"] |> List.last() |> Map.get("cursor"))
              end

            {Enum.map(page["edges"], & &1["node"]["transaction_hash"]), next_variables}
        end)
        |> Enum.to_list()

      assert pages == Enum.chunk_every(newest_first, 2)
    end

    test "with 'last' and 'count' arguments", %{conn: conn, address: address, newest_first: newest_first} do
      query = """
      query ($hash: AddressHash!, $last: Int!, $count: Int!) {
        address(hash: $hash) {
          token_transfers(last: $last, count: $count) {
            edges {
              node {
                transaction_hash
              }
            }
          }
        }
      }
      """

      variables = %{"hash" => to_string(address.hash), "last" => 2, "count" => 6}

      edges =
        conn
        |> post("/api/v1/graphql", query: query, variables: variables)
        |> json_response(200)
        |> get_in(["data", "address", "token_transfers", "edges"])

      assert Enum.map(edges, & &1["node"]["transaction_hash"]) == Enum.take(newest_first, -2)
    end
  end

  describe "address fields added to the schema" do
    test "returns token, verified and smart contract fields", %{conn: conn} do
      address = insert(:contract_address, verified: true)
      token = insert(:token, contract_address: address)
      insert(:smart_contract, address_hash: address.hash, contract_code_md5: "123", license_type: :mit, certified: true)

      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          verified
          token { name contract_address_hash }
          smart_contract { license_type certified is_blueprint verified_via_verifier_alliance }
        }
      }
      """

      conn = post(conn, "/api/v1/graphql", query: query, variables: %{"hash" => to_string(address.hash)})

      assert %{
               "data" => %{
                 "address" => %{"verified" => true, "token" => found_token, "smart_contract" => smart_contract}
               }
             } = json_response(conn, 200)

      assert found_token == %{"name" => token.name, "contract_address_hash" => to_string(address.hash)}
      assert %{"license_type" => "MIT", "certified" => true} = smart_contract
    end

    test "returns no token for an address which is not a token", %{conn: conn} do
      query = "query ($hash: AddressHash!) { address(hash: $hash) { token { name } } }"
      conn = post(conn, "/api/v1/graphql", query: query, variables: %{"hash" => to_string(insert(:address).hash)})

      assert json_response(conn, 200) == %{"data" => %{"address" => %{"token" => nil}}}
    end
  end

  describe "address logs field" do
    setup do
      # the global GraphQL rate limit (10 req/s by default) is shared by all GraphQL tests
      graphql_config = Application.get_env(:block_scout_web, Api.GraphQL)
      Application.put_env(:block_scout_web, Api.GraphQL, Keyword.put(graphql_config, :rate_limit_disabled?, true))
      on_exit(fn -> Application.put_env(:block_scout_web, Api.GraphQL, graphql_config) end)

      address = insert(:contract_address)

      newest_first =
        for _ <- 1..5 do
          transaction = :transaction |> insert() |> with_block(insert(:block))

          insert(:log,
            address: address,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            first_topic: TokenTransfer.constant()
          )
        end
        |> Enum.reverse()

      %{address: address, newest_first: newest_first}
    end

    test "returns all expected fields", %{conn: conn, address: address, newest_first: [log | _]} do
      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          logs(first: 1) {
            edges {
              node {
                address_hash block_hash block_number data first_topic second_topic third_topic fourth_topic index
                transaction_hash transaction_index
              }
            }
          }
        }
      }
      """

      assert %{"edges" => [%{"node" => node}]} = request_connection(conn, query, address, "logs")

      assert node == %{
               "address_hash" => to_string(address.hash),
               "block_hash" => to_string(log.block_hash),
               "block_number" => log.block_number,
               "data" => to_string(log.data),
               "first_topic" => TokenTransfer.constant(),
               "second_topic" => nil,
               "third_topic" => nil,
               "fourth_topic" => nil,
               "index" => log.index,
               "transaction_hash" => to_string(log.transaction_hash),
               "transaction_index" => log.transaction_index
             }
    end

    test "paginates forward and backward", %{conn: conn, address: address, newest_first: newest_first} do
      assert_paginated(conn, address, "logs", "index", Enum.map(newest_first, & &1.index))
    end

    test "returns no logs for an address without them", %{conn: conn} do
      query = "query ($hash: AddressHash!) { address(hash: $hash) { logs(first: 1) { edges { cursor } } } }"

      assert request_connection(conn, query, insert(:address), "logs") == %{"edges" => []}
    end

    test "complexity correlates to the 'first' argument", %{conn: conn, address: address} do
      query = "query ($hash: AddressHash!) { address(hash: $hash) { logs(first: 67) { edges { node { index } } } } }"
      conn = post(conn, "/api/v1/graphql", query: query, variables: %{"hash" => to_string(address.hash)})

      assert %{"errors" => [%{"message" => message} | _]} = json_response(conn, 200)
      assert message =~ "logs is too complex"
    end

    test "returns an error if some logs are not processed yet", %{
      conn: conn,
      address: address,
      newest_first: [_, _, log | _]
    } do
      DeferredImportQueue.enqueue(Repo, :logs, [log.block_number], Import.timestamps())

      query = """
      query ($hash: AddressHash!, $first: Int) {
        address(hash: $hash) { hash logs(first: $first) { edges { cursor } } }
      }
      """

      # the page above the deferred height is not affected
      assert %{"edges" => [_]} = request_connection(conn, query, address, "logs", %{"first" => 1})

      hash = to_string(address.hash)
      conn = post(conn, "/api/v1/graphql", query: query, variables: %{"hash" => hash, "first" => 2})

      assert %{
               "data" => %{"address" => %{"hash" => ^hash, "logs" => nil}},
               "errors" => [%{"message" => "Some logs within this block range have not yet been processed"}]
             } = json_response(conn, 200)
    end
  end

  describe "address internal_transactions field" do
    setup do
      # the global GraphQL rate limit (10 req/s by default) is shared by all GraphQL tests
      graphql_config = Application.get_env(:block_scout_web, Api.GraphQL)
      Application.put_env(:block_scout_web, Api.GraphQL, Keyword.put(graphql_config, :rate_limit_disabled?, true))
      on_exit(fn -> Application.put_env(:block_scout_web, Api.GraphQL, graphql_config) end)

      address = insert(:address)

      newest_first =
        for {participant, type} <- [
              {:from_address, :call},
              {:to_address, :call},
              {:from_address, :create2},
              {:to_address, "stop"},
              {:from_address, :call}
            ] do
          transaction = :transaction |> insert() |> with_block(insert(:block))

          insert(:internal_transaction, [
            {participant, address},
            transaction: transaction,
            transaction_index: transaction.index,
            block_number: transaction.block_number,
            index: 1,
            type: type,
            # the way call types are stored now
            call_type: nil,
            call_type_enum: if(type == :call, do: :staticcall)
          ])
        end
        |> Enum.reverse()

      %{address: address, newest_first: newest_first}
    end

    test "returns types, call types and hashes", %{conn: conn, address: address, newest_first: newest_first} do
      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) {
          internal_transactions(first: 5) {
            edges { node { block_number type call_type transaction_hash } }
          }
        }
      }
      """

      %{"edges" => edges} = request_connection(conn, query, address, "internal_transactions")

      assert Enum.map(edges, & &1["node"]) ==
               Enum.map(newest_first, fn internal_transaction ->
                 %{
                   "block_number" => internal_transaction.block_number,
                   "type" => internal_transaction.type |> to_string() |> String.upcase(),
                   "call_type" => if(internal_transaction.type == :call, do: "STATICCALL"),
                   "transaction_hash" => to_string(internal_transaction.transaction.hash)
                 }
               end)
    end

    test "paginates forward and backward", %{conn: conn, address: address, newest_first: newest_first} do
      assert_paginated(
        conn,
        address,
        "internal_transactions",
        "block_number",
        Enum.map(newest_first, & &1.block_number)
      )
    end

    test "returns an error if some internal transactions are not stored", %{conn: conn, address: address} do
      insert(:deleted_internal_transactions_address_placeholder,
        address_id: AddressIdToAddressHash.hash_to_id(address.hash),
        block_number: 0
      )

      query = """
      query ($hash: AddressHash!) {
        address(hash: $hash) { internal_transactions(first: 5) { edges { cursor } } }
      }
      """

      conn = post(conn, "/api/v1/graphql", query: query, variables: %{"hash" => to_string(address.hash)})

      assert %{"errors" => [%{"message" => message}]} = json_response(conn, 200)
      assert message =~ "not stored in the database"
    end
  end

  defp assert_paginated(conn, address, connection, field, expected) do
    query = """
    query ($hash: AddressHash!, $first: Int, $after: String, $last: Int, $before: String) {
      address(hash: $hash) {
        #{connection}(first: $first, after: $after, last: $last, before: $before) {
          page_info { has_next_page has_previous_page }
          edges { cursor node { #{field} } }
        }
      }
    }
    """

    values = fn page -> Enum.map(page["edges"], & &1["node"][field]) end

    page1 = request_connection(conn, query, address, connection, %{"first" => 3})
    assert values.(page1) == Enum.take(expected, 3)
    assert page1["page_info"] == %{"has_next_page" => true, "has_previous_page" => false}

    cursor = List.last(page1["edges"])["cursor"]

    page2 = request_connection(conn, query, address, connection, %{"first" => 3, "after" => cursor})
    assert values.(page2) == Enum.drop(expected, 3)
    assert page2["page_info"] == %{"has_next_page" => false, "has_previous_page" => true}

    page = request_connection(conn, query, address, connection, %{"last" => 1, "before" => cursor})
    assert values.(page) == Enum.slice(expected, 1, 1)
  end

  defp request_connection(conn, query, address, connection, variables \\ %{}) do
    conn
    |> post("/api/v1/graphql", query: query, variables: Map.put(variables, "hash", to_string(address.hash)))
    |> json_response(200)
    |> get_in(["data", "address", connection])
  end
end
