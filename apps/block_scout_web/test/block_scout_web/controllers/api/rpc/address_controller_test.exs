# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.RPC.AddressControllerTest do
  use BlockScoutWeb.ConnCase, async: false

  import Mox

  alias BlockScoutWeb.API.RPC.AddressController
  alias Explorer.{Chain, Repo, TestHelper}
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.{Events.Subscriber, InternalTransaction, PendingOperationsHelper, Transaction, Wei}
  alias Explorer.Chain.Cache.Counters.AverageBlockTime
  alias Explorer.Utility.AddressIdToAddressHash
  alias Indexer.Fetcher.OnDemand.CoinBalance, as: CoinBalanceOnDemand

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    mocked_json_rpc_named_arguments = [
      transport: EthereumJSONRPC.Mox,
      transport_options: []
    ]

    start_supervised!({Task.Supervisor, name: Indexer.TaskSupervisor})
    start_supervised!(AverageBlockTime)

    configuration = Application.get_env(:indexer, CoinBalanceOnDemand.Supervisor)
    Application.put_env(:indexer, CoinBalanceOnDemand.Supervisor, disabled?: false)

    CoinBalanceOnDemand.Supervisor.Case.start_supervised!(json_rpc_named_arguments: mocked_json_rpc_named_arguments)

    Application.put_env(:explorer, AverageBlockTime, enabled: true, cache_period: 1_800_000)

    on_exit(fn ->
      Application.put_env(:indexer, CoinBalanceOnDemand.Supervisor, configuration)
      Application.put_env(:explorer, AverageBlockTime, enabled: false, cache_period: 1_800_000)
    end)

    :ok
  end

  describe "listaccounts" do
    setup do
      Subscriber.to(:addresses, :on_demand)
      Subscriber.to(:address_coin_balances, :on_demand)
      Supervisor.terminate_child(Explorer.Supervisor, Explorer.Chain.Cache.BlockNumber.child_id())
      Supervisor.restart_child(Explorer.Supervisor, Explorer.Chain.Cache.BlockNumber.child_id())

      %{params: %{"module" => "account", "action" => "listaccounts"}}
    end

    test "with no addresses", %{params: params, conn: conn} do
      response =
        conn
        |> get("/api", params)
        |> json_response(200)

      schema = listaccounts_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["message"] == "OK"
      assert response["status"] == "1"
      assert response["result"] == []
    end

    test "with existing addresses", %{params: params, conn: conn} do
      first_address = insert(:address, fetched_coin_balance: 10, inserted_at: Timex.shift(Timex.now(), minutes: -10))
      second_address = insert(:address, fetched_coin_balance: 100, inserted_at: Timex.shift(Timex.now(), minutes: -5))
      first_address_hash = to_string(first_address.hash)
      second_address_hash = to_string(second_address.hash)

      response =
        conn
        |> get("/api", params)
        |> json_response(200)

      schema = listaccounts_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["message"] == "OK"
      assert response["status"] == "1"

      assert [
               %{
                 "address" => ^first_address_hash,
                 "balance" => "10"
               },
               %{
                 "address" => ^second_address_hash,
                 "balance" => "100"
               }
             ] = response["result"]
    end

    test "sort by hash", %{params: params, conn: conn} do
      inserted_at = Timex.shift(Timex.now(), minutes: -10)

      first_address =
        insert(:address,
          hash: "0x0000000000000000000000000000000000000001",
          fetched_coin_balance: 10,
          inserted_at: inserted_at
        )

      second_address =
        insert(:address,
          hash: "0x0000000000000000000000000000000000000002",
          fetched_coin_balance: 100,
          inserted_at: inserted_at
        )

      first_address_hash = to_string(first_address.hash)
      second_address_hash = to_string(second_address.hash)

      _first_address_inserted_at = to_string(first_address.inserted_at)
      _second_address_inserted_at = to_string(second_address.inserted_at)

      response =
        conn
        |> get("/api", params)
        |> json_response(200)

      schema = listaccounts_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["message"] == "OK"
      assert response["status"] == "1"

      assert [
               %{
                 "address" => ^first_address_hash
               },
               %{
                 "address" => ^second_address_hash
               }
             ] = response["result"]
    end

    test "with a stale balance", %{conn: conn, params: params} do
      now = Timex.now()
      latest_block_number = 302

      mining_address =
        insert(:address,
          fetched_coin_balance: 0,
          fetched_coin_balance_block_number: latest_block_number,
          inserted_at: Timex.shift(now, minutes: -10)
        )

      mining_address_hash = to_string(mining_address.hash)

      Enum.each(0..301, fn i ->
        insert(:block,
          number: i,
          timestamp: Timex.shift(now, minutes: -25 * 60 - (latest_block_number - i)),
          miner: mining_address
        )
      end)

      insert(:block, number: latest_block_number, timestamp: Timex.shift(now, hours: -25), miner: mining_address)
      AverageBlockTime.refresh()

      address =
        insert(:address,
          fetched_coin_balance: 100,
          # more than 1 hour ago, so should be stale
          fetched_coin_balance_block_number: 240,
          inserted_at: Timex.shift(now, minutes: -5)
        )

      address_hash = to_string(address.hash)

      latest_block_number_hex = "0x" <> Integer.to_string(latest_block_number, 16)

      TestHelper.eth_get_balance_expectation(address_hash, latest_block_number_hex, "0x02")

      response =
        conn
        |> get("/api", params)
        |> json_response(200)

      Process.sleep(100)

      schema = listaccounts_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["message"] == "OK"
      assert response["status"] == "1"

      assert [
               %{
                 "address" => ^mining_address_hash,
                 "balance" => "0",
                 "stale" => false
               },
               %{
                 "address" => ^address_hash,
                 "balance" => "100",
                 "stale" => true
               }
             ] = response["result"]

      {:ok, expected_wei} = Wei.cast(2)

      assert_receive({:chain_event, :addresses, :on_demand, [received_address]})

      assert received_address.hash == address.hash
      assert received_address.fetched_coin_balance == expected_wei
      assert received_address.fetched_coin_balance_block_number == latest_block_number
    end
  end

  describe "balance" do
    test "with missing address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "balance"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["message"] =~ "'address' is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
    end

    test "with an invalid address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "balance",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["message"] =~ "Invalid address hash"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
    end

    test "with an address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "balance",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["result"] == "0"
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a valid address", %{conn: conn} do
      address = insert(:address, fetched_coin_balance: 100)

      params = %{
        "module" => "account",
        "action" => "balance",
        "address" => "#{address.hash}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["result"] == "#{address.fetched_coin_balance.value}"
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with multiple valid addresses", %{conn: conn} do
      addresses =
        for _ <- 1..2 do
          insert(:address, fetched_coin_balance: Enum.random(1..1_000))
        end

      address_param =
        addresses
        |> Enum.map(&"#{&1.hash}")
        |> Enum.join(",")

      params = %{
        "module" => "account",
        "action" => "balance",
        "address" => address_param
      }

      expected_result =
        Enum.map(addresses, fn address ->
          %{"account" => "#{address.hash}", "balance" => "#{address.fetched_coin_balance.value}", "stale" => false}
        end)

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "supports GET and POST requests", %{conn: conn} do
      address = insert(:address, fetched_coin_balance: 100)

      params = %{
        "module" => "account",
        "action" => "balance",
        "address" => "#{address.hash}"
      }

      assert get_response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert post_response =
               conn
               |> post("/api", params)
               |> json_response(200)

      assert get_response == post_response
    end
  end

  describe "balancemulti" do
    test "with an invalid and a valid address hash", %{conn: conn} do
      address1 = "invalidhash"
      address2 = "0x9bf49d5875030175f3d5d4a67631a87ab4df526b"

      params = %{
        "module" => "account",
        "action" => "balancemulti",
        "address" => "#{address1},#{address2}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["message"] =~ "Invalid address hash"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
    end

    test "with multiple addresses that don't exist", %{conn: conn} do
      address1 = "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      address2 = "0x9bf49d5875030175f3d5d4a67631a87ab4df526b"

      params = %{
        "module" => "account",
        "action" => "balancemulti",
        "address" => "#{address1},#{address2}"
      }

      expected_result = [
        %{"account" => address1, "balance" => "0", "stale" => false},
        %{"account" => address2, "balance" => "0", "stale" => false}
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with multiple valid addresses", %{conn: conn} do
      addresses =
        for _ <- 1..4 do
          insert(:address, fetched_coin_balance: Enum.random(1..1_000))
        end

      address_param =
        addresses
        |> Enum.map(&"#{&1.hash}")
        |> Enum.join(",")

      params = %{
        "module" => "account",
        "action" => "balancemulti",
        "address" => address_param
      }

      expected_result =
        Enum.map(addresses, fn address ->
          %{"account" => "#{address.hash}", "balance" => "#{address.fetched_coin_balance.value}", "stale" => false}
        end)

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
    end

    test "with an address that exists and one that doesn't", %{conn: conn} do
      address1 = insert(:address, fetched_coin_balance: 100)
      address2_hash = "0x9bf49d5875030175f3d5d4a67631a87ab4df526b"

      params = %{
        "module" => "account",
        "action" => "balancemulti",
        "address" => "#{address1.hash},#{address2_hash}"
      }

      expected_result = [
        %{"account" => address2_hash, "balance" => "0", "stale" => false},
        %{"account" => "#{address1.hash}", "balance" => "#{address1.fetched_coin_balance.value}", "stale" => false}
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
    end

    test "up to a maximum of 20 addresses in a single request", %{conn: conn} do
      addresses = insert_list(25, :address, fetched_coin_balance: 0)

      address_param =
        addresses
        |> Enum.map(&"#{&1.hash}")
        |> Enum.join(",")

      params = %{
        "module" => "account",
        "action" => "balancemulti",
        "address" => address_param
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 20
      assert response["status"] == "1"
      assert response["message"] == "OK"

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
    end

    test "with a single address", %{conn: conn} do
      address = insert(:address, fetched_coin_balance: 100)

      params = %{
        "module" => "account",
        "action" => "balancemulti",
        "address" => "#{address.hash}"
      }

      expected_result = [
        %{"account" => "#{address.hash}", "balance" => "#{address.fetched_coin_balance.value}", "stale" => false}
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"

      schema = balance_schema()
      assert :ok = ExJsonSchema.Validator.validate(schema, response)
    end

    test "supports GET and POST requests", %{conn: conn} do
      addresses =
        for _ <- 1..4 do
          insert(:address, fetched_coin_balance: Enum.random(1..1_000))
        end

      address_param =
        addresses
        |> Enum.map(&"#{&1.hash}")
        |> Enum.join(",")

      params = %{
        "module" => "account",
        "action" => "balancemulti",
        "address" => address_param
      }

      assert get_response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert post_response =
               conn
               |> post("/api", params)
               |> json_response(200)

      assert get_response == post_response
    end
  end

  describe "txlist" do
    test "with missing address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "txlist"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "'address' is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No transactions found"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with a valid address", %{conn: conn} do
      address = insert(:address)

      transaction =
        %Transaction{block: block} =
        :transaction
        |> insert(from_address: address)
        |> with_block(status: :ok)

      # ^ 'status: :ok' means `isError` in response should be '0'

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}"
      }

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "hash" => "#{transaction.hash}",
          "nonce" => "#{transaction.nonce}",
          "blockHash" => "#{block.hash}",
          "transactionIndex" => "#{transaction.index}",
          "from" => "#{transaction.from_address_hash}",
          "to" => "#{transaction.to_address_hash}",
          "value" => "#{transaction.value.value}",
          "gas" => "#{transaction.gas}",
          "gasPrice" => "#{transaction.gas_price.value}",
          "isError" => "0",
          "txreceipt_status" => "1",
          "input" => "#{transaction.input}",
          "contractAddress" => "#{transaction.created_contract_address_hash}",
          "cumulativeGasUsed" => "#{transaction.cumulative_gas_used}",
          "gasUsed" => "#{transaction.gas_used}",
          "confirmations" => "0",
          "methodId" => "0x"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "includes correct confirmations value", %{conn: conn} do
      insert(:block)
      address = insert(:address)

      transaction =
        %Transaction{hash: hash} =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      insert(:block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}"
      }

      block_height = Chain.block_height()
      expected_confirmations = block_height - transaction.block_number

      assert %{"result" => [returned_transaction]} =
               response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert returned_transaction["confirmations"] == "#{expected_confirmations}"
      assert returned_transaction["hash"] == "#{hash}"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "returns '1' for 'isError' with failed transaction", %{conn: conn} do
      address = insert(:address)

      %Transaction{hash: hash} =
        :transaction
        |> insert(from_address: address)
        |> with_block(status: :error)

      # ^ 'status: :error' means `isError` in response should be '1'

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}"
      }

      assert %{"result" => [returned_transaction]} =
               response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert returned_transaction["isError"] == "1"
      assert returned_transaction["txreceipt_status"] == "0"
      assert returned_transaction["hash"] == "#{hash}"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with address with multiple transactions", %{conn: conn} do
      address1 = insert(:address)
      address2 = insert(:address)

      transactions =
        3
        |> insert_list(:transaction, from_address: address1)
        |> with_block()

      :transaction
      |> insert(from_address: address2)
      |> with_block()

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address1.hash}"
      }

      expected_transaction_hashes = Enum.map(transactions, &"#{&1.hash}")

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 3

      for returned_transaction <- response["result"] do
        assert returned_transaction["hash"] in expected_transaction_hashes
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "orders transactions by block, in ascending order", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)
      address = insert(:address)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "sort" => "asc"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      block_numbers_order =
        Enum.map(response["result"], fn transaction ->
          String.to_integer(transaction["blockNumber"])
        end)

      assert block_numbers_order == Enum.sort(block_numbers_order, &(&1 <= &2))
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "orders transactions by block, in descending order", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)
      address = insert(:address)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "sort" => "desc"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      block_numbers_order =
        Enum.map(response["result"], fn transaction ->
          String.to_integer(transaction["blockNumber"])
        end)

      assert block_numbers_order == Enum.sort(block_numbers_order, &(&1 >= &2))
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores invalid sort option, defaults to ascending", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)
      address = insert(:address)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(second_block)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(third_block)

      2
      |> insert_list(:transaction, from_address: address)
      |> with_block(first_block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "sort" => "invalidsortoption"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      block_numbers_order =
        Enum.map(response["result"], fn transaction ->
          String.to_integer(transaction["blockNumber"])
        end)

      assert block_numbers_order == Enum.sort(block_numbers_order, &(&1 >= &2))
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with valid pagination params", %{conn: conn} do
      # To get paginated results on this endpoint Etherscan's docs say:
      #
      # "(To get paginated results use page=<page number> and offset=<max
      # records to return>)"

      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)
      address = insert(:address)

      _second_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(second_block)

      first_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(third_block)

      _third_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(first_block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "1",
        # page size
        "offset" => "2"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      page1_hashes = Enum.map(response["result"], & &1["hash"])

      assert length(response["result"]) == 2

      for transaction <- first_block_transactions do
        assert "#{transaction.hash}" in page1_hashes
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores pagination params when invalid", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)
      address = insert(:address)

      _second_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(second_block)

      _third_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(third_block)

      _first_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(first_block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "invalidpage",
        # page size
        "offset" => "invalidoffset"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 6
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores offset param if offset is less than 1", %{conn: conn} do
      address = insert(:address)

      6
      |> insert_list(:transaction, from_address: address)
      |> with_block()

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "1",
        # page size
        "offset" => "0"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 6
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores offset param if offset is over 10,000", %{conn: conn} do
      address = insert(:address)

      6
      |> insert_list(:transaction, from_address: address)
      |> with_block()

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "1",
        # page size
        "offset" => "10_500"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 6
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with page number with no results", %{conn: conn} do
      first_block = insert(:block)
      second_block = insert(:block)
      third_block = insert(:block)
      address = insert(:address)

      _second_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(second_block)

      _third_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(third_block)

      _first_block_transactions =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(first_block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "5",
        # page size
        "offset" => "2"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No transactions found"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with startblock and endblock params", %{conn: conn} do
      blocks = [_, second_block, third_block, _] = insert_list(4, :block)
      address = insert(:address)

      for block <- blocks do
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(block)
      end

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "startblock" => "#{second_block.number}",
        "endblock" => "#{third_block.number}"
      }

      expected_block_numbers = [
        "#{second_block.number}",
        "#{third_block.number}"
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 4

      for transaction <- response["result"] do
        assert transaction["blockNumber"] in expected_block_numbers
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with startblock but without endblock", %{conn: conn} do
      blocks = [_, _, third_block, fourth_block] = insert_list(4, :block)
      address = insert(:address)

      for block <- blocks do
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(block)
      end

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "startblock" => "#{third_block.number}"
      }

      expected_block_numbers = [
        "#{third_block.number}",
        "#{fourth_block.number}"
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 4

      for transaction <- response["result"] do
        assert transaction["blockNumber"] in expected_block_numbers
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with endblock but without startblock", %{conn: conn} do
      blocks = [first_block, second_block, _, _] = insert_list(4, :block)
      address = insert(:address)

      for block <- blocks do
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(block)
      end

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "endblock" => "#{second_block.number}"
      }

      expected_block_numbers = [
        "#{first_block.number}",
        "#{second_block.number}"
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 4

      for transaction <- response["result"] do
        assert transaction["blockNumber"] in expected_block_numbers
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores invalid startblock and endblock", %{conn: conn} do
      blocks = [_, _, _, _] = insert_list(4, :block)
      address = insert(:address)

      for block <- blocks do
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(block)
      end

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "startblock" => "invalidstart",
        "endblock" => "invalidend"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 8
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores too big endblock", %{conn: conn} do
      blocks = [_, _, _, _] = insert_list(4, :block)
      address = insert(:address)

      for block <- blocks do
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block(block)
      end

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "endblock" => "99999999999"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 8
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with start_timestamp and end_timestamp params", %{conn: conn} do
      now = Timex.now()
      timestamp1 = Timex.shift(now, hours: -6)
      timestamp2 = Timex.shift(now, hours: -3)
      timestamp3 = Timex.shift(now, hours: -1)
      blocks1 = insert_list(2, :block, timestamp: timestamp1)
      blocks2 = [third_block, fourth_block] = insert_list(2, :block, timestamp: timestamp2)
      blocks3 = insert_list(2, :block, timestamp: timestamp3)
      address = insert(:address)

      for block <- Enum.concat([blocks1, blocks2, blocks3]) do
        2
        |> insert_list(:transaction, from_address: address, block_timestamp: block.timestamp)
        |> with_block(block)
      end

      start_timestamp = now |> Timex.shift(hours: -4) |> Timex.to_unix()
      end_timestamp = now |> Timex.shift(hours: -2) |> Timex.to_unix()

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "start_timestamp" => "#{start_timestamp}",
        "end_timestamp" => "#{end_timestamp}"
      }

      expected_block_numbers = [
        "#{third_block.number}",
        "#{fourth_block.number}"
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 4

      for transaction <- response["result"] do
        assert transaction["blockNumber"] in expected_block_numbers
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with start_timestamp but without end_timestamp", %{conn: conn} do
      now = Timex.now()
      timestamp1 = Timex.shift(now, hours: -6)
      timestamp2 = Timex.shift(now, hours: -3)
      timestamp3 = Timex.shift(now, hours: -1)
      blocks1 = insert_list(2, :block, timestamp: timestamp1)
      blocks2 = [third_block, fourth_block] = insert_list(2, :block, timestamp: timestamp2)
      blocks3 = [fifth_block, sixth_block] = insert_list(2, :block, timestamp: timestamp3)
      address = insert(:address)

      for block <- Enum.concat([blocks1, blocks2, blocks3]) do
        2
        |> insert_list(:transaction, from_address: address, block_timestamp: block.timestamp)
        |> with_block(block)
      end

      start_timestamp = now |> Timex.shift(hours: -4) |> Timex.to_unix()

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "start_timestamp" => "#{start_timestamp}"
      }

      expected_block_numbers = [
        "#{third_block.number}",
        "#{fourth_block.number}",
        "#{fifth_block.number}",
        "#{sixth_block.number}"
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 8

      for transaction <- response["result"] do
        assert transaction["blockNumber"] in expected_block_numbers
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with end_timestamp but without start_timestamp", %{conn: conn} do
      now = Timex.now()
      timestamp1 = Timex.shift(now, hours: -6)
      timestamp2 = Timex.shift(now, hours: -3)
      timestamp3 = Timex.shift(now, hours: -1)
      blocks1 = [first_block, second_block] = insert_list(2, :block, timestamp: timestamp1)
      blocks2 = insert_list(2, :block, timestamp: timestamp2)
      blocks3 = insert_list(2, :block, timestamp: timestamp3)
      address = insert(:address)

      for block <- Enum.concat([blocks1, blocks2, blocks3]) do
        2
        |> insert_list(:transaction, from_address: address, block_timestamp: block.timestamp)
        |> with_block(block)
      end

      end_timestamp = now |> Timex.shift(hours: -5) |> Timex.to_unix()

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "end_timestamp" => "#{end_timestamp}"
      }

      expected_block_numbers = [
        "#{first_block.number}",
        "#{second_block.number}"
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 4

      for transaction <- response["result"] do
        assert transaction["blockNumber"] in expected_block_numbers
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with filter_by=to option", %{conn: conn} do
      block = insert(:block)
      address = insert(:address)

      insert(:transaction, from_address: address)
      |> with_block(block)

      insert(:transaction, to_address: address)
      |> with_block(block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "filter_by" => "to"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 1
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with filter_by=from option", %{conn: conn} do
      block = insert(:block)
      address = insert(:address)

      insert(:transaction, from_address: address)
      |> with_block(block)

      insert(:transaction, from_address: address)
      |> with_block(block)

      insert(:transaction, to_address: address)
      |> with_block(block)

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}",
        "filter_by" => "from"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 2
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "supports GET and POST requests", %{conn: conn} do
      address = insert(:address)

      :transaction
      |> insert(from_address: address)
      |> with_block()

      params = %{
        "module" => "account",
        "action" => "txlist",
        "address" => "#{address.hash}"
      }

      assert get_response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert post_response =
               conn
               |> post("/api", params)
               |> json_response(200)

      assert get_response == post_response
    end
  end

  describe "pendingtxlist" do
    test "with missing address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "pendingtxlist"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "'address' is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No transactions found"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with a valid address", %{conn: conn} do
      address = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: address)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address.hash}"
      }

      expected_result = [
        %{
          "hash" => "#{transaction.hash}",
          "nonce" => "#{transaction.nonce}",
          "from" => "#{transaction.from_address_hash}",
          "to" => "#{transaction.to_address_hash}",
          "value" => "#{transaction.value.value}",
          "gas" => "#{transaction.gas}",
          "gasPrice" => "#{transaction.gas_price.value}",
          "input" => "#{transaction.input}",
          "contractAddress" => "#{transaction.created_contract_address_hash}",
          "cumulativeGasUsed" => "#{transaction.cumulative_gas_used}",
          "gasUsed" => "#{transaction.gas_used}"
        }
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with address with multiple transactions", %{conn: conn} do
      address1 = insert(:address)
      address2 = insert(:address)

      transactions =
        3
        |> insert_list(:transaction, from_address: address1)

      :transaction
      |> insert(from_address: address2)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address1.hash}"
      }

      expected_transaction_hashes = Enum.map(transactions, &"#{&1.hash}")

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 3

      for returned_transaction <- response["result"] do
        assert returned_transaction["hash"] in expected_transaction_hashes
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with valid pagination params", %{conn: conn} do
      address = insert(:address)

      _transactions_1 =
        2
        |> insert_list(:transaction, from_address: address)

      _transactions_2 =
        2
        |> insert_list(:transaction, from_address: address)

      transactions_3 =
        2
        |> insert_list(:transaction, from_address: address)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "1",
        # page size
        "offset" => "2"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      page1_hashes = Enum.map(response["result"], & &1["hash"])

      assert length(response["result"]) == 2

      for transaction <- transactions_3 do
        assert "#{transaction.hash}" in page1_hashes
      end

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores pagination params when invalid", %{conn: conn} do
      address = insert(:address)

      _transactions_1 =
        2
        |> insert_list(:transaction, from_address: address)

      _transactions_2 =
        2
        |> insert_list(:transaction, from_address: address)

      _transactions_3 =
        2
        |> insert_list(:transaction, from_address: address)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "invalidpage",
        # page size
        "offset" => "invalidoffset"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 6
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores offset param if offset is less than 1", %{conn: conn} do
      address = insert(:address)

      6
      |> insert_list(:transaction, from_address: address)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "1",
        # page size
        "offset" => "0"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 6
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "ignores offset param if offset is over 10,000", %{conn: conn} do
      address = insert(:address)

      6
      |> insert_list(:transaction, from_address: address)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "1",
        # page size
        "offset" => "10_500"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 6
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "with page number with no results", %{conn: conn} do
      address = insert(:address)

      _transactions_1 =
        2
        |> insert_list(:transaction, from_address: address)

      _transactions_2 =
        2
        |> insert_list(:transaction, from_address: address)

      _transactions_3 =
        2
        |> insert_list(:transaction, from_address: address)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address.hash}",
        # page number
        "page" => "5",
        # page size
        "offset" => "2"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No transactions found"
      assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
    end

    test "supports GET and POST requests", %{conn: conn} do
      address = insert(:address)

      :transaction
      |> insert(from_address: address)

      params = %{
        "module" => "account",
        "action" => "pendingtxlist",
        "address" => "#{address.hash}"
      }

      assert get_response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert post_response =
               conn
               |> post("/api", params)
               |> json_response(200)

      assert get_response == post_response
    end
  end

  describe "txlistinternal with no address or transaction hash" do
    setup do
      params = %{
        "module" => "account",
        "action" => "txlistinternal"
      }

      {:ok, %{params: params}}
    end

    # `EthereumJSONRPC.RSK` and `EthereumJSONRPC.Filecoin` variants trace blocks with `trace_block`
    if Application.compile_env(:explorer, :chain_type) not in [:rsk, :filecoin] do
      test "reports the internal transactions not fetched from the node when their storage is disabled", %{
        conn: conn,
        params: params
      } do
        put_internal_transactions_storage_disabled()

        # the blocks without transactions are not traced
        for block_number <- 1..3 do
          :transaction |> insert() |> with_block(insert(:block, number: block_number))
        end

        expect(EthereumJSONRPC.Mox, :json_rpc, 2, fn [%{id: id, params: [block_quantity, _]}], _ ->
          case block_quantity do
            "0x3" -> {:ok, [%{id: id, result: block_traces_with_value_call(3)}]}
            "0x2" -> {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}
          end
        end)

        # block 2 fails to be traced, so the request stops before it
        assert %{
                 "status" => "3",
                 "message" => message,
                 "result" => [%{"blockNumber" => "3"}],
                 "next_block" => "2"
               } =
                 response =
                 conn
                 |> get("/api", Map.put(params, "endblock", "3"))
                 |> json_response(200)

        assert message =~ "endblock=2 and page=1"
        assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)

        # the next request doesn't stop before block 2 once again
        expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, params: ["0x2", _]}], _ ->
          {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}
        end)

        assert %{
                 "status" => "0",
                 "message" => "Failed to fetch internal transactions of block 2 from the node",
                 "result" => nil
               } =
                 conn
                 |> get("/api", Map.put(params, "endblock", "2"))
                 |> json_response(200)
      end

      test "requires startblock for the ascending order when the storage is disabled", %{conn: conn, params: params} do
        put_internal_transactions_storage_disabled()

        # the request is rejected before the node is called
        assert %{
                 "status" => "0",
                 "message" => "startblock is required for sort=asc when internal transactions are traced on the node",
                 "result" => nil
               } =
                 conn
                 |> get("/api", Map.put(params, "sort", "asc"))
                 |> json_response(200)
      end
    end

    test "requires startblock for the ascending order when the deleted zero-value calls are requested", %{
      conn: conn,
      params: params
    } do
      initial_config = Application.get_env(:explorer, Explorer.Migrator.DeleteZeroValueInternalTransactions)

      Application.put_env(
        :explorer,
        Explorer.Migrator.DeleteZeroValueInternalTransactions,
        Keyword.merge(initial_config || [], enabled: true, storage_period: 0)
      )

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Migrator.DeleteZeroValueInternalTransactions, initial_config)
      end)

      # the zero-value calls of block 1 are deleted, so the node is traced for them
      insert(:block, number: 1, timestamp: Timex.shift(Timex.now(), days: -1))
      %{address_id: address_id} = insert(:address_id_to_address_hash, address: insert(:address))
      insert(:deleted_internal_transactions_address_placeholder, address_id: address_id, block_number: 1)

      asc_params = Map.merge(params, %{"include_zero_value" => "true", "sort" => "asc"})

      # the DB items merged with the node ones, and the node ones only (the zero-value calls of `endblock` are deleted)
      for request_params <- [asc_params, Map.put(asc_params, "endblock", "1")] do
        assert %{
                 "status" => "0",
                 "message" => "startblock is required for sort=asc when internal transactions are traced on the node",
                 "result" => nil
               } =
                 conn
                 |> get("/api", request_params)
                 |> json_response(200)
      end
    end

    test "returns empty result, if no internal transactions", %{conn: conn, params: params} do
      response =
        conn
        |> get("/api", params)
        |> json_response(200)

      assert response["message"] =~ "No internal transactions found"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      assert response["result"] == []
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "returns internal transaction", %{conn: conn, params: params} do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)

      transaction =
        :transaction
        |> insert(from_address: address, to_address: address_2)
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        from_address: address,
        to_address: address_2,
        block_number: block.number
      )

      internal_transaction =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          from_address: address,
          to_address: address_2,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.to_address_id)}",
          "value" => "#{internal_transaction.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction.input}",
          "type" => "#{internal_transaction.type}",
          "callType" => "#{internal_transaction.call_type}",
          "gas" => "#{internal_transaction.gas}",
          "gasUsed" => "#{internal_transaction.gas_used}",
          "index" => "#{internal_transaction.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "returns status = 2 for internal transactions not yet processed", %{conn: conn, params: params} do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)
      insert(:pending_block_operation, block_hash: block.hash, block_number: block.number)
      # the pending block is exactly `tolerance` blocks behind the head, so it is not ignored
      insert(:block, number: block.number + pending_head_tolerance())

      transaction =
        :transaction
        |> insert(from_address: address, to_address: address_2)
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        from_address: address,
        to_address: address_2,
        block_number: block.number
      )

      internal_transaction =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          from_address: address,
          to_address: address_2,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.to_address_id)}",
          "value" => "#{internal_transaction.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction.input}",
          "type" => "#{internal_transaction.type}",
          "callType" => "#{internal_transaction.call_type}",
          "gas" => "#{internal_transaction.gas}",
          "gasUsed" => "#{internal_transaction.gas_used}",
          "index" => "#{internal_transaction.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "2"
      assert response["message"] == "Some internal transactions within this block range have not yet been processed"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "returns status = 1 when only blocks within the chain head tolerance are pending", %{
      conn: conn,
      params: params
    } do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)
      internal_transaction = insert_internal_transaction(block, address, address_2)

      # the pending block is one block inside the tolerance window, so it is ignored
      pending_block = insert(:block, number: block.number + 1)
      insert(:pending_block_operation, block_hash: pending_block.hash, block_number: pending_block.number)
      head_block = insert(:block, number: pending_block.number + pending_head_tolerance() - 1)

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert [%{"transactionHash" => transaction_hash}] = response["result"]
      assert transaction_hash == to_string(internal_transaction.transaction.hash)
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)

      # an explicit endblock at or above the head reaches the head as well, so it is tolerated too
      for endblock <- [head_block.number, 99_999_999] do
        assert response =
                 conn
                 |> get("/api/v1", Map.merge(params, %{"startblock" => "#{block.number}", "endblock" => "#{endblock}"}))
                 |> json_response(200)

        assert [_] = response["result"]
        assert response["status"] == "1"
        assert response["message"] == "OK"
      end

      # an explicit endblock below the head is a really bounded range, so the strict check applies
      assert response =
               conn
               |> get("/api/v1", Map.put(params, "endblock", "#{head_block.number - 1}"))
               |> json_response(200)

      assert [_] = response["result"]
      assert response["status"] == "2"
      assert response["message"] == "Some internal transactions within this block range have not yet been processed"
    end

    test "returns status = 2 when the requested endblock is below the chain head tolerance", %{
      conn: conn,
      params: params
    } do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)
      insert_internal_transaction(block, address, address_2)

      pending_block = insert(:block, number: block.number + 1)
      insert(:pending_block_operation, block_hash: pending_block.hash, block_number: pending_block.number)
      insert(:block, number: pending_block.number + pending_head_tolerance() + 1)

      assert response =
               conn
               |> get("/api/v1", Map.put(params, "endblock", "#{pending_block.number}"))
               |> json_response(200)

      assert [_] = response["result"]
      assert response["status"] == "2"
      assert response["message"] == "Some internal transactions within this block range have not yet been processed"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)

      # an endblock below the pending block excludes it from the checked range
      assert response =
               conn
               |> get("/api/v1", Map.put(params, "endblock", "#{block.number}"))
               |> json_response(200)

      assert [_] = response["result"]
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "returns status = 2 when a pending block is exactly tolerance blocks behind the chain head", %{
      conn: conn,
      params: params
    } do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)
      insert_internal_transaction(block, address, address_2)

      pending_block = insert(:block, number: block.number + 1)
      insert(:pending_block_operation, block_hash: pending_block.hash, block_number: pending_block.number)
      insert(:block, number: pending_block.number + pending_head_tolerance())

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert [_] = response["result"]
      assert response["status"] == "2"
      assert response["message"] == "Some internal transactions within this block range have not yet been processed"
    end

    test "returns status = 2 with an empty result when blocks within the chain head tolerance are pending", %{
      conn: conn,
      params: params
    } do
      head_block = insert(:block)
      insert(:pending_block_operation, block_hash: head_block.hash, block_number: head_block.number)

      for request_params <- [params, Map.put(params, "startblock", "#{head_block.number}")] do
        assert response =
                 conn
                 |> get("/api/v1", request_params)
                 |> json_response(200)

        assert response["result"] == []
        assert response["status"] == "2"
        assert response["message"] == "Some internal transactions within this block range have not yet been processed"
        assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
      end
    end

    test "returns status = 2 for pending block 0 when the chain head is below the tolerance", %{
      conn: conn,
      params: params
    } do
      address = insert(:address)
      address_2 = insert(:address)

      genesis_block = insert(:block, number: 0)

      block = insert(:block, number: 1)
      insert_internal_transaction(block, address, address_2)

      # the head block is within the tolerance, so it is ignored
      head_block = insert(:block, number: 2)
      insert(:pending_block_operation, block_hash: head_block.hash, block_number: head_block.number)

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert [_] = response["result"]
      assert response["status"] == "1"
      assert response["message"] == "OK"

      # block 0 is the only block outside the tolerance, so it is still reported
      insert(:pending_block_operation, block_hash: genesis_block.hash, block_number: genesis_block.number)

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert [_] = response["result"]
      assert response["status"] == "2"
      assert response["message"] == "Some internal transactions within this block range have not yet been processed"
    end

    test "returns status = 2 for pending blocks at the chain head when tolerance is disabled", %{
      conn: conn,
      params: params
    } do
      configuration = Application.get_env(:explorer, PendingOperationsHelper)

      Application.put_env(
        :explorer,
        PendingOperationsHelper,
        Keyword.put(configuration, :internal_transactions_pending_head_tolerance, 0)
      )

      on_exit(fn -> Application.put_env(:explorer, PendingOperationsHelper, configuration) end)

      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)
      insert_internal_transaction(block, address, address_2)
      insert(:pending_block_operation, block_hash: block.hash, block_number: block.number)

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert [_] = response["result"]
      assert response["status"] == "2"
      assert response["message"] == "Some internal transactions within this block range have not yet been processed"
    end

    test "returns only non zero value internal transactions by default", %{conn: conn, params: params} do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)

      transaction =
        :transaction
        |> insert(from_address: address, to_address: address_2)
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        from_address: address,
        to_address: address_2,
        block_number: block.number
      )

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 2,
        value: 0,
        from_address: address,
        to_address: address_2,
        block_number: block.number
      )

      internal_transaction =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          from_address: address,
          to_address: address_2,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.to_address_id)}",
          "value" => "#{internal_transaction.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction.input}",
          "type" => "#{internal_transaction.type}",
          "callType" => "#{internal_transaction.call_type}",
          "gas" => "#{internal_transaction.gas}",
          "gasUsed" => "#{internal_transaction.gas_used}",
          "index" => "#{internal_transaction.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "with zero value internal transactions when `include_zero_value=true` param is provided", %{
      conn: conn,
      params: params
    } do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)

      transaction =
        :transaction
        |> insert(from_address: address, to_address: address_2)
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        from_address: address,
        to_address: address_2,
        block_number: block.number
      )

      internal_transaction_a =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          from_address: address,
          to_address: address_2,
          block_number: block.number
        )

      internal_transaction_b =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 2,
          value: 0,
          from_address: address,
          to_address: address_2,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_b.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_b.to_address_id)}",
          "value" => "#{internal_transaction_b.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction_b.input}",
          "type" => "#{internal_transaction_b.type}",
          "callType" => "#{internal_transaction_b.call_type}",
          "gas" => "#{internal_transaction_b.gas}",
          "gasUsed" => "#{internal_transaction_b.gas_used}",
          "index" => "#{internal_transaction_b.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction_b.error}"
        }
        |> Map.merge(expected_l1_fee_fields()),
        %{
          "blockNumber" => "#{internal_transaction_a.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_a.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_a.to_address_id)}",
          "value" => "#{internal_transaction_a.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction_a.input}",
          "type" => "#{internal_transaction_a.type}",
          "callType" => "#{internal_transaction_a.call_type}",
          "gas" => "#{internal_transaction_a.gas}",
          "gasUsed" => "#{internal_transaction_a.gas_used}",
          "index" => "#{internal_transaction_a.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction_a.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api/v1", Map.merge(params, %{"include_zero_value" => "true"}))
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end
  end

  describe "txlistinternal with txhash" do
    test "with an invalid txhash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid txhash format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "with a txhash that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "0x40eb908387324f2b575b4879cd9d7188f69c8fc9d87c901b9e2daaea4b442170"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No internal transactions found"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "response includes all the expected fields", %{conn: conn} do
      address = insert(:address)
      contract_address = insert(:contract_address)

      block = insert(:block)

      transaction =
        :transaction
        |> insert(from_address: address, to_address: nil)
        |> with_contract_creation(contract_address)
        |> with_block(block)

      internal_transaction =
        :internal_transaction_create
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 0,
          value: 1,
          from_address: address,
          created_contract_code: contract_address.contract_code,
          created_contract_address: contract_address,
          block_number: transaction.block_number
        )

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}"
      }

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.to_address_id)}",
          "value" => "#{internal_transaction.value.value}",
          "contractAddress" => "#{contract_address.hash}",
          "input" => "",
          "type" => "#{internal_transaction.type}",
          "callType" => "#{internal_transaction.call_type}",
          "gas" => "#{internal_transaction.gas}",
          "gasUsed" => "#{internal_transaction.gas_used}",
          "index" => "#{internal_transaction.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "status = 2 if the block is pending", %{conn: conn} do
      address = insert(:address)
      contract_address = insert(:contract_address)

      block = insert(:block)
      insert(:pending_block_operation, block_hash: block.hash, block_number: block.number)

      transaction =
        :transaction
        |> insert(from_address: address, to_address: nil)
        |> with_contract_creation(contract_address)
        |> with_block(block)

      _internal_transaction =
        :internal_transaction_create
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 0,
          value: 1,
          from_address: address,
          created_contract_code: contract_address.contract_code,
          created_contract_address: contract_address,
          block_number: transaction.block_number
        )

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}"
      }

      expected_result = []

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "2"
      assert response["message"] == "Internal transactions for this transaction have not been processed yet"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "isError is true if internal transaction has an error", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      internal_transaction_details = [
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        type: :reward,
        error: "some error",
        block_number: transaction.block_number
      ]

      insert(:internal_transaction_create, internal_transaction_details)

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}"
      }

      assert %{"result" => [found_internal_transaction]} =
               response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert found_internal_transaction["isError"] == "1"
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "with transaction with multiple internal transactions", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      for index <- 0..2 do
        insert(:internal_transaction_create,
          transaction: transaction,
          transaction_index: transaction.index,
          index: index,
          block_number: transaction.block_number,
          value: 1
        )
      end

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}"
      }

      assert %{"result" => found_internal_transactions} =
               response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(found_internal_transactions) == 3
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "returns only non zero value internal transactions by default", %{conn: conn} do
      block = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        block_number: block.number
      )

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 2,
        value: 0,
        block_number: block.number
      )

      internal_transaction =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.to_address_id)}",
          "value" => "#{internal_transaction.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction.input}",
          "type" => "#{internal_transaction.type}",
          "callType" => "#{internal_transaction.call_type}",
          "gas" => "#{internal_transaction.gas}",
          "gasUsed" => "#{internal_transaction.gas_used}",
          "index" => "#{internal_transaction.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}"
      }

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "with zero value internal transactions when `include_zero_value=true` param is provided", %{conn: conn} do
      block = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        block_number: block.number
      )

      internal_transaction_a =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          block_number: block.number
        )

      internal_transaction_b =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 2,
          value: 0,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{internal_transaction_b.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_b.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_b.to_address_id)}",
          "value" => "#{internal_transaction_b.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction_b.input}",
          "type" => "#{internal_transaction_b.type}",
          "callType" => "#{internal_transaction_b.call_type}",
          "gas" => "#{internal_transaction_b.gas}",
          "gasUsed" => "#{internal_transaction_b.gas_used}",
          "index" => "#{internal_transaction_b.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction_b.error}"
        }
        |> Map.merge(expected_l1_fee_fields()),
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_a.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_a.to_address_id)}",
          "value" => "#{internal_transaction_a.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction_a.input}",
          "type" => "#{internal_transaction_a.type}",
          "callType" => "#{internal_transaction_a.call_type}",
          "gas" => "#{internal_transaction_a.gas}",
          "gasUsed" => "#{internal_transaction_a.gas_used}",
          "index" => "#{internal_transaction_a.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction_a.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}",
        "include_zero_value" => "true"
      }

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "via on-demand fetcher", %{conn: conn} do
      original_config = Application.get_env(:explorer, Explorer.Migrator.DeleteZeroValueInternalTransactions)

      Application.put_env(:explorer, Explorer.Migrator.DeleteZeroValueInternalTransactions,
        enabled: true,
        storage_period: 0
      )

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Migrator.DeleteZeroValueInternalTransactions, original_config)
      end)

      transaction = :transaction |> insert() |> with_block()

      mock_contract_creation_trace_fetching(transaction)

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "callType" => "",
          "contractAddress" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
          "errCode" => "",
          "from" => "0x117b358218da5a4f647072ddb50ded038ed63d17",
          "gas" => "67317",
          "gasUsed" => "67317",
          "index" => "0",
          "input" => "",
          "isError" => "0",
          "timeStamp" => "#{DateTime.to_unix(transaction.block.timestamp)}",
          "to" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
          "transactionHash" => "#{transaction.hash}",
          "type" => "create",
          "value" => "0"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}",
        "include_zero_value" => "true"
      }

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "via on-demand fetcher when the internal transactions storage is disabled", %{conn: conn} do
      original_config = Application.get_env(:explorer, Explorer.Chain.InternalTransaction)

      Application.put_env(
        :explorer,
        Explorer.Chain.InternalTransaction,
        Keyword.merge(original_config || [], storage_disabled?: true)
      )

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Chain.InternalTransaction, original_config)
      end)

      transaction = :transaction |> insert() |> with_block()

      mock_contract_creation_trace_fetching(transaction)

      # zero-value calls are not requested by default, which doesn't affect contract creations
      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "txhash" => "#{transaction.hash}"
      }

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert [
               %{
                 "contractAddress" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
                 "from" => "0x117b358218da5a4f647072ddb50ded038ed63d17",
                 "transactionHash" => transaction_hash,
                 "type" => "create"
               }
             ] = response["result"]

      assert transaction_hash == to_string(transaction.hash)
      assert response["status"] == "1"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end
  end

  describe "txlistinternal with address" do
    # `EthereumJSONRPC.RSK` and `EthereumJSONRPC.Filecoin` variants trace whole blocks instead of transactions
    if Application.compile_env(:explorer, :chain_type) not in [:rsk, :filecoin] do
      test "pages the internal transactions merged from the DB and the node when their storage is disabled", %{
        conn: conn
      } do
        put_internal_transactions_storage_disabled(false)

        address = insert(:address)
        address_hash_str = to_string(address.hash)

        # an older contract creation is stored in the DB
        creation_transaction = :transaction |> insert() |> with_block(insert(:block, number: 100))

        insert(:internal_transaction_create,
          transaction: creation_transaction,
          transaction_index: creation_transaction.index,
          index: 1,
          from_address: address,
          block_number: creation_transaction.block_number
        )

        # a newer call is fetched from the node
        call_transaction = :transaction |> insert() |> with_block(insert(:block, number: 200))

        insert(:deleted_internal_transactions_address_placeholder,
          address_id: AddressIdToAddressHash.find_or_create(address.hash).address_id,
          block_number: call_transaction.block_number,
          count_tos: 0,
          count_froms: 1
        )

        expect(EthereumJSONRPC.Mox, :json_rpc, 2, fn [%{id: id, params: _}], _ ->
          {:ok,
           [
             %{
               id: id,
               result: %{
                 "type" => "CALL",
                 "from" => "0x117b358218da5a4f647072ddb50ded038ed63d17",
                 "to" => address_hash_str,
                 "value" => "0x0",
                 "gas" => "0x106f5",
                 "gasUsed" => "0x106f5",
                 "input" => "0x",
                 "output" => "0x",
                 "calls" => [
                   %{
                     "type" => "CALL",
                     "from" => address_hash_str,
                     "to" => "0x4200000000000000000000000000000000000015",
                     "value" => "0x1",
                     "gas" => "0xe9a3c",
                     "gasUsed" => "0x4a28",
                     "input" => "0x",
                     "output" => "0x"
                   }
                 ]
               }
             }
           ]}
        end)

        params = %{
          "module" => "account",
          "action" => "txlistinternal",
          "address" => address_hash_str,
          "offset" => "1"
        }

        assert %{"result" => [%{"blockNumber" => "200", "type" => "call"}]} =
                 conn
                 |> get("/api", Map.put(params, "page", "1"))
                 |> json_response(200)

        assert %{"result" => [%{"blockNumber" => "100", "type" => "create"}]} =
                 response =
                 conn
                 |> get("/api", Map.put(params, "page", "2"))
                 |> json_response(200)

        assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
      end

      test "reports the internal transactions not fetched from the node within the request when their storage is disabled",
           %{conn: conn} do
        put_internal_transactions_storage_disabled()

        address = insert(:address)
        address_hash_str = to_string(address.hash)
        address_id = AddressIdToAddressHash.find_or_create(address.hash).address_id

        for block_number <- 1..7 do
          insert(:block, number: block_number)

          insert(:deleted_internal_transactions_address_placeholder,
            address_id: address_id,
            block_number: block_number,
            count_tos: 1,
            count_froms: 0
          )
        end

        # blocks 7 and 1 transfer value to the address, and the blocks between them have zero-value calls to it only
        expect(EthereumJSONRPC.Mox, :json_rpc, 7, fn requests, _ ->
          {:ok,
           Enum.map(requests, fn %{id: id, params: [block_quantity, _]} ->
             %{
               id: id,
               result: [
                 %{
                   "result" => %{
                     "calls" => [
                       %{
                         "from" => "0x4200000000000000000000000000000000000015",
                         "gas" => "0xe9a3c",
                         "gasUsed" => "0x4a28",
                         "input" => "0x",
                         "output" => "0x",
                         "to" => address_hash_str,
                         "type" => "CALL",
                         "value" => if(block_quantity in ["0x7", "0x1"], do: "0x1", else: "0x0")
                       }
                     ],
                     "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
                     "gas" => "0xf4240",
                     "gasUsed" => "0xb6f9",
                     "input" => "0x",
                     "output" => "0x",
                     "to" => "0x4200000000000000000000000000000000000015",
                     "type" => "CALL",
                     "value" => "0x0"
                   },
                   "txHash" => "0x" <> String.pad_leading(String.trim_leading(block_quantity, "0x"), 64, "0")
                 }
               ]
             }
           end)}
        end)

        params = %{
          "module" => "account",
          "action" => "txlistinternal",
          "address" => address_hash_str,
          "offset" => "1"
        }

        assert %{"status" => "1", "result" => [%{"blockNumber" => "7"}]} =
                 conn
                 |> get("/api", Map.put(params, "page", "1"))
                 |> json_response(200)

        # the rounds of the request are over before it finds anything after block 7
        assert %{"status" => "3", "message" => message, "result" => [], "next_block" => "1"} =
                 response =
                 conn
                 |> get("/api", Map.put(params, "page", "2"))
                 |> json_response(200)

        assert message =~ "endblock=1 and page=1"
        assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)

        # the second internal transaction is the first one of the new block range
        assert %{"status" => "1", "result" => [%{"blockNumber" => "1"}]} =
                 conn
                 |> get("/api", Map.merge(params, %{"endblock" => "1", "page" => "1"}))
                 |> json_response(200)
      end
    end

    test "with an invalid address", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "returns status = 1 when only blocks within the chain head tolerance are pending", %{
      conn: conn
    } do
      address = insert(:address)
      address_2 = insert(:address)

      block = insert(:block)
      internal_transaction = insert_internal_transaction(block, address, address_2)

      pending_block = insert(:block, number: block.number + 1)
      insert(:pending_block_operation, block_hash: pending_block.hash, block_number: pending_block.number)

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}"
      }

      # the pending block is the head, so it is ignored with and without an endblock reaching the head
      for request_params <- [params, Map.put(params, "endblock", "99999999")] do
        assert response =
                 conn
                 |> get("/api", request_params)
                 |> json_response(200)

        assert [%{"transactionHash" => transaction_hash}] = response["result"]
        assert transaction_hash == to_string(internal_transaction.transaction.hash)
        assert response["status"] == "1"
        assert response["message"] == "OK"
        assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
      end

      # once the chain moves on, the pending block leaves the tolerance window
      insert(:block, number: pending_block.number + pending_head_tolerance())

      for request_params <- [params, Map.put(params, "endblock", "#{pending_block.number}")] do
        assert response =
                 conn
                 |> get("/api", request_params)
                 |> json_response(200)

        assert [_] = response["result"]
        assert response["status"] == "2"
        assert response["message"] == "Some internal transactions within this block range have not yet been processed"
      end
    end

    test "returns status = 2 with an empty result when blocks within the chain head tolerance are pending", %{
      conn: conn
    } do
      address = insert(:address)

      head_block = insert(:block)
      insert(:pending_block_operation, block_hash: head_block.hash, block_number: head_block.number)

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}",
        "startblock" => "#{head_block.number}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "2"
      assert response["message"] == "Some internal transactions within this block range have not yet been processed"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "with a address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No internal transactions found"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "doesn't raise when startblock exceeds postgres integer range", %{conn: conn} do
      address = insert(:address)

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}",
        "startblock" => "2147483648",
        "endblock" => "7483099"
      }

      conn
      |> get("/api", params)
      |> json_response(200)
    end

    test "response includes all the expected fields", %{conn: conn} do
      address = insert(:address)
      contract_address = insert(:contract_address)

      block = insert(:block)

      transaction =
        :transaction
        |> insert(from_address: address, to_address: nil)
        |> with_contract_creation(contract_address)
        |> with_block(block)

      internal_transaction =
        :internal_transaction_create
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 0,
          from_address: address,
          created_contract_code: contract_address.contract_code,
          created_contract_address: contract_address,
          block_number: block.number
        )

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}"
      }

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.to_address_id)}",
          "value" => "#{internal_transaction.value.value}",
          "contractAddress" => "#{contract_address.hash}",
          "input" => "",
          "type" => "#{internal_transaction.type}",
          "callType" => "#{internal_transaction.call_type}",
          "gas" => "#{internal_transaction.gas}",
          "gasUsed" => "#{internal_transaction.gas_used}",
          "isError" => "0",
          "index" => "#{internal_transaction.index}",
          "transactionHash" => "#{transaction.hash}",
          "errCode" => "#{internal_transaction.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      response =
        conn
        |> get("/api", params)
        |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "isError is true if internal transaction has an error", %{conn: conn} do
      address = insert(:address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      internal_transaction_details = [
        from_address: address,
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        type: :reward,
        error: "some error",
        block_number: transaction.block_number
      ]

      insert(:internal_transaction_create, internal_transaction_details)

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}"
      }

      assert %{"result" => [found_internal_transaction]} =
               response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert found_internal_transaction["isError"] == "1"
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "with transaction with multiple internal transactions", %{conn: conn} do
      address = insert(:address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      for index <- 0..2 do
        internal_transaction_details = %{
          from_address: address,
          transaction: transaction,
          transaction_index: transaction.index,
          index: index,
          block_number: transaction.block_number,
          value: 1
        }

        insert(:internal_transaction_create, internal_transaction_details)
      end

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}"
      }

      assert %{"result" => found_internal_transactions} =
               response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(found_internal_transactions) == 3
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "returns only non zero value internal transactions by default", %{conn: conn} do
      address = insert(:address)

      block = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        from_address: address,
        block_number: block.number
      )

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 2,
        value: 0,
        from_address: address,
        block_number: block.number
      )

      internal_transaction =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          from_address: address,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction.to_address_id)}",
          "value" => "#{internal_transaction.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction.input}",
          "type" => "#{internal_transaction.type}",
          "callType" => "#{internal_transaction.call_type}",
          "gas" => "#{internal_transaction.gas}",
          "gasUsed" => "#{internal_transaction.gas_used}",
          "index" => "#{internal_transaction.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}"
      }

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end

    test "with zero value internal transactions when `include_zero_value=true` param is provided", %{conn: conn} do
      address = insert(:address)

      block = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(block)

      :internal_transaction
      |> insert(
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        value: 1,
        from_address: address,
        block_number: block.number
      )

      internal_transaction_a =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 1,
          value: 2,
          from_address: address,
          block_number: block.number
        )

      internal_transaction_b =
        :internal_transaction
        |> insert(
          transaction: transaction,
          transaction_index: transaction.index,
          index: 2,
          value: 0,
          from_address: address,
          block_number: block.number
        )

      expected_result = [
        %{
          "blockNumber" => "#{transaction.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_b.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_b.to_address_id)}",
          "value" => "#{internal_transaction_b.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction_b.input}",
          "type" => "#{internal_transaction_b.type}",
          "callType" => "#{internal_transaction_b.call_type}",
          "gas" => "#{internal_transaction_b.gas}",
          "gasUsed" => "#{internal_transaction_b.gas_used}",
          "index" => "#{internal_transaction_b.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction_b.error}"
        }
        |> Map.merge(expected_l1_fee_fields()),
        %{
          "blockNumber" => "#{internal_transaction_a.block_number}",
          "timeStamp" => "#{DateTime.to_unix(block.timestamp)}",
          "from" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_a.from_address_id)}",
          "to" => "#{AddressIdToAddressHash.id_to_hash(internal_transaction_a.to_address_id)}",
          "value" => "#{internal_transaction_a.value.value}",
          "contractAddress" => "",
          "input" => "#{internal_transaction_a.input}",
          "type" => "#{internal_transaction_a.type}",
          "callType" => "#{internal_transaction_a.call_type}",
          "gas" => "#{internal_transaction_a.gas}",
          "gasUsed" => "#{internal_transaction_a.gas_used}",
          "index" => "#{internal_transaction_a.index}",
          "transactionHash" => "#{transaction.hash}",
          "isError" => "0",
          "errCode" => "#{internal_transaction_a.error}"
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      params = %{
        "module" => "account",
        "action" => "txlistinternal",
        "address" => "#{address.hash}",
        "include_zero_value" => "true"
      }

      assert response =
               conn
               |> get("/api/v1", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
    end
  end

  describe "tokentx" do
    test "with missing address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokentx"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "address is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No token transfers found"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "returns only ERC-20 transfers", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      erc721_token = insert(:token, %{type: "ERC-721"})

      erc721_token_transfer =
        insert(:token_transfer, %{
          token_contract_address: erc721_token.contract_address,
          token_ids: [666],
          token_type: "ERC-721",
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        })

      erc1155_token = insert(:token, %{type: "ERC-1155"})

      erc1155_token_transfer =
        insert(:token_transfer, %{
          token_contract_address: erc1155_token.contract_address,
          token_ids: [666],
          amounts: [1],
          token_type: "ERC-1155",
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        })

      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => to_string(erc721_token_transfer.from_address.hash)
      }

      assert response =
               %{"message" => "No token transfers found", "result" => [], "status" => "0"} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)

      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => to_string(erc1155_token_transfer.from_address.hash)
      }

      assert response =
               %{"message" => "No token transfers found", "result" => [], "status" => "0"} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "returns ERC-7984 transfers with confidential amounts", %{conn: conn} do
      transaction =
        %{block: block} =
        :transaction
        |> insert()
        |> with_block()

      erc7984_token = insert(:token, %{type: "ERC-7984"})

      token_transfer =
        insert(:token_transfer,
          block: transaction.block,
          transaction: transaction,
          block_number: block.number,
          token_contract_address: erc7984_token.contract_address,
          token_type: "ERC-7984",
          amount: nil
        )

      params = %{
        "module" => "account",
        "action" => "token7984tx",
        "address" => to_string(token_transfer.from_address.hash)
      }

      expected_result = [
        %{
          "blockNumber" => to_string(transaction.block_number),
          "timeStamp" => to_string(DateTime.to_unix(block.timestamp)),
          "hash" => to_string(token_transfer.transaction_hash),
          "nonce" => to_string(transaction.nonce),
          "blockHash" => to_string(block.hash),
          "from" => to_string(token_transfer.from_address_hash),
          "contractAddress" => to_string(token_transfer.token_contract_address_hash),
          "to" => to_string(token_transfer.to_address_hash),
          "value" => nil,
          "tokenName" => erc7984_token.name,
          "tokenSymbol" => erc7984_token.symbol,
          "tokenDecimal" => to_string(erc7984_token.decimals),
          "transactionIndex" => to_string(transaction.index),
          "gas" => to_string(transaction.gas),
          "gasPrice" => to_string(transaction.gas_price.value),
          "gasUsed" => to_string(transaction.gas_used),
          "cumulativeGasUsed" => to_string(transaction.cumulative_gas_used),
          "input" => to_string(transaction.input),
          "confirmations" => "0",
          "functionName" => "",
          "methodId" => ""
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(token7984tx_schema(), response)
    end

    test "returns all the required fields", %{conn: conn} do
      transaction =
        %{block: block} =
        :transaction
        |> insert()
        |> with_block()

      token_transfer =
        insert(:token_transfer, block: transaction.block, transaction: transaction, block_number: block.number)

      {:ok, token} = Chain.token_from_address_hash(token_transfer.token_contract_address_hash)

      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => to_string(token_transfer.from_address.hash)
      }

      expected_result = [
        %{
          "blockNumber" => to_string(transaction.block_number),
          "timeStamp" => to_string(DateTime.to_unix(block.timestamp)),
          "hash" => to_string(token_transfer.transaction_hash),
          "nonce" => to_string(transaction.nonce),
          "blockHash" => to_string(block.hash),
          "from" => to_string(token_transfer.from_address_hash),
          "contractAddress" => to_string(token_transfer.token_contract_address_hash),
          "to" => to_string(token_transfer.to_address_hash),
          "value" => to_string(token_transfer.amount),
          "tokenName" => token.name,
          "tokenSymbol" => token.symbol,
          "tokenDecimal" => to_string(token.decimals),
          "transactionIndex" => to_string(transaction.index),
          "gas" => to_string(transaction.gas),
          "gasPrice" => to_string(transaction.gas_price.value),
          "gasUsed" => to_string(transaction.gas_used),
          "cumulativeGasUsed" => to_string(transaction.cumulative_gas_used),
          "input" => to_string(transaction.input),
          "confirmations" => "0",
          "functionName" => "",
          "methodId" => ""
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "returns empty strings for a token without name, symbol and decimals", %{conn: conn} do
      transaction = :transaction |> insert() |> with_block()
      token = insert(:token, name: nil, symbol: nil, decimals: nil)

      token_transfer =
        insert(:token_transfer,
          block: transaction.block,
          transaction: transaction,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address
        )

      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => to_string(token_transfer.from_address.hash)
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert [%{"tokenName" => "", "tokenSymbol" => "", "tokenDecimal" => ""}] = response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "does not crash when token record is missing and tt denormalization finished", %{conn: conn} do
      old_tt_denormalization_finished = BackgroundMigrations.get_tt_denormalization_finished()
      BackgroundMigrations.set_tt_denormalization_finished(true)

      on_exit(fn ->
        BackgroundMigrations.set_tt_denormalization_finished(old_tt_denormalization_finished)
      end)

      transaction =
        %{block: block} =
        :transaction
        |> insert()
        |> with_block()

      token_transfer =
        insert(:token_transfer, block: transaction.block, transaction: transaction, block_number: block.number)

      # Delete the token record to simulate a missing token (e.g. race condition during indexing)
      {:ok, token} = Chain.token_from_address_hash(token_transfer.token_contract_address_hash)
      Repo.delete(token)

      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => to_string(token_transfer.from_address.hash)
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert [result] = response["result"]
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert result["tokenName"] == ""
      assert result["tokenSymbol"] == ""
      assert result["tokenDecimal"] == ""
      assert result["hash"] == to_string(token_transfer.transaction_hash)
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid contract address", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
        "contractaddress" => "invalid"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid contract address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "filters results by contract address", %{conn: conn} do
      address = insert(:address)

      contract_address = insert(:contract_address)

      insert(:token, contract_address: contract_address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        from_address: address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      insert(:token_transfer,
        from_address: address,
        token_contract_address: contract_address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      params = %{
        "module" => "account",
        "action" => "tokentx",
        "address" => to_string(address.hash),
        "contractaddress" => to_string(contract_address.hash)
      }

      assert response =
               %{"result" => [result]} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert result["contractAddress"] == to_string(contract_address.hash)
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end
  end

  describe "tokennfttx" do
    setup do
      %{params: %{"module" => "account", "action" => "tokennfttx"}}
    end

    test "API endpoint works after `transactions` table denormalization finished", %{conn: conn, params: params} do
      BackgroundMigrations.set_tt_denormalization_finished(true)

      address = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      token = insert(:token, name: "NFT", type: "ERC-721")

      insert(:token_transfer,
        transaction: transaction,
        from_address: address,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_type: token.type,
        token_ids: [100_500]
      )

      new_params =
        params
        |> Map.put("address", Explorer.Chain.Hash.to_string(address.hash))

      response =
        conn
        |> get("/api", new_params)

      assert response.status == 200
      BackgroundMigrations.set_tt_denormalization_finished(false)
    end

    test "with missing address and contract address hash", %{conn: conn, params: params} do
      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] == "Query parameter address or contractaddress is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn, params: params} do
      params = Map.merge(params, %{"address" => "badhash"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn, params: params} do
      params = Map.merge(params, %{"address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No token transfers found"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "has correct value for ERC-721", %{conn: conn, params: params} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_address = insert(:contract_address)
      insert(:token, %{contract_address: token_address, type: "ERC-721"})

      token_transfer =
        insert(:token_transfer, %{
          token_contract_address: token_address,
          token_ids: [666],
          token_type: "ERC-721",
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        })

      {:ok, _} = Chain.token_from_address_hash(token_transfer.token_contract_address_hash)

      params = Map.merge(params, %{"address" => to_string(token_transfer.from_address.hash)})

      assert response =
               %{"result" => [result]} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert result["tokenID"] == to_string(List.first(token_transfer.token_ids))
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "returns all the required fields", %{conn: conn, params: params} do
      transaction =
        %{block: block} =
        :transaction
        |> insert()
        |> with_block()

      token_address = insert(:contract_address)
      token = insert(:token, contract_address: token_address, type: "ERC-721")

      token_transfer =
        insert(:token_transfer,
          block: transaction.block,
          transaction: transaction,
          block_number: block.number,
          token_ids: [1010],
          token_type: token.type,
          token_contract_address: token_address
        )

      params = Map.merge(params, %{"address" => to_string(token_transfer.from_address.hash)})

      expected_result = [
        %{
          "blockNumber" => to_string(transaction.block_number),
          "timeStamp" => to_string(DateTime.to_unix(block.timestamp)),
          "hash" => to_string(token_transfer.transaction_hash),
          "nonce" => to_string(transaction.nonce),
          "blockHash" => to_string(block.hash),
          "from" => to_string(token_transfer.from_address_hash),
          "contractAddress" => to_string(token_transfer.token_contract_address_hash),
          "to" => to_string(token_transfer.to_address_hash),
          "tokenName" => token.name,
          "tokenSymbol" => token.symbol,
          "tokenDecimal" => to_string(token.decimals),
          "transactionIndex" => to_string(transaction.index),
          "gas" => to_string(transaction.gas),
          "gasPrice" => to_string(transaction.gas_price.value),
          "gasUsed" => to_string(transaction.gas_used),
          "cumulativeGasUsed" => to_string(transaction.cumulative_gas_used),
          "input" => to_string(transaction.input),
          "confirmations" => "0",
          "tokenID" => "1010",
          "functionName" => "",
          "methodId" => ""
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid contract address", %{conn: conn, params: params} do
      params =
        Map.merge(params, %{"address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b", "contractaddress" => "invalid"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid contract address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "filters results by contract address", %{conn: conn, params: params} do
      address = insert(:address)

      contract_address = insert(:contract_address)

      insert(:token, contract_address: contract_address, type: "ERC-721")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        from_address: address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      insert(:token_transfer,
        from_address: address,
        token_contract_address: contract_address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_ids: [123]
      )

      params =
        Map.merge(params, %{"address" => to_string(address.hash), "contractaddress" => to_string(contract_address.hash)})

      assert response =
               %{"result" => [result]} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert result["contractAddress"] == to_string(contract_address.hash)
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "Check pagination and ordering (page, offset, sort parameters)", %{conn: conn, params: params} do
      address = insert(:address)

      erc_721_token = insert(:token, type: "ERC-721")

      erc_721_tt =
        for x <- 0..50 do
          transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            from_address: address,
            token_contract_address: erc_721_token.contract_address,
            token_ids: [x]
          )
        end

      # sort: asc
      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 25, "page" => 1, "sort" => "asc"})

      assert %{"result" => token_transfers_1} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 25, "page" => 2, "sort" => "asc"})

      assert %{"result" => token_transfers_2} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 25, "page" => 3, "sort" => "asc"})

      assert %{"result" => token_transfers_3} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert Enum.at(token_transfers_1, 0)["hash"] == to_string(Enum.at(erc_721_tt, 0).transaction_hash)
      assert Enum.at(token_transfers_1, 24)["hash"] == to_string(Enum.at(erc_721_tt, 24).transaction_hash)
      assert Enum.at(token_transfers_2, 0)["hash"] == to_string(Enum.at(erc_721_tt, 25).transaction_hash)
      assert Enum.at(token_transfers_2, 24)["hash"] == to_string(Enum.at(erc_721_tt, 49).transaction_hash)
      assert Enum.at(token_transfers_3, 0)["hash"] == to_string(Enum.at(erc_721_tt, 50).transaction_hash)
      assert Enum.count(token_transfers_3) == 1

      # sort: desc
      erc_721_tt_reversed = Enum.reverse(erc_721_tt)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 25, "page" => 1, "sort" => "desc"})

      assert %{"result" => token_transfers_1} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 25, "page" => 2, "sort" => "desc"})

      assert %{"result" => token_transfers_2} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 25, "page" => 3, "sort" => "desc"})

      assert %{"result" => token_transfers_3} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert Enum.at(token_transfers_1, 0)["hash"] == to_string(Enum.at(erc_721_tt_reversed, 0).transaction_hash)
      assert Enum.at(token_transfers_1, 24)["hash"] == to_string(Enum.at(erc_721_tt_reversed, 24).transaction_hash)
      assert Enum.at(token_transfers_2, 0)["hash"] == to_string(Enum.at(erc_721_tt_reversed, 25).transaction_hash)
      assert Enum.at(token_transfers_2, 24)["hash"] == to_string(Enum.at(erc_721_tt_reversed, 49).transaction_hash)
      assert Enum.at(token_transfers_3, 0)["hash"] == to_string(Enum.at(erc_721_tt_reversed, 50).transaction_hash)
      assert Enum.count(token_transfers_3) == 1
    end
  end

  describe "token1155tx" do
    setup do
      %{params: %{"module" => "account", "action" => "token1155tx"}}
    end

    test "API endpoint works after `transactions` table denormalization finished", %{conn: conn, params: params} do
      old_tt_denormalization_finished = BackgroundMigrations.get_tt_denormalization_finished()
      BackgroundMigrations.set_tt_denormalization_finished(true)

      on_exit(fn ->
        BackgroundMigrations.set_tt_denormalization_finished(old_tt_denormalization_finished)
      end)

      address = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      token = insert(:token, name: "NFT", type: "ERC-1155")

      insert(:token_transfer,
        transaction: transaction,
        from_address: address,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_type: token.type,
        token_ids: [10, 20, 30],
        amounts: [100, 200, 300]
      )

      new_params =
        params
        |> Map.put("address", Explorer.Chain.Hash.to_string(address.hash))

      response =
        conn
        |> get("/api", new_params)

      assert response.status == 200
    end

    test "with missing address and contract address hash", %{conn: conn, params: params} do
      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] == "Query parameter address or contractaddress is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn, params: params} do
      params = Map.merge(params, %{"address" => "badhash"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn, params: params} do
      params = Map.merge(params, %{"address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No token transfers found"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "has correct value for single ERC-1155", %{conn: conn, params: params} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_address = insert(:contract_address)
      insert(:token, %{contract_address: token_address, type: "ERC-1155"})

      token_transfer =
        insert(:token_transfer, %{
          token_contract_address: token_address,
          token_ids: [666],
          token_type: "ERC-1155",
          amount: 1,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        })

      {:ok, _} = Chain.token_from_address_hash(token_transfer.token_contract_address_hash)

      params = Map.merge(params, %{"address" => to_string(token_transfer.from_address.hash)})

      assert response =
               %{"result" => results} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(results) == 1

      [result] = results

      assert result["tokenID"] == to_string(List.first(token_transfer.token_ids))
      assert result["tokenValue"] == to_string(token_transfer.amount)
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "has correct value for multiple ERC-1155", %{conn: conn, params: params} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_address = insert(:contract_address)
      insert(:token, %{contract_address: token_address, type: "ERC-1155"})

      token_transfer =
        insert(:token_transfer, %{
          token_contract_address: token_address,
          token_ids: [669, 999, 1337],
          amounts: [1, 2, 10],
          token_type: "ERC-1155",
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        })

      {:ok, _} = Chain.token_from_address_hash(token_transfer.token_contract_address_hash)

      params = Map.merge(params, %{"address" => to_string(token_transfer.from_address.hash)})

      assert response =
               %{"result" => results} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(results) == 3

      [result1, result2, result3] = results
      assert result1["tokenID"] == to_string(Enum.at(token_transfer.token_ids, 2))
      assert result1["tokenValue"] == to_string(Enum.at(token_transfer.amounts, 2))

      assert result2["tokenID"] == to_string(Enum.at(token_transfer.token_ids, 1))
      assert result2["tokenValue"] == to_string(Enum.at(token_transfer.amounts, 1))

      assert result3["tokenID"] == to_string(Enum.at(token_transfer.token_ids, 0))
      assert result3["tokenValue"] == to_string(Enum.at(token_transfer.amounts, 0))

      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "returns all the required fields", %{conn: conn, params: params} do
      transaction =
        %{block: block} =
        :transaction
        |> insert()
        |> with_block()

      token_address = insert(:contract_address)
      token = insert(:token, contract_address: token_address, type: "ERC-1155")

      token_transfer =
        insert(:token_transfer,
          block: transaction.block,
          token_type: token.type,
          transaction: transaction,
          block_number: block.number,
          token_ids: [1010],
          token_contract_address: token_address,
          amount: 5
        )

      params = Map.merge(params, %{"address" => to_string(token_transfer.from_address.hash)})

      expected_result = [
        %{
          "blockNumber" => to_string(transaction.block_number),
          "timeStamp" => to_string(DateTime.to_unix(block.timestamp)),
          "hash" => to_string(token_transfer.transaction_hash),
          "nonce" => to_string(transaction.nonce),
          "blockHash" => to_string(block.hash),
          "from" => to_string(token_transfer.from_address_hash),
          "contractAddress" => to_string(token_transfer.token_contract_address_hash),
          "to" => to_string(token_transfer.to_address_hash),
          "tokenName" => token.name,
          "tokenSymbol" => token.symbol,
          "tokenDecimal" => to_string(token.decimals),
          "transactionIndex" => to_string(transaction.index),
          "gas" => to_string(transaction.gas),
          "gasPrice" => to_string(transaction.gas_price.value),
          "gasUsed" => to_string(transaction.gas_used),
          "cumulativeGasUsed" => to_string(transaction.cumulative_gas_used),
          "input" => to_string(transaction.input),
          "confirmations" => "0",
          "tokenID" => "1010",
          "tokenValue" => "5",
          "functionName" => "",
          "methodId" => ""
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid contract address", %{conn: conn, params: params} do
      params =
        Map.merge(params, %{"address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b", "contractaddress" => "invalid"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid contract address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "filters results by contract address", %{conn: conn, params: params} do
      address = insert(:address)

      contract_address = insert(:contract_address)

      insert(:token, contract_address: contract_address, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        from_address: address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      insert(:token_transfer,
        from_address: address,
        token_contract_address: contract_address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_ids: [123],
        amount: 1
      )

      params =
        Map.merge(params, %{"address" => to_string(address.hash), "contractaddress" => to_string(contract_address.hash)})

      assert response =
               %{"result" => [result]} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert result["contractAddress"] == to_string(contract_address.hash)
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "Check pagination and ordering (page, offset, sort parameters)", %{conn: conn, params: params} do
      address = insert(:address)

      erc_1155_token = insert(:token, type: "ERC-1155")

      erc_1155_tt =
        for x <- 0..50 do
          transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            from_address: address,
            token_type: erc_1155_token.type,
            token_contract_address: erc_1155_token.contract_address,
            token_ids: [x, x + 100],
            amounts: [1, 2]
          )
        end

      # sort: asc
      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 1, "sort" => "asc"})

      assert %{"result" => token_transfers_1} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 2, "sort" => "asc"})

      assert %{"result" => token_transfers_2} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 3, "sort" => "asc"})

      assert %{"result" => token_transfers_3} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert Enum.at(token_transfers_1, 0)["hash"] == to_string(Enum.at(erc_1155_tt, 0).transaction_hash)
      assert Enum.at(token_transfers_1, 0)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 0).token_ids, 0))
      assert Enum.at(token_transfers_1, 0)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 0).amounts, 0))
      assert Enum.at(token_transfers_1, 1)["hash"] == to_string(Enum.at(erc_1155_tt, 0).transaction_hash)
      assert Enum.at(token_transfers_1, 1)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 0).token_ids, 1))
      assert Enum.at(token_transfers_1, 1)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 0).amounts, 1))

      assert Enum.at(token_transfers_1, 48)["hash"] == to_string(Enum.at(erc_1155_tt, 24).transaction_hash)
      assert Enum.at(token_transfers_1, 48)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 24).token_ids, 0))
      assert Enum.at(token_transfers_1, 48)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 24).amounts, 0))
      assert Enum.at(token_transfers_1, 49)["hash"] == to_string(Enum.at(erc_1155_tt, 24).transaction_hash)
      assert Enum.at(token_transfers_1, 49)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 24).token_ids, 1))
      assert Enum.at(token_transfers_1, 49)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 24).amounts, 1))

      assert Enum.at(token_transfers_2, 0)["hash"] == to_string(Enum.at(erc_1155_tt, 25).transaction_hash)
      assert Enum.at(token_transfers_2, 0)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 25).token_ids, 0))
      assert Enum.at(token_transfers_2, 0)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 25).amounts, 0))
      assert Enum.at(token_transfers_2, 1)["hash"] == to_string(Enum.at(erc_1155_tt, 25).transaction_hash)
      assert Enum.at(token_transfers_2, 1)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 25).token_ids, 1))
      assert Enum.at(token_transfers_2, 1)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 25).amounts, 1))

      assert Enum.at(token_transfers_2, 48)["hash"] == to_string(Enum.at(erc_1155_tt, 49).transaction_hash)
      assert Enum.at(token_transfers_2, 48)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 49).token_ids, 0))
      assert Enum.at(token_transfers_2, 48)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 49).amounts, 0))
      assert Enum.at(token_transfers_2, 49)["hash"] == to_string(Enum.at(erc_1155_tt, 49).transaction_hash)
      assert Enum.at(token_transfers_2, 49)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 49).token_ids, 1))
      assert Enum.at(token_transfers_2, 49)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 49).amounts, 1))

      assert Enum.at(token_transfers_3, 0)["hash"] == to_string(Enum.at(erc_1155_tt, 50).transaction_hash)
      assert Enum.at(token_transfers_3, 0)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 50).token_ids, 0))
      assert Enum.at(token_transfers_3, 0)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 50).amounts, 0))
      assert Enum.at(token_transfers_3, 1)["hash"] == to_string(Enum.at(erc_1155_tt, 50).transaction_hash)
      assert Enum.at(token_transfers_3, 1)["tokenID"] == to_string(Enum.at(Enum.at(erc_1155_tt, 50).token_ids, 1))
      assert Enum.at(token_transfers_3, 1)["tokenValue"] == to_string(Enum.at(Enum.at(erc_1155_tt, 50).amounts, 1))

      assert Enum.count(token_transfers_3) == 2

      # sort: desc
      erc_1155_tt_reversed = Enum.reverse(erc_1155_tt)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 1, "sort" => "desc"})

      assert %{"result" => token_transfers_1} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 2, "sort" => "desc"})

      assert %{"result" => token_transfers_2} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 3, "sort" => "desc"})

      assert %{"result" => token_transfers_3} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert Enum.at(token_transfers_1, 0)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 0).transaction_hash)

      assert Enum.at(token_transfers_1, 0)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 0).token_ids, 1))

      assert Enum.at(token_transfers_1, 0)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 0).amounts, 1))

      assert Enum.at(token_transfers_1, 1)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 0).transaction_hash)

      assert Enum.at(token_transfers_1, 1)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 0).token_ids, 0))

      assert Enum.at(token_transfers_1, 1)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 0).amounts, 0))

      assert Enum.at(token_transfers_1, 48)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 24).transaction_hash)

      assert Enum.at(token_transfers_1, 48)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 24).token_ids, 1))

      assert Enum.at(token_transfers_1, 48)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 24).amounts, 1))

      assert Enum.at(token_transfers_1, 49)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 24).transaction_hash)

      assert Enum.at(token_transfers_1, 49)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 24).token_ids, 0))

      assert Enum.at(token_transfers_1, 49)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 24).amounts, 0))

      assert Enum.at(token_transfers_2, 0)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 25).transaction_hash)

      assert Enum.at(token_transfers_2, 0)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 25).token_ids, 1))

      assert Enum.at(token_transfers_2, 0)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 25).amounts, 1))

      assert Enum.at(token_transfers_2, 1)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 25).transaction_hash)

      assert Enum.at(token_transfers_2, 1)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 25).token_ids, 0))

      assert Enum.at(token_transfers_2, 1)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 25).amounts, 0))

      assert Enum.at(token_transfers_2, 48)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 49).transaction_hash)

      assert Enum.at(token_transfers_2, 48)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 49).token_ids, 1))

      assert Enum.at(token_transfers_2, 48)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 49).amounts, 1))

      assert Enum.at(token_transfers_2, 49)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 49).transaction_hash)

      assert Enum.at(token_transfers_2, 49)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 49).token_ids, 0))

      assert Enum.at(token_transfers_2, 49)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 49).amounts, 0))

      assert Enum.at(token_transfers_3, 0)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 50).transaction_hash)

      assert Enum.at(token_transfers_3, 0)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 50).token_ids, 1))

      assert Enum.at(token_transfers_3, 0)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 50).amounts, 1))

      assert Enum.at(token_transfers_3, 1)["hash"] == to_string(Enum.at(erc_1155_tt_reversed, 50).transaction_hash)

      assert Enum.at(token_transfers_3, 1)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 50).token_ids, 0))

      assert Enum.at(token_transfers_3, 1)["tokenValue"] ==
               to_string(Enum.at(Enum.at(erc_1155_tt_reversed, 50).amounts, 0))

      assert Enum.count(token_transfers_3) == 2
    end
  end

  describe "token404tx" do
    setup do
      %{params: %{"module" => "account", "action" => "token404tx"}}
    end

    test "works before denormalization finished and after", %{conn: conn, params: params} do
      old_tt_denormalization_finished = BackgroundMigrations.get_tt_denormalization_finished()

      on_exit(fn ->
        BackgroundMigrations.set_tt_denormalization_finished(old_tt_denormalization_finished)
      end)

      address = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      token = insert(:token, name: "NFT", type: "ERC-404")

      insert(:token_transfer,
        transaction: transaction,
        token_type: token.type,
        from_address: address,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_type: token.type,
        token_ids: [10],
        amounts: []
      )

      insert(:token_transfer,
        transaction: transaction,
        token_type: token.type,
        from_address: address,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_type: token.type,
        token_ids: [],
        amounts: [20]
      )

      new_params =
        params
        |> Map.put("address", Explorer.Chain.Hash.to_string(address.hash))

      BackgroundMigrations.set_tt_denormalization_finished(false)

      response =
        conn
        |> get("/api", new_params)

      assert response.status == 200

      BackgroundMigrations.set_tt_denormalization_finished(true)

      response =
        conn
        |> get("/api", new_params)

      assert response.status == 200
    end

    test "with missing address and contract address hash", %{conn: conn, params: params} do
      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] == "Query parameter address or contractaddress is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn, params: params} do
      params = Map.merge(params, %{"address" => "badhash"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn, params: params} do
      params = Map.merge(params, %{"address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No token transfers found"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "with an invalid contract address", %{conn: conn, params: params} do
      params =
        Map.merge(params, %{"address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b", "contractaddress" => "invalid"})

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid contract address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "filters results by contract address", %{conn: conn, params: params} do
      address = insert(:address)

      contract_address = insert(:contract_address)

      insert(:token, contract_address: contract_address, type: "ERC-404")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        from_address: address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_type: "ERC-404",
        token_ids: [1],
        amounts: []
      )

      insert(:token_transfer,
        from_address: address,
        token_contract_address: contract_address,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_ids: [],
        amounts: [1],
        token_type: "ERC-404"
      )

      params =
        Map.merge(params, %{"address" => to_string(address.hash), "contractaddress" => to_string(contract_address.hash)})

      assert response =
               %{"result" => [result]} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert result["contractAddress"] == to_string(contract_address.hash)
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "returns all the required fields", %{conn: conn, params: params} do
      address = insert(:address)

      contract_address = insert(:contract_address)

      token = insert(:token, contract_address: contract_address, type: "ERC-404")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_transfer =
        insert(:token_transfer,
          from_address: address,
          token_contract_address: contract_address,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_ids: [],
          amounts: [1],
          token_type: token.type
        )

      params =
        Map.merge(params, %{"address" => to_string(address.hash), "contractaddress" => to_string(contract_address.hash)})

      expected_result = [
        %{
          "blockNumber" => to_string(transaction.block_number),
          "timeStamp" => to_string(DateTime.to_unix(transaction.block.timestamp)),
          "hash" => to_string(token_transfer.transaction_hash),
          "nonce" => to_string(transaction.nonce),
          "blockHash" => to_string(transaction.block.hash),
          "from" => to_string(token_transfer.from_address_hash),
          "contractAddress" => to_string(token_transfer.token_contract_address_hash),
          "to" => to_string(token_transfer.to_address_hash),
          "tokenName" => token.name,
          "tokenSymbol" => token.symbol,
          "tokenDecimal" => to_string(token.decimals),
          "transactionIndex" => to_string(transaction.index),
          "gas" => to_string(transaction.gas),
          "gasPrice" => to_string(transaction.gas_price.value),
          "gasUsed" => to_string(transaction.gas_used),
          "cumulativeGasUsed" => to_string(transaction.cumulative_gas_used),
          "input" => to_string(transaction.input),
          "confirmations" => "0",
          "tokenID" => "",
          "value" => "1",
          "functionName" => "",
          "methodId" => ""
        }
        |> Map.merge(expected_l1_fee_fields())
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
    end

    test "check pagination and ordering (page, offset, sort parameters)", %{conn: conn, params: params} do
      address = insert(:address)

      erc_404_token = insert(:token, type: "ERC-404")

      erc_404_tt =
        for x <- 0..50 do
          transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

          [
            insert(:token_transfer,
              transaction: transaction,
              block: transaction.block,
              block_number: transaction.block_number,
              from_address: address,
              token_type: erc_404_token.type,
              token_contract_address: erc_404_token.contract_address,
              token_ids: [x],
              amounts: []
            ),
            insert(:token_transfer,
              transaction: transaction,
              block: transaction.block,
              block_number: transaction.block_number,
              from_address: address,
              token_type: erc_404_token.type,
              token_contract_address: erc_404_token.contract_address,
              token_ids: [],
              amounts: [x + 100]
            )
          ]
        end
        |> List.flatten()

      # sort: asc
      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 1, "sort" => "asc"})

      assert %{"result" => token_transfers_1} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 2, "sort" => "asc"})

      assert %{"result" => token_transfers_2} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 3, "sort" => "asc"})

      assert %{"result" => token_transfers_3} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert Enum.at(token_transfers_1, 0)["hash"] == to_string(Enum.at(erc_404_tt, 0).transaction_hash)
      assert Enum.at(token_transfers_1, 0)["tokenID"] == to_string(Enum.at(Enum.at(erc_404_tt, 0).token_ids, 0))
      assert Enum.at(token_transfers_1, 0)["value"] == ""
      assert Enum.at(token_transfers_1, 1)["hash"] == to_string(Enum.at(erc_404_tt, 1).transaction_hash)
      assert Enum.at(token_transfers_1, 1)["tokenID"] == ""
      assert Enum.at(token_transfers_1, 1)["value"] == to_string(Enum.at(Enum.at(erc_404_tt, 1).amounts, 0))

      assert Enum.at(token_transfers_1, 48)["hash"] == to_string(Enum.at(erc_404_tt, 48).transaction_hash)
      assert Enum.at(token_transfers_1, 48)["tokenID"] == to_string(Enum.at(Enum.at(erc_404_tt, 48).token_ids, 0))
      assert Enum.at(token_transfers_1, 48)["value"] == ""
      assert Enum.at(token_transfers_1, 49)["hash"] == to_string(Enum.at(erc_404_tt, 49).transaction_hash)
      assert Enum.at(token_transfers_1, 49)["tokenID"] == ""
      assert Enum.at(token_transfers_1, 49)["value"] == to_string(Enum.at(Enum.at(erc_404_tt, 49).amounts, 0))

      assert Enum.at(token_transfers_2, 0)["hash"] == to_string(Enum.at(erc_404_tt, 50).transaction_hash)
      assert Enum.at(token_transfers_2, 0)["tokenID"] == to_string(Enum.at(Enum.at(erc_404_tt, 50).token_ids, 0))
      assert Enum.at(token_transfers_2, 0)["value"] == ""
      assert Enum.at(token_transfers_2, 1)["hash"] == to_string(Enum.at(erc_404_tt, 51).transaction_hash)
      assert Enum.at(token_transfers_2, 1)["tokenID"] == ""
      assert Enum.at(token_transfers_2, 1)["value"] == to_string(Enum.at(Enum.at(erc_404_tt, 51).amounts, 0))

      assert Enum.at(token_transfers_2, 48)["hash"] == to_string(Enum.at(erc_404_tt, 98).transaction_hash)
      assert Enum.at(token_transfers_2, 48)["tokenID"] == to_string(Enum.at(Enum.at(erc_404_tt, 98).token_ids, 0))
      assert Enum.at(token_transfers_2, 48)["value"] == ""
      assert Enum.at(token_transfers_2, 49)["hash"] == to_string(Enum.at(erc_404_tt, 99).transaction_hash)
      assert Enum.at(token_transfers_2, 49)["tokenID"] == ""
      assert Enum.at(token_transfers_2, 49)["value"] == to_string(Enum.at(Enum.at(erc_404_tt, 99).amounts, 0))

      assert Enum.at(token_transfers_3, 0)["hash"] == to_string(Enum.at(erc_404_tt, 100).transaction_hash)
      assert Enum.at(token_transfers_3, 0)["tokenID"] == to_string(Enum.at(Enum.at(erc_404_tt, 100).token_ids, 0))
      assert Enum.at(token_transfers_3, 0)["value"] == ""
      assert Enum.at(token_transfers_3, 1)["hash"] == to_string(Enum.at(erc_404_tt, 101).transaction_hash)
      assert Enum.at(token_transfers_3, 1)["tokenID"] == ""
      assert Enum.at(token_transfers_3, 1)["value"] == to_string(Enum.at(Enum.at(erc_404_tt, 101).amounts, 0))

      assert Enum.count(token_transfers_3) == 2

      # sort: desc
      erc_404_tt_reversed = Enum.reverse(erc_404_tt)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 1, "sort" => "desc"})

      assert %{"result" => token_transfers_1} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 2, "sort" => "desc"})

      assert %{"result" => token_transfers_2} =
               conn
               |> get("/api", params)
               |> json_response(200)

      params = Map.merge(params, %{"address" => to_string(address.hash), "offset" => 50, "page" => 3, "sort" => "desc"})

      assert %{"result" => token_transfers_3} =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert Enum.at(token_transfers_1, 0)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 0).transaction_hash)

      assert Enum.at(token_transfers_1, 0)["tokenID"] == ""

      assert Enum.at(token_transfers_1, 0)["value"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 0).amounts, 0))

      assert Enum.at(token_transfers_1, 1)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 1).transaction_hash)

      assert Enum.at(token_transfers_1, 1)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 1).token_ids, 0))

      assert Enum.at(token_transfers_1, 1)["value"] == ""

      assert Enum.at(token_transfers_1, 48)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 48).transaction_hash)

      assert Enum.at(token_transfers_1, 48)["tokenID"] == ""

      assert Enum.at(token_transfers_1, 48)["value"] == to_string(Enum.at(Enum.at(erc_404_tt_reversed, 48).amounts, 0))

      assert Enum.at(token_transfers_1, 49)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 49).transaction_hash)

      assert Enum.at(token_transfers_1, 49)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 49).token_ids, 0))

      assert Enum.at(token_transfers_1, 49)["value"] == ""

      assert Enum.at(token_transfers_2, 0)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 50).transaction_hash)

      assert Enum.at(token_transfers_2, 0)["tokenID"] == ""

      assert Enum.at(token_transfers_2, 0)["value"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 50).amounts, 0))

      assert Enum.at(token_transfers_2, 1)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 51).transaction_hash)

      assert Enum.at(token_transfers_2, 1)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 51).token_ids, 0))

      assert Enum.at(token_transfers_2, 1)["value"] == ""

      assert Enum.at(token_transfers_2, 48)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 98).transaction_hash)

      assert Enum.at(token_transfers_2, 48)["tokenID"] == ""

      assert Enum.at(token_transfers_2, 48)["value"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 98).amounts, 0))

      assert Enum.at(token_transfers_2, 49)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 99).transaction_hash)

      assert Enum.at(token_transfers_2, 49)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 99).token_ids, 0))

      assert Enum.at(token_transfers_2, 49)["value"] == ""

      assert Enum.at(token_transfers_3, 0)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 100).transaction_hash)

      assert Enum.at(token_transfers_3, 0)["tokenID"] == ""

      assert Enum.at(token_transfers_3, 0)["value"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 100).amounts, 0))

      assert Enum.at(token_transfers_3, 1)["hash"] == to_string(Enum.at(erc_404_tt_reversed, 101).transaction_hash)

      assert Enum.at(token_transfers_3, 1)["tokenID"] ==
               to_string(Enum.at(Enum.at(erc_404_tt_reversed, 101).token_ids, 0))

      assert Enum.at(token_transfers_3, 1)["value"] == ""
      assert(Enum.count(token_transfers_3) == 2)
    end
  end

  if Application.compile_env(:explorer, :chain_type) in [:optimism, :scroll] do
    describe "rollup L1 fee fields" do
      test "txlist returns the L1 fee so that gasUsed * gasPrice + L1FeesPaid is the total fee", %{conn: conn} do
        address = insert(:address)

        transaction =
          :transaction
          |> insert([from_address: address] ++ known_l1_fee_attrs())
          |> with_block(status: :ok)

        params = %{
          "module" => "account",
          "action" => "txlist",
          "address" => "#{address.hash}"
        }

        assert response =
                 %{"result" => [row], "status" => "1"} =
                 conn
                 |> get("/api", params)
                 |> json_response(200)

        assert Map.take(row, Map.keys(known_l1_fee_fields())) == known_l1_fee_fields()

        {:actual, total_fee} = Transaction.fee(transaction, :wei)

        assert Decimal.equal?(
                 total_fee,
                 String.to_integer(row["gasUsed"]) * String.to_integer(row["gasPrice"]) +
                   String.to_integer(row["L1FeesPaid"])
               )

        assert :ok = ExJsonSchema.Validator.validate(txlist_schema(), response)
      end

      test "tokentx returns the L1 fee fields of the transfer's transaction", %{conn: conn} do
        transaction =
          :transaction
          |> insert(known_l1_fee_attrs())
          |> with_block()

        token = insert(:token, type: "ERC-20")

        token_transfer =
          insert(:token_transfer,
            block: transaction.block,
            transaction: transaction,
            block_number: transaction.block_number,
            token_contract_address: token.contract_address,
            token_type: "ERC-20"
          )

        params = %{
          "module" => "account",
          "action" => "tokentx",
          "address" => to_string(token_transfer.from_address.hash)
        }

        assert response =
                 %{"result" => [row], "status" => "1"} =
                 conn
                 |> get("/api", params)
                 |> json_response(200)

        assert Map.take(row, Map.keys(known_l1_fee_fields())) == known_l1_fee_fields()
        assert :ok = ExJsonSchema.Validator.validate(tokentx_schema(), response)
      end

      test "txlistinternal returns the parent transaction's L1 fee fields by txhash and by address", %{conn: conn} do
        address = insert(:address)
        contract_address = insert(:contract_address)

        transaction =
          :transaction
          |> insert([from_address: address, to_address: nil] ++ known_l1_fee_attrs())
          |> with_contract_creation(contract_address)
          |> with_block()

        insert(:internal_transaction_create,
          transaction: transaction,
          transaction_index: transaction.index,
          index: 0,
          value: 1,
          from_address: address,
          created_contract_code: contract_address.contract_code,
          created_contract_address: contract_address,
          block_number: transaction.block_number
        )

        for lookup_params <- [%{"txhash" => "#{transaction.hash}"}, %{"address" => "#{address.hash}"}] do
          params = Map.merge(%{"module" => "account", "action" => "txlistinternal"}, lookup_params)

          assert response =
                   %{"result" => [row], "status" => "1"} =
                   conn
                   |> get("/api", params)
                   |> json_response(200)

          assert row["transactionHash"] == "#{transaction.hash}"
          assert Map.take(row, Map.keys(known_l1_fee_fields())) == known_l1_fee_fields()
          assert :ok = ExJsonSchema.Validator.validate(txlistinternal_schema(), response)
        end
      end
    end
  else
    describe "rollup L1 fee fields" do
      test "txlist carries no L1 fee fields on chains without an L1 fee", %{conn: conn} do
        address = insert(:address)

        :transaction
        |> insert(from_address: address)
        |> with_block()

        params = %{
          "module" => "account",
          "action" => "txlist",
          "address" => "#{address.hash}"
        }

        assert %{"result" => [row], "status" => "1"} =
                 conn
                 |> get("/api", params)
                 |> json_response(200)

        refute Map.has_key?(row, "L1FeesPaid")
      end
    end
  end

  describe "tokenbalance" do
    test "without required params", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenbalance"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "missing: address, contractaddress"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end

    test "with contract address but without address", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenbalance",
        "contractaddress" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "missing: address"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end

    test "with address but without contract address", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenbalance",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "missing: contractaddress"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end

    test "with an invalid contract address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenbalance",
        "contractaddress" => "badhash",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid contractaddress format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenbalance",
        "contractaddress" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end

    test "with a contract address and address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenbalance",
        "contractaddress" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b",
        "address" => "0x9bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == "0"
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end

    test "with contract address and address without row in token_balances table", %{conn: conn} do
      token = insert(:token)
      address = insert(:address)

      params = %{
        "module" => "account",
        "action" => "tokenbalance",
        "contractaddress" => to_string(token.contract_address_hash),
        "address" => to_string(address.hash)
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == "0"
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end

    test "with contract address and address with existing balance in token_balances table", %{conn: conn} do
      current_token_balance = insert(:address_current_token_balance)

      params = %{
        "module" => "account",
        "action" => "tokenbalance",
        "contractaddress" => to_string(current_token_balance.token_contract_address_hash),
        "address" => to_string(current_token_balance.address_hash)
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == to_string(current_token_balance.value)
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokenbalance_schema(), response)
    end
  end

  describe "tokenlist" do
    test "without address param", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenlist"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "address is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokenlist_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenlist",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(tokenlist_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "tokenlist",
        "address" => "0x9bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No tokens found"
      assert :ok = ExJsonSchema.Validator.validate(tokenlist_schema(), response)
    end

    test "with an address without row in token_balances table", %{conn: conn} do
      address = insert(:address)

      params = %{
        "module" => "account",
        "action" => "tokenlist",
        "address" => to_string(address.hash)
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No tokens found"
      assert :ok = ExJsonSchema.Validator.validate(tokenlist_schema(), response)
    end

    test "with address with existing balance in token_balances table", %{conn: conn} do
      token_balance = :address_current_token_balance |> insert() |> Repo.preload(:token)

      params = %{
        "module" => "account",
        "action" => "tokenlist",
        "address" => to_string(token_balance.address_hash)
      }

      expected_result = [
        %{
          "balance" => to_string(token_balance.value),
          "contractAddress" => to_string(token_balance.token_contract_address_hash),
          "name" => token_balance.token.name,
          "decimals" => to_string(token_balance.token.decimals),
          "symbol" => token_balance.token.symbol,
          "type" => token_balance.token.type
        }
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokenlist_schema(), response)
    end

    test "with address with multiple tokens", %{conn: conn} do
      address = insert(:address)
      other_address = insert(:address)
      insert(:address_current_token_balance, address: address)
      insert(:address_current_token_balance, address: address)
      insert(:address_current_token_balance, address: other_address)

      params = %{
        "module" => "account",
        "action" => "tokenlist",
        "address" => to_string(address.hash)
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert length(response["result"]) == 2
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(tokenlist_schema(), response)
    end
  end

  describe "getminedblocks" do
    test "with missing address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "getminedblocks"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "'address' is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(block_schema(), response)
    end

    test "with an invalid address hash", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "getminedblocks",
        "address" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["message"] =~ "Invalid address format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
      assert :ok = ExJsonSchema.Validator.validate(block_schema(), response)
    end

    test "with an address that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "account",
        "action" => "getminedblocks",
        "address" => "0x8bf38d4764929064f2d4d3a56520a76ab3df415b"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == []
      assert response["status"] == "0"
      assert response["message"] == "No blocks found"
      assert :ok = ExJsonSchema.Validator.validate(block_schema(), response)
    end

    test "returns all the required fields", %{conn: conn} do
      %{block_range: range} = insert(:emission_reward)

      block = insert(:block, number: Enum.random(Range.new(range.from, range.to)))

      :transaction
      |> insert(gas_price: 1)
      |> with_block(block, gas_used: 1)

      expected_result = [
        %{
          "blockNumber" => to_string(block.number),
          "timeStamp" => to_string(block.timestamp)
        }
      ]

      params = %{
        "module" => "account",
        "action" => "getminedblocks",
        "address" => to_string(block.miner_hash)
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(block_schema(), response)
    end

    test "with a block with one transaction", %{conn: conn} do
      %{block_range: range} = insert(:emission_reward)

      block = insert(:block, number: Enum.random(Range.new(range.from, range.to)))

      :transaction
      |> insert(gas_price: 1)
      |> with_block(block, gas_used: 1)

      params = %{
        "module" => "account",
        "action" => "getminedblocks",
        "address" => to_string(block.miner_hash)
      }

      expected_result = [
        %{
          "blockNumber" => to_string(block.number),
          "timeStamp" => to_string(block.timestamp)
        }
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(block_schema(), response)
    end

    test "with pagination options", %{conn: conn} do
      %{block_range: range} = insert(:emission_reward)

      block_numbers = Range.new(range.from, range.to)

      [block_number1, block_number2] = Enum.take(block_numbers, 2)

      address = insert(:address)

      _block1 = insert(:block, number: block_number1, miner: address)
      block2 = insert(:block, number: block_number2, miner: address)

      :transaction
      |> insert(gas_price: 2)
      |> with_block(block2, gas_used: 2)

      params = %{
        "module" => "account",
        "action" => "getminedblocks",
        "address" => to_string(address.hash),
        # page number
        "page" => "1",
        # page size
        "offset" => "1"
      }

      expected_result = [
        %{
          "blockNumber" => to_string(block2.number),
          "timeStamp" => to_string(block2.timestamp)
        }
      ]

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
      assert :ok = ExJsonSchema.Validator.validate(block_schema(), response)
    end
  end

  describe "optional_params/1" do
    test "includes valid optional params in the required format" do
      params = %{
        "startblock" => "100",
        "endblock" => "120",
        "sort" => "asc",
        # page number
        "page" => "1",
        # page size
        "offset" => "2",
        "filter_by" => "to",
        "start_timestamp" => "1539186474",
        "end_timestamp" => "1539186474"
      }

      {:ok, optional_params} = AddressController.optional_params(params)

      # 1539186474 equals "2018-10-10 15:47:54Z"
      {:ok, expected_timestamp, _} = DateTime.from_iso8601("2018-10-10 15:47:54Z")

      assert optional_params.page_number == 1
      assert optional_params.page_size == 2
      assert optional_params.order_by_direction == :asc
      assert optional_params.startblock == 100
      assert optional_params.endblock == 120
      assert optional_params.filter_by == "to"
      assert optional_params.start_timestamp == expected_timestamp
      assert optional_params.end_timestamp == expected_timestamp
    end

    test "'sort' values can be 'asc' or 'desc'" do
      params1 = %{"sort" => "asc"}

      {:ok, optional_params} = AddressController.optional_params(params1)

      assert optional_params.order_by_direction == :asc

      params2 = %{"sort" => "desc"}

      {:ok, optional_params} = AddressController.optional_params(params2)

      assert optional_params.order_by_direction == :desc

      params3 = %{"sort" => "invalid"}

      assert AddressController.optional_params(params3) == {:ok, %{}}
    end

    test "'filter_by' value can be 'to' or 'from'" do
      params1 = %{"filter_by" => "to"}

      {:ok, optional_params1} = AddressController.optional_params(params1)

      assert optional_params1.filter_by == "to"

      params2 = %{"filter_by" => "from"}

      {:ok, optional_params2} = AddressController.optional_params(params2)

      assert optional_params2.filter_by == "from"

      params3 = %{"filter_by" => "invalid"}

      assert AddressController.optional_params(params3) == {:ok, %{}}
    end

    test "only includes optional params when they're given" do
      assert AddressController.optional_params(%{}) == {:ok, %{}}
    end

    test "ignores invalid optional params, keeps valid ones" do
      params1 = %{
        "startblock" => "invalid",
        "endblock" => "invalid",
        "sort" => "invalid",
        "page" => "invalid",
        "offset" => "invalid",
        "start_timestamp" => "invalid",
        "end_timestamp" => "invalid"
      }

      assert AddressController.optional_params(params1) == {:ok, %{}}

      params2 = %{
        "startblock" => "4",
        "endblock" => "10",
        "sort" => "invalid",
        "page" => "invalid",
        "offset" => "invalid",
        "start_timestamp" => "invalid",
        "end_timestamp" => "invalid"
      }

      {:ok, optional_params} = AddressController.optional_params(params2)

      assert optional_params.startblock == 4
      assert optional_params.endblock == 10
    end

    test "ignores 'page' if less than 1" do
      params = %{"page" => "0"}

      assert AddressController.optional_params(params) == {:ok, %{}}
    end

    test "ignores 'offset' if less than 1" do
      params = %{"offset" => "0"}

      assert AddressController.optional_params(params) == {:ok, %{}}
    end

    test "ignores 'offset' if more than 10,000" do
      params = %{"offset" => "10001"}

      assert AddressController.optional_params(params) == {:ok, %{}}
    end
  end

  describe "fetch_required_params/2" do
    test "returns error with missing param" do
      params = %{"address" => "some address"}

      required_params = ~w(address contractaddress)

      result = AddressController.fetch_required_params(params, required_params)

      assert result == {:required_params, {:error, ["contractaddress"]}}
    end

    test "returns ok with all required params" do
      params = %{"address" => "some address", "contractaddress" => "some contract"}

      required_params = ~w(address contractaddress)

      result = AddressController.fetch_required_params(params, required_params)

      assert result == {:required_params, {:ok, params}}
    end
  end

  @contract_creation_from "0x117b358218da5a4f647072ddb50ded038ed63d17"
  @contract_creation_address "0x205a6b72ce16736c9d87172568a9c0cb9304de0d"
  @contract_creation_gas "0x106f5"
  @contract_creation_init "0x608060405234801561001057600080fd5b50610150806100206000396000f3fe608060405234801561001057600080fd5b50600436106100365760003560e01c80632e64cec11461003b5780636057361d14610059575b600080fd5b610043610075565b60405161005091906100d9565b60405180910390f35b610073600480360381019061006e919061009d565b61007e565b005b60008054905090565b8060008190555050565b60008135905061009781610103565b92915050565b6000602082840312156100b3576100b26100fe565b5b60006100c184828501610088565b91505092915050565b6100d3816100f4565b82525050565b60006020820190506100ee60008301846100ca565b92915050565b6000819050919050565b600080fd5b61010c816100f4565b811461011757600080fd5b5056fea26469706673582212209a159a4f3847890f10bfb87871a61eba91c5dbf5ee3cf6398207e292eee22a1664736f6c63430008070033"
  @contract_creation_code "0x608060405234801561001057600080fd5b50600436106100365760003560e01c80632e64cec11461003b5780636057361d14610059575b600080fd5b610043610075565b60405161005091906100d9565b60405180910390f35b610073600480360381019061006e919061009d565b61007e565b005b60008054905090565b8060008190555050565b60008135905061009781610103565b92915050565b6000602082840312156100b3576100b26100fe565b5b60006100c184828501610088565b91505092915050565b6100d3816100f4565b82525050565b60006020820190506100ee60008301846100ca565b92915050565b6000819050919050565b600080fd5b61010c816100f4565b811461011757600080fd5b5056fea26469706673582212209a159a4f3847890f10bfb87871a61eba91c5dbf5ee3cf6398207e292eee22a1664736f6c63430008070033"

  case Application.compile_env(:explorer, :chain_type) do
    chain_type when chain_type in [:rsk, :filecoin] ->
      # `EthereumJSONRPC.RSK` and `EthereumJSONRPC.Filecoin` variants don't support tracing of a
      # single transaction, so the on-demand fetcher falls back to `trace_block` for them
      defp mock_contract_creation_trace_fetching(transaction) do
        block_number = transaction.block_number
        block_quantity = EthereumJSONRPC.integer_to_quantity(block_number)
        transaction_hash = to_string(transaction.hash)
        transaction_index = transaction.index

        expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn
          [%{id: id, method: "trace_block", params: [^block_quantity]}], _ ->
            {:ok,
             [
               %{
                 id: id,
                 result: [
                   %{
                     "type" => "create",
                     "subtraces" => 0,
                     "traceAddress" => [],
                     "action" => %{
                       "from" => @contract_creation_from,
                       "gas" => @contract_creation_gas,
                       "value" => "0x0",
                       "init" => @contract_creation_init
                     },
                     "result" => %{
                       "address" => @contract_creation_address,
                       "gasUsed" => @contract_creation_gas,
                       "code" => @contract_creation_code
                     },
                     "blockNumber" => block_number,
                     "transactionHash" => transaction_hash,
                     "transactionPosition" => transaction_index
                   }
                 ]
               }
             ]}
        end)
      end

    _ ->
      defp mock_contract_creation_trace_fetching(_transaction) do
        expect(EthereumJSONRPC.Mox, :json_rpc, 1, fn
          [%{id: id, params: _}], _ ->
            {:ok,
             [
               %{
                 id: id,
                 result: %{
                   "type" => "create",
                   "from" => @contract_creation_from,
                   "to" => @contract_creation_address,
                   "value" => "0x0",
                   "gas" => @contract_creation_gas,
                   "gasUsed" => @contract_creation_gas,
                   "input" => @contract_creation_init,
                   "output" => @contract_creation_code
                 }
               }
             ]}
        end)

        original_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)

        on_exit(fn ->
          Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, original_config)
        end)

        Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, tracer: "call_tracer", debug_trace_timeout: "5s")
      end
  end

  defp pending_head_tolerance do
    Application.get_env(:explorer, PendingOperationsHelper)[:internal_transactions_pending_head_tolerance]
  end

  # The internal transactions are traced on the node by the Geth variant: by blocks, or by transactions when the blocks
  # are not traceable
  defp put_internal_transactions_storage_disabled(block_traceable? \\ true) do
    initial_config = Application.get_env(:explorer, InternalTransaction)
    initial_geth_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)

    Application.put_env(:explorer, InternalTransaction, Keyword.merge(initial_config || [], storage_disabled?: true))

    Application.put_env(
      :ethereum_jsonrpc,
      EthereumJSONRPC.Geth,
      Keyword.merge(initial_geth_config || [], tracer: "call_tracer", block_traceable?: block_traceable?)
    )

    on_exit(fn ->
      Application.put_env(:explorer, InternalTransaction, initial_config)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, initial_geth_config)
    end)
  end

  # `debug_traceBlockByNumber` result with a transaction that transfers value in a nested call
  defp block_traces_with_value_call(block_number) do
    [
      %{
        "result" => %{
          "calls" => [
            %{
              "from" => "0x4200000000000000000000000000000000000015",
              "gas" => "0xe9a3c",
              "gasUsed" => "0x4a28",
              "input" => "0x",
              "output" => "0x",
              "to" => "0x4200000000000000000000000000000000000016",
              "type" => "CALL",
              "value" => "0x1"
            }
          ],
          "from" => "0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001",
          "gas" => "0xf4240",
          "gasUsed" => "0xb6f9",
          "input" => "0x",
          "output" => "0x",
          "to" => "0x4200000000000000000000000000000000000015",
          "type" => "CALL",
          "value" => "0x0"
        },
        "txHash" => "0x" <> String.pad_leading("#{block_number}", 64, "0")
      }
    ]
  end

  defp insert_internal_transaction(block, from_address, to_address) do
    transaction =
      :transaction
      |> insert(from_address: from_address, to_address: to_address)
      |> with_block(block)

    insert(:internal_transaction,
      transaction: transaction,
      transaction_index: transaction.index,
      index: 1,
      value: 1,
      from_address: from_address,
      to_address: to_address,
      block_number: block.number
    )
  end

  defp listaccounts_schema do
    resolve_schema(%{
      "type" => "array",
      "items" => %{
        "type" => "object",
        "properties" => %{
          "address" => %{"type" => "string"},
          "balance" => %{"type" => "string"},
          "stale" => %{"type" => "boolean"}
        }
      }
    })
  end

  defp balance_schema do
    resolve_schema(%{
      "type" => ["string", "null", "array"],
      "items" => %{
        "type" => "object",
        "properties" => %{
          "account" => %{"type" => "string"},
          "balance" => %{"type" => "string"},
          "stale" => %{"type" => "boolean"}
        }
      }
    })
  end

  # Rollup L1 fee fields added by `BlockScoutWeb.API.RPC.RPCView.l1_fee_fields/1` on chain types storing an L1 fee.
  # Factory transactions carry no L1 fee, so these are the renderings for an unknown fee.
  case Application.compile_env(:explorer, :chain_type) do
    :optimism ->
      defp expected_l1_fee_fields do
        %{"L1FeesPaid" => "0", "L1GasUsed" => "", "L1GasPrice" => "", "L1FeeScalar" => ""}
      end

    :scroll ->
      defp expected_l1_fee_fields, do: %{"L1FeesPaid" => "0"}

    _ ->
      defp expected_l1_fee_fields, do: %{}
  end

  # A transaction carrying a known rollup L1 fee (the Base Sepolia example from the feature request) and
  # the fields the RPC views are expected to render for it.
  case Application.compile_env(:explorer, :chain_type) do
    :optimism ->
      defp known_l1_fee_attrs do
        [
          l1_fee: %Wei{value: Decimal.new(83_741_055_139)},
          l1_gas_used: Decimal.new(1600),
          l1_gas_price: %Wei{value: Decimal.new(2_227_405)},
          l1_fee_scalar: Decimal.new("0.684")
        ]
      end

      defp known_l1_fee_fields do
        %{"L1FeesPaid" => "83741055139", "L1GasUsed" => "1600", "L1GasPrice" => "2227405", "L1FeeScalar" => "0.684"}
      end

    :scroll ->
      defp known_l1_fee_attrs, do: [l1_fee: %Wei{value: Decimal.new(83_741_055_139)}]
      defp known_l1_fee_fields, do: %{"L1FeesPaid" => "83741055139"}

    _ ->
      :ok
  end

  @l1_fee_schema_properties %{
    "L1FeesPaid" => %{"type" => "string"},
    "L1GasUsed" => %{"type" => "string"},
    "L1GasPrice" => %{"type" => "string"},
    "L1FeeScalar" => %{"type" => "string"}
  }

  # Resolves a list schema whose items may also carry the rollup L1 fee fields.
  defp resolve_schema_with_l1_fee_fields(result) do
    result
    |> update_in(["items", "properties"], &Map.merge(&1, @l1_fee_schema_properties))
    |> resolve_schema()
  end

  defp txlist_schema do
    resolve_schema_with_l1_fee_fields(%{
      "type" => ["null", "array"],
      "items" => %{
        "type" => "object",
        "properties" => %{
          "blockNumber" => %{"type" => "string"},
          "timeStamp" => %{"type" => "string"},
          "hash" => %{"type" => "string"},
          "nonce" => %{"type" => "string"},
          "blockHash" => %{"type" => "string"},
          "transactionIndex" => %{"type" => "string"},
          "from" => %{"type" => "string"},
          "to" => %{"type" => "string"},
          "value" => %{"type" => "string"},
          "gas" => %{"type" => "string"},
          "gasPrice" => %{"type" => "string"},
          "isError" => %{"type" => "string"},
          "txreceipt_status" => %{"type" => "string"},
          "input" => %{"type" => "string"},
          "contractAddress" => %{"type" => "string"},
          "cumulativeGasUsed" => %{"type" => "string"},
          "gasUsed" => %{"type" => "string"},
          "confirmations" => %{"type" => "string"}
        }
      }
    })
  end

  defp txlistinternal_schema do
    resolve_schema_with_l1_fee_fields(%{
      "type" => ["array", "null"],
      "items" => %{
        "type" => "object",
        "properties" => %{
          "blockNumber" => %{"type" => "string"},
          "timeStamp" => %{"type" => "string"},
          "from" => %{"type" => "string"},
          "to" => %{"type" => "string"},
          "value" => %{"type" => "string"},
          "contractAddress" => %{"type" => "string"},
          "transactionHash" => %{"type" => "string"},
          "index" => %{"type" => "string"},
          "input" => %{"type" => "string"},
          "type" => %{"type" => "string"},
          "gas" => %{"type" => "string"},
          "gasUsed" => %{"type" => "string"},
          "isError" => %{"type" => "string"},
          "errCode" => %{"type" => "string"}
        }
      }
    })
  end

  defp tokentx_schema do
    resolve_schema_with_l1_fee_fields(%{
      "type" => ["array", "null"],
      "items" => %{
        "type" => "object",
        "properties" => %{
          "blockNumber" => %{"type" => "string"},
          "timeStamp" => %{"type" => "string"},
          "hash" => %{"type" => "string"},
          "nonce" => %{"type" => "string"},
          "blockHash" => %{"type" => "string"},
          "from" => %{"type" => "string"},
          "contractAddress" => %{"type" => "string"},
          "to" => %{"type" => "string"},
          "logIndex" => %{"type" => "string"},
          "value" => %{"type" => "string"},
          "tokenName" => %{"type" => "string"},
          "tokenID" => %{"type" => "string"},
          "tokenSymbol" => %{"type" => "string"},
          "tokenDecimal" => %{"type" => "string"},
          "transactionIndex" => %{"type" => "string"},
          "gas" => %{"type" => "string"},
          "gasPrice" => %{"type" => "string"},
          "gasUsed" => %{"type" => "string"},
          "cumulativeGasUsed" => %{"type" => "string"},
          "input" => %{"type" => "string"},
          "confirmations" => %{"type" => "string"}
        }
      }
    })
  end

  defp token7984tx_schema do
    resolve_schema(%{
      "type" => ["array", "null"],
      "items" => %{
        "type" => "object",
        "properties" => %{
          "blockNumber" => %{"type" => "string"},
          "timeStamp" => %{"type" => "string"},
          "hash" => %{"type" => "string"},
          "nonce" => %{"type" => "string"},
          "blockHash" => %{"type" => "string"},
          "from" => %{"type" => "string"},
          "contractAddress" => %{"type" => "string"},
          "to" => %{"type" => "string"},
          "logIndex" => %{"type" => "string"},
          "value" => %{"type" => "null"},
          "tokenName" => %{"type" => "string"},
          "tokenID" => %{"type" => "string"},
          "tokenSymbol" => %{"type" => "string"},
          "tokenDecimal" => %{"type" => "string"},
          "transactionIndex" => %{"type" => "string"},
          "gas" => %{"type" => "string"},
          "gasPrice" => %{"type" => "string"},
          "gasUsed" => %{"type" => "string"},
          "cumulativeGasUsed" => %{"type" => "string"},
          "input" => %{"type" => "string"},
          "confirmations" => %{"type" => "string"}
        }
      }
    })
  end

  defp tokenbalance_schema, do: resolve_schema(%{"type" => ["string", "null"]})

  defp tokenlist_schema do
    resolve_schema(%{
      "type" => ["array", "null"],
      "items" => %{
        "type" => "object",
        "properties" => %{
          "balance" => %{"type" => "string"},
          "contractAddress" => %{"type" => "string"},
          "name" => %{"type" => "string"},
          "decimals" => %{"type" => "string"},
          "symbol" => %{"type" => "string"},
          "type" => %{"type" => "string"}
        }
      }
    })
  end

  defp block_schema do
    resolve_schema(%{
      "type" => ["array", "null"],
      "items" => %{
        "type" => "object",
        "properties" => %{
          "blockNumber" => %{"type" => "string"},
          "timeStamp" => %{"type" => "string"},
          "blockReward" => %{"type" => "string"}
        }
      }
    })
  end

  defp resolve_schema(result) do
    %{
      "type" => "object",
      "properties" => %{
        "message" => %{"type" => "string"},
        "status" => %{"type" => "string"}
      }
    }
    |> put_in(["properties", "result"], result)
    |> ExJsonSchema.Schema.resolve()
  end
end
