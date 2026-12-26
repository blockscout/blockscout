# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretationTest do
  use BlockScoutWeb.ConnCase, async: false

  import Explorer.Chain.SmartContract.Proxy.Models.Implementation, only: [proxy_implementations_association: 0]
  import Explorer.Chain.UserOperationHelper
  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Mox

  alias BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation
  alias Explorer.Chain.{Address, Transaction, UserOperation}
  alias Explorer.{Repo, TestHelper}
  alias Explorer.SmartContract.SigProviderInterface
  alias Explorer.Utility.DeferredImportQueue
  alias Plug.Conn

  # set(uint256) of SimpleStorage, the ABI of the `:smart_contract` and `:contract_method` factories
  @set_input "0x60fe47b10000000000000000000000000000000000000000000000000000000000000001"

  # the response of the cache batch endpoint for a hash without a cached summary
  @cache_miss %{"success" => false, "error" => "Cache entry not found"}

  setup do
    bypass = Bypass.open()
    original_config = Application.get_env(:block_scout_web, TransactionInterpretation)
    original_tesla_adapter = Application.get_env(:tesla, :adapter)

    Application.put_env(
      :block_scout_web,
      TransactionInterpretation,
      Keyword.merge(original_config || [], enabled: true, service_url: "http://localhost:#{bypass.port}")
    )

    Application.put_env(:tesla, :adapter, Tesla.Adapter.Mint)

    on_exit(fn ->
      Application.put_env(:block_scout_web, TransactionInterpretation, original_config)
      Application.put_env(:tesla, :adapter, original_tesla_adapter)
    end)

    %{bypass: bypass}
  end

  describe "interpret_batch/1" do
    test "sends the request bodies of the single transaction summary for successful transactions", %{
      bypass: bypass
    } do
      # the verified contract is not a proxy
      stub(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options ->
        {:ok, Enum.map(requests, &%{id: &1.id, result: "0x" <> String.duplicate("0", 64)})}
      end)

      sender = insert(:address)
      insert(:address_to_tag, address: sender, tag: insert(:address_tag))
      insert(:contract_method)
      smart_contract = insert(:smart_contract)
      unverified_contract = insert(:contract_address)
      erc_1155_token = insert(:token, type: "ERC-1155")

      verified_contract_call =
        :transaction
        |> insert(from_address: sender, to_address: Repo.get!(Address, smart_contract.address_hash), input: @set_input)
        |> with_block(status: :ok)

      # more logs, token transfers and internal transactions than a request body takes
      for index <- 0..51 do
        insert(:log,
          transaction: verified_contract_call,
          index: index,
          block: verified_contract_call.block,
          block_number: verified_contract_call.block_number,
          address: unverified_contract
        )

        insert(:token_transfer,
          transaction: verified_contract_call,
          block: verified_contract_call.block,
          block_number: verified_contract_call.block_number,
          log_index: index
        )

        insert(:internal_transaction,
          transaction: verified_contract_call,
          index: index,
          block_number: verified_contract_call.block_number,
          transaction_index: verified_contract_call.index,
          value: index
        )
      end

      unverified_contract_call =
        :transaction
        |> insert(from_address: sender, to_address: unverified_contract, input: @set_input)
        |> with_block(status: :ok)

      insert(:token_transfer,
        transaction: unverified_contract_call,
        block: unverified_contract_call.block,
        block_number: unverified_contract_call.block_number,
        log_index: 0,
        token_contract_address: erc_1155_token.contract_address,
        token_type: "ERC-1155",
        token_ids: [1, 2],
        amounts: [10, 20],
        amount: nil
      )

      contract_creation =
        :transaction
        |> insert(from_address: sender, to_address: nil)
        |> with_contract_creation(insert(:contract_address))
        |> with_block(status: :ok)

      failed_transaction =
        :transaction
        |> insert(from_address: sender)
        |> with_block(status: :error, error: "Reverted")

      # the callers preload the proxy implementations of the addresses
      transactions =
        [verified_contract_call, failed_transaction, unverified_contract_call, contract_creation]
        |> Enum.map(&Repo.get!(Transaction, &1.hash))
        |> Repo.preload(
          to_address: proxy_implementations_association(),
          created_contract_address: proxy_implementations_association()
        )

      expected_bodies =
        transactions
        |> Enum.filter(&(&1.status == :ok))
        |> Enum.map(fn transaction ->
          {:ok, body} = TransactionInterpretation.get_request_body(transaction)
          body |> Utils.JSON.encode!() |> Jason.decode!()
        end)

      test_pid = self()
      expect_cache_misses(bypass)

      Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        send(test_pid, {:request_bodies, Jason.decode!(body)})
        Conn.resp(conn, 500, "")
      end)

      assert TransactionInterpretation.interpret_batch(transactions) == %{}
      assert_received {:request_bodies, request_bodies}

      assert length(request_bodies) == 3
      assert request_bodies == expected_bodies

      [verified_contract_call_body, unverified_contract_call_body, _contract_creation_body] = request_bodies
      assert length(verified_contract_call_body["logs_data"]["items"]) == 50
      assert length(verified_contract_call_body["data"]["token_transfers"]) == 50

      assert length(verified_contract_call_body["data"]["internal_transactions"]) == 50

      assert %{"method_call" => "set(uint256 x)"} = verified_contract_call_body["data"]["decoded_input"]
      assert %{"method_call" => "set(uint256 x)"} = unverified_contract_call_body["data"]["decoded_input"]
      assert length(unverified_contract_call_body["data"]["token_transfers"]) == 2
      assert [%{"label" => _}] = verified_contract_call_body["data"]["from"]["public_tags"]
    end

    test "doesn't fail on an empty response of the cache", %{bypass: bypass} do
      transaction = :transaction |> insert() |> with_block(status: :ok)

      Bypass.expect(bypass, "POST", "/cache/batch", &Conn.resp(&1, 200, ""))
      Bypass.expect(bypass, "POST", "/transactions/summary/batch", &Conn.resp(&1, 500, ""))

      assert TransactionInterpretation.interpret_batch([transaction]) == %{}
    end

    test "takes the same number of queries whatever the number of the called methods and contracts", %{
      bypass: bypass
    } do
      expect_cache_misses(bypass)
      Bypass.expect(bypass, "POST", "/transactions/summary/batch", &Conn.resp(&1, 500, ""))

      [one_count, many_count] =
        for count <- [1, 5] do
          transactions =
            1..count
            |> Enum.flat_map(fn index ->
              verified_contract = Repo.get!(Address, insert(:smart_contract).address_hash)

              [
                :transaction |> insert(to_address: verified_contract, input: @set_input) |> with_block(status: :ok),
                :transaction
                |> insert(to_address: insert(:contract_address), input: unknown_method_input(index))
                |> with_block(status: :ok)
              ]
            end)
            |> Enum.map(&Repo.get!(Transaction, &1.hash))
            |> Repo.preload(to_address: proxy_implementations_association())

          count_queries(fn -> TransactionInterpretation.interpret_batch(transactions) end)
        end

      assert one_count > 0
      assert many_count == one_count
    end

    test "skips the zero-value calls, which the single transaction summary keeps", %{bypass: bypass} do
      transaction = :transaction |> insert() |> with_block(status: :ok)

      for {index, value} <- [{1, 0}, {2, 2}, {3, 0}, {4, 4}] do
        insert(:internal_transaction,
          transaction: transaction,
          index: index,
          block_number: transaction.block_number,
          transaction_index: transaction.index,
          value: value
        )
      end

      transaction = Repo.preload(transaction, to_address: proxy_implementations_association())
      {:ok, single_body} = TransactionInterpretation.get_request_body(transaction)
      single_body = single_body |> Utils.JSON.encode!() |> Jason.decode!()
      assert Enum.map(single_body["data"]["internal_transactions"], & &1["value"]) == ["0", "2", "0", "4"]

      test_pid = self()
      expect_cache_misses(bypass)

      Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        send(test_pid, {:request_bodies, Jason.decode!(body)})
        Conn.resp(conn, 500, "")
      end)

      assert TransactionInterpretation.interpret_batch([transaction]) == %{}
      assert_received {:request_bodies, [batch_body]}
      assert Enum.map(batch_body["data"]["internal_transactions"], & &1["value"]) == ["2", "4"]
    end

    test "preloads the tokens and the addresses of the summary template variables", %{bypass: bypass} do
      transaction = :transaction |> insert() |> with_block(status: :ok)
      token = insert(:token, name: "Template Token")
      address = insert(:address)
      insert(:address_to_tag, address: address, tag: insert(:address_tag, label: "template"))
      missing_address_hash = to_string(build(:address).hash)

      variables = %{
        "token" => %{"type" => "token", "value" => %{"address_hash" => to_string(token.contract_address_hash)}},
        "legacy_token" => %{"type" => "token", "value" => %{"address" => to_string(token.contract_address_hash)}},
        "address" => %{"type" => "address", "value" => %{"hash" => to_string(address.hash)}},
        "missing_address" => %{"type" => "address", "value" => %{"hash" => missing_address_hash}},
        "text" => %{"type" => "string", "value" => "text"}
      }

      summary = %{
        "success" => true,
        "data" => %{"summaries" => [%{"summary_template" => "", "summary_template_variables" => variables}]}
      }

      expect_cache_misses(bypass)

      Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
        Conn.resp(conn, 200, Jason.encode!([summary]))
      end)

      transaction_hash = transaction.hash

      assert %{
               ^transaction_hash => %{
                 "success" => true,
                 "data" => %{"summaries" => [%{"summary_template_variables" => preloaded_variables}]}
               }
             } = TransactionInterpretation.interpret_batch([transaction])

      assert %{"type" => "token", "value" => %{"name" => "Template Token"}} = preloaded_variables["token"]
      assert %{"type" => "token", "value" => %{"name" => "Template Token"}} = preloaded_variables["legacy_token"]

      assert %{"type" => "address", "value" => %{"public_tags" => [%{label: "template"}]}} =
               preloaded_variables["address"]

      assert preloaded_variables["missing_address"] == variables["missing_address"]
      assert preloaded_variables["text"] == variables["text"]
    end

    test "returns the cached summaries and sends only the other transactions", %{bypass: bypass} do
      cached_transaction = :transaction |> insert() |> with_block(status: :ok)
      transaction = :transaction |> insert() |> with_block(status: :ok)
      address = insert(:address)
      insert(:address_to_tag, address: address, tag: insert(:address_tag, label: "template"))
      cached_transaction_hash_string = to_string(cached_transaction.hash)
      transaction_hash_string = to_string(transaction.hash)

      cached_summary =
        summary(%{"address" => %{"type" => "address", "value" => %{"hash" => to_string(address.hash)}}})

      summary = summary(%{"text" => %{"type" => "string", "value" => "text"}})

      Bypass.expect_once(bypass, "POST", "/cache/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        case Jason.decode!(body) do
          [^cached_transaction_hash_string, ^transaction_hash_string] ->
            Conn.resp(conn, 200, Jason.encode!([cached_summary, @cache_miss]))

          _ ->
            Conn.resp(conn, 400, "unexpected request body")
        end
      end)

      Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)

        case Jason.decode!(body) do
          [%{"data" => %{"hash" => ^transaction_hash_string}}] -> Conn.resp(conn, 200, Jason.encode!([summary]))
          _ -> Conn.resp(conn, 400, "unexpected request body")
        end
      end)

      cached_transaction_hash = cached_transaction.hash
      transaction_hash = transaction.hash

      assert %{^cached_transaction_hash => cached_result, ^transaction_hash => ^summary} =
               results = TransactionInterpretation.interpret_batch([cached_transaction, transaction])

      assert map_size(results) == 2

      # the template variables of the cached summaries are preloaded too
      assert %{"data" => %{"summaries" => [%{"summary_template_variables" => %{"address" => address_variable}}]}} =
               cached_result

      assert %{"type" => "address", "value" => %{"public_tags" => [%{label: "template"}]}} = address_variable
    end

    test "returns a cached summary without the template variables with empty ones", %{bypass: bypass} do
      transactions = for _ <- 1..3, do: :transaction |> insert() |> with_block(status: :ok)
      summary_without_variables = %{"success" => true, "data" => %{"summaries" => [%{"summary_template" => ""}]}}
      summary = summary(%{"text" => %{"type" => "string", "value" => "text"}})

      Bypass.expect_once(bypass, "POST", "/cache/batch", fn conn ->
        Conn.resp(conn, 200, Jason.encode!([summary_without_variables, summary(nil), summary]))
      end)

      assert TransactionInterpretation.interpret_batch(transactions) ==
               transactions |> Enum.map(& &1.hash) |> Enum.zip([summary(%{}), summary(%{}), summary]) |> Map.new()
    end

    test "doesn't send OP Stack post-exec transactions" do
      initial_chain_type = Application.get_env(:explorer, :chain_type)
      Application.put_env(:explorer, :chain_type, :optimism)
      on_exit(fn -> Application.put_env(:explorer, :chain_type, initial_chain_type) end)

      # no expectations are set, so any request, including the one to the cache, would fail the test
      transaction = :transaction |> insert(type: 0x7D, to_address: nil) |> with_block(status: :ok)

      assert TransactionInterpretation.interpret_batch([transaction]) == %{}
    end

    test "doesn't send the transactions that a reorg has moved since they were read", %{bypass: bypass} do
      block = insert(:block)
      moved_transactions = for _ <- 1..2, do: :transaction |> insert() |> with_block(block, status: :ok)
      transaction = :transaction |> insert() |> with_block(status: :ok)
      with_reorg(moved_transactions)

      transaction_hash_string = to_string(transaction.hash)
      expect_cache_misses(bypass)

      Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        assert [%{"data" => %{"hash" => ^transaction_hash_string}}] = Jason.decode!(body)
        Conn.resp(conn, 200, Jason.encode!([summary(%{})]))
      end)

      assert TransactionInterpretation.interpret_batch(moved_transactions ++ [transaction]) ==
               %{transaction.hash => summary(%{})}
    end

    test "doesn't send the transactions whose logs or internal transactions are not imported yet", %{bypass: bypass} do
      enable_internal_transactions_fetcher()

      [transaction, without_logs, in_pending_block, pending_transaction] =
        for _ <- 1..4, do: :transaction |> insert() |> with_block(status: :ok)

      defer_logs(without_logs)

      insert(:pending_block_operation,
        block_hash: in_pending_block.block_hash,
        block_number: in_pending_block.block_number
      )

      insert(:pending_transaction_operation, transaction_hash: pending_transaction.hash)

      transaction_hash_string = to_string(transaction.hash)
      expect_cache_misses(bypass)

      Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        assert [%{"data" => %{"hash" => ^transaction_hash_string}}] = Jason.decode!(body)
        Conn.resp(conn, 200, Jason.encode!([summary(%{})]))
      end)

      assert TransactionInterpretation.interpret_batch([
               transaction,
               without_logs,
               in_pending_block,
               pending_transaction
             ]) == %{transaction.hash => summary(%{})}
    end

    test "doesn't send a transaction whose logs are imported while the request bodies are being built", %{
      bypass: bypass
    } do
      transaction = :transaction |> insert() |> with_block(status: :ok)
      defer_logs(transaction)

      # a request to the summary batch endpoint would fail the test
      expect_cache_misses(bypass)

      after_query("logs", fn -> DeferredImportQueue.dequeue(Repo, :logs, [transaction.block_number]) end)

      assert TransactionInterpretation.interpret_batch([transaction]) == %{}
    end

    test "sends the transactions with pending internal transactions when nothing fetches them", %{bypass: bypass} do
      put_internal_transactions_fetcher_config(disabled?: true)

      transaction = :transaction |> insert() |> with_block(status: :ok)
      insert(:pending_block_operation, block_hash: transaction.block_hash, block_number: transaction.block_number)

      expect_cache_misses(bypass)

      Bypass.expect_once(
        bypass,
        "POST",
        "/transactions/summary/batch",
        &Conn.resp(&1, 200, Jason.encode!([summary(%{})]))
      )

      assert TransactionInterpretation.interpret_batch([transaction]) == %{transaction.hash => summary(%{})}
    end

    test "returns the cached summaries and marks the others when their request bodies are not built in time", %{
      bypass: bypass
    } do
      original_sig_provider_config = Application.get_env(:explorer, SigProviderInterface)

      # Sig-provider accepts the connection and never answers
      {:ok, sig_provider_socket} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, sig_provider_port} = :inet.port(sig_provider_socket)

      Application.put_env(:explorer, SigProviderInterface,
        enabled: true,
        service_url: "http://localhost:#{sig_provider_port}"
      )

      Application.put_env(
        :block_scout_web,
        TransactionInterpretation,
        Keyword.merge(Application.get_env(:block_scout_web, TransactionInterpretation), batch_bodies_timeout: 500)
      )

      on_exit(fn -> Application.put_env(:explorer, SigProviderInterface, original_sig_provider_config) end)

      cached_transaction = :transaction |> insert() |> with_block(status: :ok)
      transaction = :transaction |> insert() |> with_block(status: :ok)

      # the database doesn't know the event, so it is sent to Sig-provider
      insert(:log,
        block: transaction.block,
        block_number: transaction.block_number,
        transaction: transaction,
        transaction_index: transaction.index,
        first_topic: TestHelper.topic("0x0000000000000000000000000000000000000000000000000000000000005d19"),
        address: insert(:address)
      )

      summary = summary(%{})

      Bypass.expect_once(bypass, "POST", "/cache/batch", fn conn ->
        Conn.resp(conn, 200, Jason.encode!([summary, @cache_miss]))
      end)

      # a request to the summary batch endpoint would fail the test
      log =
        capture_log(fn ->
          assert TransactionInterpretation.interpret_batch([cached_transaction, transaction]) ==
                   %{cached_transaction.hash => summary, transaction.hash => :timeout}
        end)

      assert log =~ "[error]"
      assert log =~ "Request bodies of 1 transactions and 0 user operations"
    end

    test "marks only the sent transactions when the service doesn't respond in time" do
      # the service accepts the connections and never answers
      {:ok, service_socket} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, service_port} = :inet.port(service_socket)

      Application.put_env(
        :block_scout_web,
        TransactionInterpretation,
        Keyword.merge(Application.get_env(:block_scout_web, TransactionInterpretation),
          service_url: "http://localhost:#{service_port}",
          batch_post_timeout: 100
        )
      )

      transaction = :transaction |> insert() |> with_block(status: :ok)
      # is not sent, since a reorg has moved it since it was read
      moved_transaction = :transaction |> insert() |> with_block(status: :ok)
      with_reorg([moved_transaction])

      # the cache read times out too, after 2 s
      log =
        capture_log(fn ->
          assert TransactionInterpretation.interpret_batch([moved_transaction, transaction]) ==
                   %{transaction.hash => :timeout}
        end)

      assert log =~ "[warning]"
      assert log =~ "/cache/batch{:error, :timeout}"
      assert log =~ "[error]"
      assert log =~ "/transactions/summary/batch{:error, :timeout}"
    end

    test "sends no transactions when all their summaries are cached", %{bypass: bypass} do
      transaction = :transaction |> insert() |> with_block(status: :ok)
      summary = summary(%{})

      # a request to the summary batch endpoint would fail the test
      Bypass.expect_once(bypass, "POST", "/cache/batch", fn conn ->
        Conn.resp(conn, 200, Jason.encode!([summary]))
      end)

      assert TransactionInterpretation.interpret_batch([transaction]) == %{transaction.hash => summary}
    end

    test "sends all the transactions when the cache can't be read", %{bypass: bypass} do
      transaction = :transaction |> insert() |> with_block(status: :ok)
      summary = summary(%{})

      # error status, response of a different length
      for {status, body} <- [{500, "error"}, {200, "[]"}] do
        Bypass.expect_once(bypass, "POST", "/cache/batch", fn conn ->
          Conn.resp(conn, status, body)
        end)

        Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
          Conn.resp(conn, 200, Jason.encode!([summary]))
        end)

        log =
          capture_log(fn ->
            assert TransactionInterpretation.interpret_batch([transaction]) == %{transaction.hash => summary}
          end)

        # the summaries are still there, so it is not an error
        assert log =~ "[warning]"
        refute log =~ "[error]"
      end
    end
  end

  describe "user operations" do
    setup :setup_user_operations

    test "have a request body with the call, the first logs and the token transfers of the operation" do
      hide_scam_addresses()
      insert(:contract_method)
      smart_contract = insert(:smart_contract)
      insert(:address_name, address: Repo.get!(Address, smart_contract.address_hash), name: "Target", primary: true)
      sender = insert(:contract_address)

      bundle = :transaction |> insert() |> with_block(status: :ok)
      # the log 0 is of another user operation of the bundle, and the log 1 is not of a token transfer
      [_, %{log_index: 1} = token_transfer, scam_token_transfer | _] = insert_logs_and_token_transfers(bundle, 0..60)
      Repo.delete!(token_transfer)
      insert(:scam_badge_to_address, address_hash: scam_token_transfer.token_contract_address_hash)

      user_operation =
        insert_user_operation(bundle,
          sender_address: sender,
          call_data: execute_call_data(smart_contract.address_hash, @set_input),
          user_logs_start_index: 1,
          user_logs_count: 60
        )

      %{"data" => data, "logs_data" => %{"items" => logs}} = user_operation |> response() |> request_body()

      assert Enum.map(logs, & &1["index"]) == Enum.to_list(1..50)
      assert [%{"transaction_hash" => transaction_hash, "block_timestamp" => <<_::binary>>} | _] = logs
      assert transaction_hash == to_string(bundle.hash)

      # unlike on the feed, the token transfers of scam tokens are there
      assert data["token_transfers"] |> Enum.map(& &1["log_index"]) |> Enum.sort() == Enum.to_list(2..50)

      assert %{
               "type" => 0,
               "value" => "0",
               "status" => "ok",
               "method" => "set",
               "raw_input" => @set_input,
               "decoded_input" => %{"method_call" => "set(uint256 x)"},
               "transaction_types" => [],
               "internal_transactions" => []
             } = data

      assert data["hash"] == to_string(user_operation.hash)
      assert data["from"]["hash"] == Address.checksum(sender.hash)
      assert data["to"]["hash"] == Address.checksum(smart_contract.address_hash)
      assert %{"is_contract" => true, "is_verified" => false} = data["from"]
      assert %{"is_contract" => true, "is_verified" => true, "name" => "Target"} = data["to"]
    end

    test "are called by themselves in the request body when the call data is not a known call" do
      user_operation =
        :transaction |> insert() |> with_block(status: :ok) |> insert_user_operation(call_data: "0x12345678")

      assert %{"data" => %{"from" => %{"hash" => sender}, "to" => %{"hash" => sender}, "raw_input" => "0x12345678"}} =
               user_operation |> response() |> request_body()
    end

    test "are sent with the request bodies of the single summary together with the transactions", %{bypass: bypass} do
      insert(:contract_method)
      smart_contract = insert(:smart_contract)
      sender = insert(:contract_address)
      insert(:address_to_tag, address: sender, tag: insert(:address_tag))

      bundle = :transaction |> insert() |> with_block(status: :ok)
      insert_logs_and_token_transfers(bundle, 0..5)

      user_operations =
        for {start_index, count} <- [{3, 2}, {0, 3}, {6, 0}] do
          insert_user_operation(bundle,
            sender_address: sender,
            call_data: execute_call_data(smart_contract.address_hash, @set_input),
            user_logs_start_index: start_index,
            user_logs_count: count
          )
        end

      failed_user_operation = insert_user_operation(bundle, status: false)
      transaction = :transaction |> insert() |> with_block(status: :ok)

      expected_bodies = Enum.map(user_operations, &(&1 |> response() |> request_body()))
      [operation_hash, _, _] = hashes = Enum.map(user_operations, &to_string(&1.hash))

      test_pid = self()

      Bypass.expect_once(bypass, "POST", "/cache/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        send(test_pid, {:cache_hashes, Jason.decode!(body)})
        Conn.resp(conn, 200, Jason.encode!(List.duplicate(@cache_miss, 4)))
      end)

      Bypass.expect_once(bypass, "POST", "/transactions/summary/batch", fn conn ->
        {:ok, body, conn} = Conn.read_body(conn)
        bodies = Jason.decode!(body)
        send(test_pid, {:request_bodies, bodies})
        results = Enum.map(bodies, &if(&1["data"]["hash"] == operation_hash, do: summary(%{}), else: @cache_miss))
        Conn.resp(conn, 200, Jason.encode!(results))
      end)

      # as the feed has them, without the call data
      loaded_user_operations = Enum.map(user_operations ++ [failed_user_operation], &Repo.get!(UserOperation, &1.hash))

      assert TransactionInterpretation.interpret_batch([transaction | loaded_user_operations]) ==
               %{List.first(user_operations).hash => summary(%{})}

      assert_received {:cache_hashes, cache_hashes}
      assert Enum.sort(cache_hashes) == Enum.sort([to_string(transaction.hash) | hashes])

      assert_received {:request_bodies, request_bodies}
      assert Enum.count(request_bodies) == 4
      request_bodies = Map.new(request_bodies, &{&1["data"]["hash"], &1})
      assert Enum.map(hashes, &request_bodies[&1]) == expected_bodies

      assert [[3, 4], [0, 1, 2], []] ==
               Enum.map(hashes, fn hash -> Enum.map(request_bodies[hash]["logs_data"]["items"], & &1["index"]) end)

      assert [%{"label" => _}] = request_bodies[operation_hash]["data"]["from"]["public_tags"]
    end

    test "take the same number of queries whatever their number", %{bypass: bypass} do
      expect_cache_misses(bypass)
      Bypass.expect(bypass, "POST", "/transactions/summary/batch", &Conn.resp(&1, 500, ""))

      [one_count, many_count] =
        for count <- [1, 5] do
          user_operations =
            for index <- 1..count do
              bundle = :transaction |> insert() |> with_block(status: :ok)
              insert_logs_and_token_transfers(bundle, 0..1)
              target = insert(:contract_address)

              user_operation =
                insert_user_operation(bundle,
                  call_data: execute_call_data(target.hash, unknown_method_input(index)),
                  user_logs_count: 2
                )

              Repo.get!(UserOperation, user_operation.hash)
            end

          count_queries(fn -> TransactionInterpretation.interpret_batch(user_operations) end)
        end

      assert one_count > 0
      assert many_count == one_count
    end

    test "are not sent when a reorg has moved their bundle since they were read", %{bypass: bypass} do
      bundle = :transaction |> insert() |> with_block(status: :ok)
      user_operation = insert_user_operation(bundle, [])
      with_reorg([bundle])

      # a request to the summary batch endpoint would fail the test
      expect_cache_misses(bypass)

      assert TransactionInterpretation.interpret_batch([user_operation]) == %{}
    end

    test "are not sent until the logs of their bundle are imported", %{bypass: bypass} do
      bundle = :transaction |> insert() |> with_block(status: :ok)
      user_operation = insert_user_operation(bundle, [])
      defer_logs(bundle)

      # a request to the summary batch endpoint would fail the test
      expect_cache_misses(bypass)

      assert TransactionInterpretation.interpret_batch([user_operation]) == %{}
    end

    test "have no summaries when the logs can't be read", %{bypass: bypass} do
      expect_cache_misses(bypass)
      user_operation = insert_user_operation(:transaction |> insert() |> with_block(status: :ok), [])

      Explorer.DataCase.with_table_locked("logs", fn ->
        assert TransactionInterpretation.interpret_batch([user_operation]) == %{}
      end)
    end
  end

  defp hide_scam_addresses do
    initial_hide_scam_addresses = Application.get_env(:block_scout_web, :hide_scam_addresses)
    Application.put_env(:block_scout_web, :hide_scam_addresses, true)
    on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, initial_hide_scam_addresses) end)
  end

  defp enable_internal_transactions_fetcher, do: put_internal_transactions_fetcher_config(disabled?: false)

  defp put_internal_transactions_fetcher_config(config) do
    initial_config = Application.get_env(:indexer, Indexer.Fetcher.InternalTransaction)
    Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction, Keyword.merge(initial_config || [], config))
    on_exit(fn -> Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction, initial_config) end)
  end

  # the block import leaves the block in the queue when the `logs` table is locked
  defp defer_logs(transaction) do
    now = DateTime.utc_now()
    DeferredImportQueue.enqueue(Repo, :logs, [transaction.block_number], %{inserted_at: now, updated_at: now})
  end

  defp insert_logs_and_token_transfers(transaction, log_indexes) do
    address = insert(:contract_address)

    for log_index <- log_indexes do
      insert(:log,
        transaction: transaction,
        index: log_index,
        block: transaction.block,
        block_number: transaction.block_number,
        address: address
      )

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        log_index: log_index
      )
    end
  end

  # a call of a method without a known ABI, a different one for each index
  defp unknown_method_input(index),
    do: "0x" <> String.pad_leading(Integer.to_string(index, 16), 8, "0") <> String.duplicate("0", 64)

  # the call data of `execute(address,uint256,bytes)`
  defp execute_call_data(target_hash, "0x" <> call_data) do
    "0x" <> target = to_string(target_hash)
    word = &(&1 |> Integer.to_string(16) |> String.pad_leading(64, "0"))

    "0xb61d27f6" <>
      String.pad_leading(target, 64, "0") <> word.(0) <> word.(96) <> word.(div(byte_size(call_data), 2)) <> call_data
  end

  # the fields of the microservice response the request body needs
  defp response(%UserOperation{} = user_operation) do
    {execute_target, execute_call_data} =
      case UserOperation.execute_call(user_operation) do
        nil -> {nil, nil}
        {target, call_data} -> {Address.checksum(target), to_string(call_data)}
      end

    %{
      "hash" => to_string(user_operation.hash),
      "sender" => Address.checksum(user_operation.sender),
      "call_data" => to_string(user_operation.call_data),
      "execute_target" => execute_target,
      "execute_call_data" => execute_call_data,
      "transaction_hash" => to_string(user_operation.transaction_hash),
      "block_hash" => to_string(user_operation.block_hash),
      "block_number" => to_string(user_operation.block_number),
      "user_logs_start_index" => user_operation.user_logs_start_index,
      "user_logs_count" => user_operation.user_logs_count,
      "status" => user_operation.status
    }
  end

  defp request_body(response) do
    response |> TransactionInterpretation.get_user_op_request_body() |> Utils.JSON.encode!() |> Jason.decode!()
  end

  defp count_queries(fun) do
    test_pid = self()
    handler_id = "count-queries-#{System.unique_integer()}"

    # the background processes of the application make queries too
    handler = fn _event, _measurements, _metadata, _config ->
      if test_pid in [self() | Process.get(:"$callers", [])], do: send(test_pid, :query)
    end

    :ok = :telemetry.attach(handler_id, [:explorer, :repo, :query], handler, nil)

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end

    count_messages(:query, 0)
  end

  # calls `fun` after each query with the table made by the test process or its tasks
  defp after_query(table, fun) do
    test_pid = self()
    handler_id = "after-query-#{System.unique_integer()}"

    handler = fn _event, _measurements, metadata, _config ->
      if metadata.query =~ ~s("#{table}") and test_pid in [self() | Process.get(:"$callers", [])], do: fun.()
    end

    :ok = :telemetry.attach(handler_id, [:explorer, :repo, :query], handler, nil)
    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp count_messages(message, count) do
    receive do
      ^message -> count_messages(message, count + 1)
    after
      0 -> count
    end
  end

  # responds to the cache request as if nothing were cached
  defp expect_cache_misses(bypass) do
    Bypass.expect(bypass, "POST", "/cache/batch", fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      Conn.resp(conn, 200, body |> Jason.decode!() |> Enum.map(fn _hash -> @cache_miss end) |> Jason.encode!())
    end)
  end

  defp summary(variables) do
    %{
      "success" => true,
      "data" => %{"summaries" => [%{"summary_template" => "", "summary_template_variables" => variables}]}
    }
  end
end
