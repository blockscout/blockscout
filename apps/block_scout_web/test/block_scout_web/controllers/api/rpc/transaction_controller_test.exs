# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.RPC.TransactionControllerTest do
  use BlockScoutWeb.ConnCase

  import Mox

  alias Explorer.Chain.Import
  alias Explorer.Repo
  alias Explorer.Utility.DeferredImportQueue

  @moduletag capture_log: true

  @chain_type Application.compile_env(:explorer, :chain_type)

  @first_topic_hex_string_1 "0x7fcf532c15f0a6db0bd6d0e038bea71d30d808c7d98cb3bf7268a95bf5081b65"
  @second_topic_hex_string_1 "0x00000000000000000000000098a9dc37d3650b5b30d6c12789b3881ee0b70c16"
  @gettxinfo_params %{"module" => "transaction", "action" => "gettxinfo"}

  setup :verify_on_exit!

  defp topic(topic_hex_string) do
    {:ok, topic} = Explorer.Chain.Hash.Full.cast(topic_hex_string)
    topic
  end

  describe "gettxreceiptstatus" do
    test "with missing txhash", %{conn: conn} do
      params = %{
        "module" => "transaction",
        "action" => "gettxreceiptstatus"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = resolve_schema()
      assert ExJsonSchema.Validator.valid?(schema, response)
      assert response["message"] =~ "txhash is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
    end

    test "with an invalid txhash", %{conn: conn} do
      params = %{
        "module" => "transaction",
        "action" => "gettxreceiptstatus",
        "txhash" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = resolve_schema()
      assert ExJsonSchema.Validator.valid?(schema, response)
      assert response["message"] =~ "Invalid txhash format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
    end

    test "with a txhash that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "transaction",
        "action" => "gettxreceiptstatus",
        "txhash" => "0x40eb908387324f2b575b4879cd9d7188f69c8fc9d87c901b9e2daaea4b442170"
      }

      schema =
        resolve_schema(%{
          "type" => "object",
          "properties" => %{
            "status" => %{"type" => "string"}
          }
        })

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert ExJsonSchema.Validator.valid?(schema, response)
      assert response["result"] == %{"status" => ""}
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with ok status", %{conn: conn} do
      block = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(block, status: :ok)

      params = %{
        "module" => "transaction",
        "action" => "gettxreceiptstatus",
        "txhash" => "#{transaction.hash}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == %{"status" => "1"}
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with error status", %{conn: conn} do
      block = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(block, status: :error)

      params = %{
        "module" => "transaction",
        "action" => "gettxreceiptstatus",
        "txhash" => "#{transaction.hash}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == %{"status" => "0"}
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with nil status", %{conn: conn} do
      transaction = insert(:transaction, status: nil)

      params = %{
        "module" => "transaction",
        "action" => "gettxreceiptstatus",
        "txhash" => "#{transaction.hash}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == %{"status" => ""}
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end
  end

  describe "getstatus" do
    test "with missing txhash", %{conn: conn} do
      params = %{
        "module" => "transaction",
        "action" => "getstatus"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = resolve_schema()
      assert ExJsonSchema.Validator.valid?(schema, response)
      assert response["message"] =~ "txhash is required"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
    end

    test "with an invalid txhash", %{conn: conn} do
      params = %{
        "module" => "transaction",
        "action" => "getstatus",
        "txhash" => "badhash"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      schema = resolve_schema()
      assert ExJsonSchema.Validator.valid?(schema, response)
      assert response["message"] =~ "Invalid txhash format"
      assert response["status"] == "0"
      assert Map.has_key?(response, "result")
      refute response["result"]
    end

    test "with a txhash that doesn't exist", %{conn: conn} do
      params = %{
        "module" => "transaction",
        "action" => "getstatus",
        "txhash" => "0x40eb908387324f2b575b4879cd9d7188f69c8fc9d87c901b9e2daaea4b442170"
      }

      expected_result = %{
        "isError" => "0",
        "errDescription" => ""
      }

      schema =
        resolve_schema(%{
          "type" => "object",
          "properties" => %{
            "isError" => %{"type" => "string"},
            "errDescription" => %{"type" => "string"}
          }
        })

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert ExJsonSchema.Validator.valid?(schema, response)
      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with ok status", %{conn: conn} do
      block = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(block, status: :ok)

      params = %{
        "module" => "transaction",
        "action" => "getstatus",
        "txhash" => "#{transaction.hash}"
      }

      expected_result = %{
        "isError" => "0",
        "errDescription" => ""
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with error", %{conn: conn} do
      error = "some error"

      transaction_details = [
        status: :error,
        error: error
      ]

      transaction =
        :transaction
        |> insert()
        |> with_block(transaction_details)

      internal_transaction_details = [
        transaction: transaction,
        transaction_index: transaction.index,
        index: 0,
        type: :reward,
        error: error,
        block_number: transaction.block_number
      ]

      insert(:internal_transaction, internal_transaction_details)

      params = %{
        "module" => "transaction",
        "action" => "getstatus",
        "txhash" => "#{transaction.hash}"
      }

      expected_result = %{
        "isError" => "1",
        "errDescription" => error
      }

      response =
        conn
        |> get("/api", params)
        |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with failed status but awaiting internal transactions", %{conn: conn} do
      transaction_details = [
        status: :error,
        error: nil
      ]

      transaction =
        :transaction
        |> insert()
        |> with_block(transaction_details)

      params = %{
        "module" => "transaction",
        "action" => "getstatus",
        "txhash" => "#{transaction.hash}"
      }

      expected_result = %{
        "isError" => "1",
        "errDescription" => "awaiting internal transactions"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with nil status", %{conn: conn} do
      transaction = insert(:transaction, status: nil)

      params = %{
        "module" => "transaction",
        "action" => "getstatus",
        "txhash" => "#{transaction.hash}"
      }

      expected_result = %{
        "isError" => "0",
        "errDescription" => ""
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"] == expected_result
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end
  end

  describe "gettxinfo action" do
    test "paginates logs", %{conn: conn} do
      block = insert(:block, hash: "0x30d522bcf2d8e0cabc286e6e40623c475c3bc05d0ec484ea239c103b1ac0ded9", number: 99)

      transaction =
        :transaction
        |> insert(hash: "0x13b6bb8e06322096dc83e8d7e6332ca19919ea642212cd259c6b20e7523a0599")
        |> with_block(block, status: :ok)

      address = insert(:address)

      Enum.each(1..100, fn _ ->
        insert(:log,
          address: address,
          transaction: transaction,
          first_topic: topic(@first_topic_hex_string_1),
          second_topic: topic(@second_topic_hex_string_1),
          block: block,
          block_number: block.number
        )
      end)

      params1 = %{
        "module" => "transaction",
        "action" => "gettxinfo",
        "txhash" => "#{transaction.hash}"
      }

      schema =
        resolve_schema(%{
          "type" => "object",
          "properties" => %{
            "next_page_params" => %{
              "type" => ["object", "null"],
              "properties" => %{
                "action" => %{"type" => "string"},
                "index" => %{"type" => "number"},
                "module" => %{"type" => "string"},
                "txhash" => %{"type" => "string"}
              }
            },
            "logs" => %{
              "type" => "array",
              "items" => %{"type" => "object"}
            }
          }
        })

      assert response1 =
               conn
               |> get("/api", params1)
               |> json_response(200)

      assert ExJsonSchema.Validator.valid?(schema, response1)
      assert response1["status"] == "1"
      assert response1["message"] == "OK"

      assert %{
               "action" => "gettxinfo",
               "index" => _,
               "module" => "transaction",
               "txhash" => _
             } = response1["result"]["next_page_params"]

      params2 = response1["result"]["next_page_params"]

      assert response2 =
               conn
               |> get("/api", params2)
               |> json_response(200)

      assert ExJsonSchema.Validator.valid?(schema, response2)
      assert response2["status"] == "1"
      assert response2["message"] == "OK"
      assert is_nil(response2["result"]["next_page_params"])
      assert response1["result"]["logs"] != response2["result"]["logs"]
    end

    test "paginates logs with items_count", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      address = insert(:address)

      Enum.each(1..3, fn _ ->
        insert(:log,
          address: address,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        )
      end)

      params = %{
        "module" => "transaction",
        "action" => "gettxinfo",
        "txhash" => "#{transaction.hash}",
        "items_count" => "2"
      }

      assert response1 =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert Enum.count(response1["result"]["logs"]) == 2
      assert %{"index" => _} = next_page_params = response1["result"]["next_page_params"]

      assert response2 =
               conn
               |> get("/api", Map.put(next_page_params, "items_count", "2"))
               |> json_response(200)

      assert Enum.count(response2["result"]["logs"]) == 1
      assert is_nil(response2["result"]["next_page_params"])
    end

    if @chain_type in [:optimism, :scroll] do
      test "returns the rollup L1 fee so that gasUsed * gasPrice + L1FeesPaid is the total fee", %{conn: conn} do
        {attrs, expected_fields} =
          case @chain_type do
            :optimism ->
              {[
                 l1_fee: %Explorer.Chain.Wei{value: Decimal.new(83_741_055_139)},
                 l1_gas_used: Decimal.new(1600),
                 l1_gas_price: %Explorer.Chain.Wei{value: Decimal.new(2_227_405)},
                 l1_fee_scalar: Decimal.new("0.684")
               ],
               %{
                 "L1FeesPaid" => "83741055139",
                 "L1GasUsed" => "1600",
                 "L1GasPrice" => "2227405",
                 "L1FeeScalar" => "0.684"
               }}

            :scroll ->
              {[l1_fee: %Explorer.Chain.Wei{value: Decimal.new(83_741_055_139)}], %{"L1FeesPaid" => "83741055139"}}
          end

        transaction =
          :transaction
          |> insert(attrs)
          |> with_block(status: :ok)

        params = %{
          "module" => "transaction",
          "action" => "gettxinfo",
          "txhash" => "#{transaction.hash}"
        }

        assert %{"result" => result, "status" => "1"} =
                 conn
                 |> get("/api", params)
                 |> json_response(200)

        assert Map.take(result, Map.keys(expected_fields)) == expected_fields

        {:actual, total_fee} = Explorer.Chain.Transaction.fee(transaction, :wei)

        assert Decimal.equal?(
                 total_fee,
                 String.to_integer(result["gasUsed"]) * String.to_integer(result["gasPrice"]) +
                   String.to_integer(result["L1FeesPaid"])
               )
      end
    else
      test "carries no rollup L1 fee fields on chains without an L1 fee", %{conn: conn} do
        transaction =
          :transaction
          |> insert()
          |> with_block()

        params = %{
          "module" => "transaction",
          "action" => "gettxinfo",
          "txhash" => "#{transaction.hash}"
        }

        assert %{"result" => result, "status" => "1"} =
                 conn
                 |> get("/api", params)
                 |> json_response(200)

        refute Map.has_key?(result, "L1FeesPaid")
      end
    end

    test "with a txhash with revert reason from DB", %{conn: conn} do
      block = insert(:block, number: 100)

      transaction =
        :transaction
        |> insert(revert_reason: "No credit of that type")
        |> with_block(block)

      insert(:address)

      params = %{
        "module" => "transaction",
        "action" => "gettxinfo",
        "txhash" => "#{transaction.hash}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"]["revertReason"] == "No credit of that type"
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with empty revert reason from DB", %{conn: conn} do
      block = insert(:block, number: 100)

      transaction =
        :transaction
        |> insert(revert_reason: "")
        |> with_block(block)

      insert(:address)

      params = %{
        "module" => "transaction",
        "action" => "gettxinfo",
        "txhash" => "#{transaction.hash}"
      }

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"]["revertReason"] == ""
      assert response["status"] == "1"
      assert response["message"] == "OK"
    end

    test "with a txhash with revert reason from the archive node", %{conn: conn} do
      block = insert(:block, number: 100, hash: "0x3e51328bccedee581e8ba35190216a61a5d67fd91ca528f3553142c0c7d18391")

      transaction =
        :transaction
        |> insert(
          error: "Reverted",
          status: :error,
          block_hash: block.hash,
          block_number: block.number,
          cumulative_gas_used: 884_322,
          gas_used: 106_025,
          index: 0,
          hash: "0xac2a7dab94d965893199e7ee01649e2d66f0787a4c558b3118c09e80d4df8269"
        )

      insert(:address)

      # Error("No credit of that type")
      hex_reason =
        "0x08c379a0000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000164e6f20637265646974206f662074686174207479706500000000000000000000"

      expect(
        EthereumJSONRPC.Mox,
        :json_rpc,
        fn
          [%{method: "debug_traceTransaction"}], _options ->
            {:ok,
             [
               %{
                 id: 0,
                 result: %{
                   "from" => "0x6a17ca3bbf83764791f4a9f2b4dbbaebbc8b3e0d",
                   "gas" => "0x5208",
                   "gasUsed" => "0x5208",
                   "input" => "0x01",
                   "output" => hex_reason,
                   "to" => "0x7ed1e469fcb3ee19c0366d829e291451be638e59",
                   "type" => "CALL",
                   "value" => "0x86b3"
                 }
               }
             ]}

          [%{method: "trace_replayTransaction"}], _options ->
            {:ok,
             [
               %{
                 id: 0,
                 result: %{
                   "output" => "0x",
                   "stateDiff" => nil,
                   "trace" => [
                     %{
                       "action" => %{
                         "callType" => "call",
                         "from" => "0x6a17ca3bbf83764791f4a9f2b4dbbaebbc8b3e0d",
                         "gas" => "0x5208",
                         "input" => "0x01",
                         "to" => "0x7ed1e469fcb3ee19c0366d829e291451be638e59",
                         "value" => "0x86b3"
                       },
                       "error" => "Reverted",
                       "result" => %{
                         "gasUsed" => "0x5208",
                         "output" => hex_reason
                       },
                       "subtraces" => 0,
                       "traceAddress" => [],
                       "type" => "call"
                     }
                   ],
                   "transactionHash" => "0xdf5574290913659a1ac404ccf2d216c40587f819400a52405b081dda728ac120",
                   "vmTrace" => nil
                 }
               }
             ]}

          %{method: "eth_call"}, _options ->
            {:error,
             %{
               code: 3,
               data: hex_reason,
               message: "execution reverted"
             }}
        end
      )

      params = %{
        "module" => "transaction",
        "action" => "gettxinfo",
        "txhash" => "#{transaction.hash}"
      }

      init_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, tracer: "call_tracer", debug_trace_timeout: "5s")

      assert response =
               conn
               |> get("/api", params)
               |> json_response(200)

      assert response["result"]["revertReason"] == hex_reason
      assert response["status"] == "1"
      assert response["message"] == "OK"

      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, init_config)
    end

    test "responds with an error when txhash is not passed", %{conn: conn} do
      response = conn |> get("/api", @gettxinfo_params) |> json_response(200)

      assert %{"status" => "0", "result" => nil} = response
      assert response["message"] =~ "txhash is required"
      assert ExJsonSchema.Validator.valid?(resolve_schema(), response)
    end

    test "responds with an error when txhash is malformed", %{conn: conn} do
      params = Map.put(@gettxinfo_params, "txhash", "badhash")
      response = conn |> get("/api", params) |> json_response(200)

      assert %{"status" => "0", "result" => nil} = response
      assert response["message"] =~ "Invalid txhash format"
    end

    test "responds with an error when the transaction is unknown", %{conn: conn} do
      params = Map.put(@gettxinfo_params, "txhash", to_string(transaction_hash()))
      response = conn |> get("/api", params) |> json_response(200)

      assert %{"status" => "0", "result" => nil} = response
      assert response["message"] =~ "Transaction not found"
    end

    test "marks the result as not processed while the logs of the block of the transaction are deferred", %{
      conn: conn
    } do
      block = insert(:block, number: 10)
      transaction = :transaction |> insert() |> with_block(block, status: :ok)
      insert(:log, transaction: transaction, block: block, block_number: block.number)

      params = Map.put(@gettxinfo_params, "txhash", to_string(transaction.hash))

      # the deferred heights of the neighbor blocks don't affect the response
      DeferredImportQueue.enqueue(Repo, :logs, [9, 11], Import.timestamps())

      assert %{"status" => "1", "message" => "OK", "result" => %{"logs" => [_]}} =
               conn |> get("/api", params) |> json_response(200)

      DeferredImportQueue.enqueue(Repo, :logs, [10], Import.timestamps())

      response = conn |> get("/api", params) |> json_response(200)

      assert %{
               "status" => "2",
               "message" => "Some logs within this block range have not yet been processed",
               "result" => %{"hash" => hash, "logs" => [_]}
             } = response

      assert hash == to_string(transaction.hash)
      assert ExJsonSchema.Validator.valid?(resolve_schema(), response)
    end

    test "returns the transaction with its logs for a successful transaction", %{conn: conn} do
      block = insert(:block)
      transaction = :transaction |> insert() |> with_block(block, status: :ok)

      log =
        insert(:log,
          address: insert(:address),
          transaction: transaction,
          block: block,
          block_number: block.number,
          first_topic: topic(@first_topic_hex_string_1),
          second_topic: topic(@second_topic_hex_string_1)
        )

      expected_log = %{
        "address" => to_string(log.address_hash),
        "topics" => [@first_topic_hex_string_1, @second_topic_hex_string_1, nil, nil],
        "data" => to_string(log.data),
        "index" => to_string(log.index)
      }

      expected_result =
        Map.merge(
          %{
            "hash" => to_string(transaction.hash),
            "timeStamp" => block.timestamp |> DateTime.to_unix() |> to_string(),
            "blockNumber" => to_string(block.number),
            "confirmations" => "0",
            "success" => true,
            "from" => to_string(transaction.from_address_hash),
            "to" => to_string(transaction.to_address_hash),
            "value" => to_string(transaction.value.value),
            "input" => to_string(transaction.input),
            "gasLimit" => to_string(transaction.gas),
            "gasUsed" => to_string(transaction.gas_used),
            "gasPrice" => to_string(transaction.gas_price.value),
            "revertReason" => "",
            "logs" => [expected_log],
            "next_page_params" => nil
          },
          expected_l1_fee_fields()
        )

      schema =
        resolve_schema(%{
          "type" => "object",
          "properties" => %{
            "L1FeesPaid" => %{"type" => "string"},
            "L1GasUsed" => %{"type" => "string"},
            "L1GasPrice" => %{"type" => "string"},
            "L1FeeScalar" => %{"type" => "string"},
            "hash" => %{"type" => "string"},
            "timeStamp" => %{"type" => "string"},
            "blockNumber" => %{"type" => "string"},
            "confirmations" => %{"type" => "string"},
            "success" => %{"type" => "boolean"},
            "from" => %{"type" => "string"},
            "to" => %{"type" => "string"},
            "value" => %{"type" => "string"},
            "input" => %{"type" => "string"},
            "gasLimit" => %{"type" => "string"},
            "gasUsed" => %{"type" => "string"},
            "gasPrice" => %{"type" => "string"},
            "logs" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "properties" => %{
                  "address" => %{"type" => "string"},
                  "data" => %{"type" => "string"},
                  "topics" => %{
                    "type" => "array",
                    "items" => %{"type" => ["string", "null"]}
                  },
                  "index" => %{"type" => "string"}
                }
              }
            },
            "next_page_params" => %{
              "type" => ["object", "null"],
              "properties" => %{
                "action" => %{"type" => "string"},
                "index" => %{"type" => "number"},
                "module" => %{"type" => "string"},
                "txhash" => %{"type" => "string"}
              }
            }
          }
        })

      params = Map.put(@gettxinfo_params, "txhash", to_string(transaction.hash))
      response = conn |> get("/api", params) |> json_response(200)

      assert ExJsonSchema.Validator.valid?(schema, response)
      assert %{"status" => "1", "message" => "OK", "result" => result} = response
      assert result == expected_result
    end
  end

  test "with a txhash with empty revert reason from the archive node", %{conn: conn} do
    block = insert(:block, number: 100, hash: "0x3e51328bccedee581e8ba35190216a61a5d67fd91ca528f3553142c0c7d18391")

    transaction =
      :transaction
      |> insert(
        error: "Reverted",
        status: :error,
        block_hash: block.hash,
        block_number: block.number,
        cumulative_gas_used: 884_322,
        gas_used: 106_025,
        index: 0,
        hash: "0xac2a7dab94d965893199e7ee01649e2d66f0787a4c558b3118c09e80d4df8269"
      )

    insert(:address)

    expect(
      EthereumJSONRPC.Mox,
      :json_rpc,
      fn
        [%{method: "debug_traceTransaction"}], _options ->
          {:ok,
           [
             %{
               id: 0,
               result: %{
                 "error" => "Reverted",
                 "from" => "0x6a17ca3bbf83764791f4a9f2b4dbbaebbc8b3e0d",
                 "gas" => "0x5208",
                 "gasUsed" => "0x5208",
                 "input" => "0x01",
                 "to" => "0x7ed1e469fcb3ee19c0366d829e291451be638e59",
                 "type" => "CALL",
                 "value" => "0x86b3"
               }
             }
           ]}

        [%{method: "trace_replayTransaction"}], _options ->
          {:ok,
           [
             %{
               id: 0,
               result: %{
                 "output" => "0x",
                 "stateDiff" => nil,
                 "trace" => [
                   %{
                     "action" => %{
                       "callType" => "call",
                       "from" => "0x6a17ca3bbf83764791f4a9f2b4dbbaebbc8b3e0d",
                       "gas" => "0x5208",
                       "input" => "0x01",
                       "to" => "0x7ed1e469fcb3ee19c0366d829e291451be638e59",
                       "value" => "0x86b3"
                     },
                     "error" => "Reverted",
                     "result" => %{
                       "gasUsed" => "0x5208",
                       "output" => "0x"
                     },
                     "subtraces" => 0,
                     "traceAddress" => [],
                     "type" => "call"
                   }
                 ],
                 "transactionHash" => "0xdf5574290913659a1ac404ccf2d216c40587f819400a52405b081dda728ac120",
                 "vmTrace" => nil
               }
             }
           ]}

        %{method: "eth_call"}, _options ->
          {:error,
           %{
             code: 3,
             message: "execution reverted"
           }}
      end
    )

    params = %{
      "module" => "transaction",
      "action" => "gettxinfo",
      "txhash" => "#{transaction.hash}"
    }

    init_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, tracer: "call_tracer", debug_trace_timeout: "5s")

    assert response =
             conn
             |> get("/api", params)
             |> json_response(200)

    assert response["result"]["revertReason"] in ["", "0x"]
    assert response["status"] == "1"
    assert response["message"] == "OK"

    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, init_config)
  end

  # Rollup L1 fee fields added by `BlockScoutWeb.API.RPC.RPCView.l1_fee_fields/1` on chain types storing an
  # L1 fee. Factory transactions carry no L1 fee, so these are the renderings for an unknown fee.
  case @chain_type do
    :optimism ->
      defp expected_l1_fee_fields do
        %{"L1FeesPaid" => "0", "L1GasUsed" => "", "L1GasPrice" => "", "L1FeeScalar" => ""}
      end

    :scroll ->
      defp expected_l1_fee_fields, do: %{"L1FeesPaid" => "0"}

    _ ->
      defp expected_l1_fee_fields, do: %{}
  end

  defp resolve_schema(result \\ %{}) do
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
