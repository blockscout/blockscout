# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretationTest do
  use BlockScoutWeb.ConnCase, async: false

  import Explorer.Chain.SmartContract.Proxy.Models.Implementation, only: [proxy_implementations_association: 0]
  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Mox

  alias BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation
  alias Explorer.Chain.{Address, Transaction}
  alias Explorer.Repo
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
