# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.TransactionControllerTest do
  use BlockScoutWeb.ConnCase

  use Utils.CompileTimeEnvHelper,
    chain_type: [:explorer, :chain_type],
    chain_identity: [:explorer, :chain_identity]

  import Explorer.Chain, only: [hash_to_lower_case_string: 1]
  import Mox

  alias Explorer.Account.{Identity, WatchlistAddress}
  alias Explorer.Chain.{Address, Import, InternalTransaction, Log, Token, TokenTransfer, Transaction, Wei}
  alias Explorer.Chain.Beacon.Deposit, as: BeaconDeposit
  alias Explorer.{Repo, TestHelper}
  alias Explorer.Utility.DeferredImportQueue

  setup do
    Supervisor.terminate_child(Explorer.Supervisor, Explorer.Chain.Cache.Transactions.child_id())
    Supervisor.restart_child(Explorer.Supervisor, Explorer.Chain.Cache.Transactions.child_id())

    :ok
  end

  describe "/transactions" do
    test "empty list", %{conn: conn} do
      request = get(conn, "/api/v2/transactions")

      assert response = json_response(request, 200)
      assert response["items"] == []
      assert response["next_page_params"] == nil
    end

    test "non empty list", %{conn: conn} do
      1
      |> insert_list(:transaction)
      |> with_block()

      request = get(conn, "/api/v2/transactions")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 1
      assert response["next_page_params"] == nil
    end

    test "items_count=10 returns 10 items with next_page_params", %{conn: conn} do
      15
      |> insert_list(:transaction)
      |> with_block()

      request = get(conn, "/api/v2/transactions", %{"items_count" => "10"})
      assert response = json_response(request, 200)

      assert Enum.count(response["items"]) == 10
      assert response["next_page_params"] != nil

      request_2nd_page =
        get(conn, "/api/v2/transactions", Map.merge(response["next_page_params"], %{"items_count" => "10"}))

      assert response_2nd_page = json_response(request_2nd_page, 200)

      assert Enum.count(response_2nd_page["items"]) == 5
      assert response_2nd_page["next_page_params"] == nil
    end

    test "items_count=1 returns 1 item with valid cursor", %{conn: conn} do
      3
      |> insert_list(:transaction)
      |> with_block()

      request = get(conn, "/api/v2/transactions", %{"items_count" => "1"})
      assert response = json_response(request, 200)

      assert Enum.count(response["items"]) == 1
      assert response["next_page_params"] != nil
      refute Map.has_key?(response["next_page_params"], "items_count")
    end

    test "absent items_count returns default 50", %{conn: conn} do
      51
      |> insert_list(:transaction)
      |> with_block()

      request = get(conn, "/api/v2/transactions")
      assert response = json_response(request, 200)

      assert Enum.count(response["items"]) == 50
      assert response["next_page_params"] != nil
    end

    # `token_creation` is reported off `created_contract_address.token`, which is
    # only there while the participant preload keeps loading `:token`.
    test "reports token_creation for a transaction that created a token", %{conn: conn} do
      contract_address = insert(:contract_address)
      insert(:token, contract_address: contract_address)

      :transaction
      |> insert()
      |> with_block()
      |> with_contract_creation(contract_address)

      request = get(conn, "/api/v2/transactions")

      assert %{"items" => [item]} = json_response(request, 200)
      assert "token_creation" in item["transaction_types"]
    end

    test "transactions with next_page_params", %{conn: conn} do
      transactions =
        51
        |> insert_list(:transaction)
        |> with_block()

      request = get(conn, "/api/v2/transactions")
      assert response = json_response(request, 200)

      request_2nd_page = get(conn, "/api/v2/transactions", response["next_page_params"])
      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, transactions)
    end

    test "filter=pending", %{conn: conn} do
      pending_transactions =
        51
        |> insert_list(:transaction)

      _mined_transactions =
        51
        |> insert_list(:transaction)
        |> with_block()

      filter = %{"filter" => "pending"}

      request = get(conn, "/api/v2/transactions", filter)
      assert response = json_response(request, 200)

      request_2nd_page = get(conn, "/api/v2/transactions", Map.merge(response["next_page_params"], filter))
      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, pending_transactions)
    end

    test "filter=validated", %{conn: conn} do
      _pending_transactions =
        51
        |> insert_list(:transaction)

      mined_transactions =
        51
        |> insert_list(:transaction)
        |> with_block()

      filter = %{"filter" => "validated"}

      request = get(conn, "/api/v2/transactions", filter)
      assert response = json_response(request, 200)

      request_2nd_page = get(conn, "/api/v2/transactions", Map.merge(response["next_page_params"], filter))
      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, mined_transactions)
    end
  end

  describe "/transactions/watchlist" do
    test "unauthorized", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/watchlist")

      assert %{"message" => "Unauthorized"} = json_response(request, 401)
    end

    test "empty list", %{conn: conn} do
      51
      |> insert_list(:transaction)
      |> with_block()

      auth = build(:auth)
      insert(:address)
      {:ok, user} = Identity.find_or_create(auth)

      conn = Plug.Test.init_test_session(conn, current_user: user)

      request = get(conn, "/api/v2/transactions/watchlist")
      assert response = json_response(request, 200)

      assert response["items"] == []
      assert response["next_page_params"] == nil
    end

    test "watchlist transactions can paginate", %{conn: conn} do
      auth = build(:auth)
      {:ok, user} = Identity.find_or_create(auth)

      conn = Plug.Test.init_test_session(conn, current_user: user)

      address_1 = insert(:address)

      watchlist_address_1 =
        Repo.account_repo().insert!(%WatchlistAddress{
          name: "wallet_1",
          watchlist_id: user.watchlist_id,
          address_hash: address_1.hash,
          address_hash_hash: hash_to_lower_case_string(address_1.hash),
          watch_coin_input: true,
          watch_coin_output: true,
          watch_erc_20_input: true,
          watch_erc_20_output: true,
          watch_erc_721_input: true,
          watch_erc_721_output: true,
          watch_erc_1155_input: true,
          watch_erc_1155_output: true,
          notify_email: true
        })

      address_2 = insert(:address)

      watchlist_address_2 =
        Repo.account_repo().insert!(%WatchlistAddress{
          name: "wallet_2",
          watchlist_id: user.watchlist_id,
          address_hash: address_2.hash,
          address_hash_hash: hash_to_lower_case_string(address_2.hash),
          watch_coin_input: true,
          watch_coin_output: true,
          watch_erc_20_input: true,
          watch_erc_20_output: true,
          watch_erc_721_input: true,
          watch_erc_721_output: true,
          watch_erc_1155_input: true,
          watch_erc_1155_output: true,
          notify_email: true
        })

      51
      |> insert_list(:transaction)

      51
      |> insert_list(:transaction)
      |> with_block()

      transactions_1 =
        25
        |> insert_list(:transaction, from_address: address_1)
        |> with_block()

      transactions_2 =
        1
        |> insert_list(:transaction, from_address: address_2, to_address: address_1)
        |> with_block()

      transactions_3 =
        25
        |> insert_list(:transaction, from_address: address_2)
        |> with_block()

      request = get(conn, "/api/v2/transactions/watchlist")
      assert response = json_response(request, 200)

      request_2nd_page = get(conn, "/api/v2/transactions/watchlist", response["next_page_params"])
      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, transactions_1 ++ transactions_2 ++ transactions_3, %{
        address_1.hash => watchlist_address_1.name,
        address_2.hash => watchlist_address_2.name
      })
    end
  end

  describe "/transactions/{transaction_hash}" do
    test "returns authorization list for EIP-7702 (type 4) transaction", %{conn: conn} do
      transaction =
        :transaction
        |> insert(type: 4)
        |> with_block()

      authorization = insert(:signed_authorization, transaction: transaction, index: 0)

      request = get(conn, "/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert [%{"address_hash" => address_hash, "authority" => authority, "nonce" => "0"}] =
               response["authorization_list"]

      assert address_hash == Address.checksum(authorization.address)
      assert authority == Address.checksum(authorization.authority)
      assert "set_code_transaction" in response["transaction_types"]
    end

    test "returns empty authorization list for pending EIP-7702 (type 4) transaction that has authorizations in the DB",
         %{conn: conn} do
      # A transaction that became pending after a reorg keeps the rows that the
      # import of the lost block wrote.
      transaction = insert(:transaction, type: 4)
      insert(:signed_authorization, transaction: transaction, index: 0, status: :ok)

      request = get(conn, "/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert response["authorization_list"] == []
      assert "set_code_transaction" in response["transaction_types"]
    end

    test "returns empty authorization list for non-EIP-7702 transaction", %{conn: conn} do
      transaction =
        :transaction
        |> insert(type: 2)
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert response["authorization_list"] == []
    end

    test "token transfers carry the ERC-8056 multiplier as of the transaction, not the current one", %{conn: conn} do
      # the token transfers previewed inside a transaction are loaded without
      # their block, which must not leave the multiplier unresolved
      transaction = insert_erc_8056_transfer_before_split()

      request = get(conn, "/api/v2/transactions/#{transaction.hash}")

      assert %{"token_transfers" => [%{"total" => total}]} = json_response(request, 200)
      assert total["ui_multiplier"] == "1000000000000000000"
    end

    test "get token-transfers with ok reputation", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      request = conn |> put_req_cookie("show_scam_tokens", "true") |> get("/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert List.first(response["token_transfers"])["token"]["reputation"] == "ok"

      assert response == conn |> get("/api/v2/transactions/#{transaction.hash}") |> json_response(200)
    end

    test "get smart-contract with scam reputation", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      insert(:scam_badge_to_address, address_hash: token.contract_address_hash)

      request = conn |> put_req_cookie("show_scam_tokens", "true") |> get("/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert List.first(response["token_transfers"])["token"]["reputation"] == "scam"

      request = conn |> get("/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert response["token_transfers"] == []
    end

    test "get token-transfers with ok reputation with hide_scam_addresses=false", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, false)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      request = conn |> get("/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert List.first(response["token_transfers"])["token"]["reputation"] == "ok"
    end

    test "get token-transfers with scam reputation with hide_scam_addresses=false", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, false)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      insert(:scam_badge_to_address, address_hash: token.contract_address_hash)

      request = conn |> get("/api/v2/transactions/#{transaction.hash}")
      response = json_response(request, 200)

      assert List.first(response["token_transfers"])["token"]["reputation"] == "ok"
    end

    test "return 404 on non existing transaction", %{conn: conn} do
      transaction = build(:transaction)
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "return 422 on invalid transaction hash", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/0x")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{64})$/",
                   "source" => %{"pointer" => "/transaction_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "return existing transaction", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      request = get(conn, "/api/v2/transactions/" <> to_string(transaction.hash))

      assert response = json_response(request, 200)
      compare_item(transaction, response)
    end

    test "includes is_pending_update field in response", %{conn: conn} do
      block_refetch_needed = insert(:block, refetch_needed: true)
      block_no_refetch = insert(:block, refetch_needed: false)

      transaction_refetch_needed =
        :transaction
        |> insert()
        |> with_block(block_refetch_needed)

      transaction_no_refetch =
        :transaction
        |> insert()
        |> with_block(block_no_refetch)

      request_1 = get(conn, "/api/v2/transactions/" <> to_string(transaction_refetch_needed.hash))
      assert response_1 = json_response(request_1, 200)
      assert response_1["is_pending_update"] == true

      request_2 = get(conn, "/api/v2/transactions/" <> to_string(transaction_no_refetch.hash))
      assert response_2 = json_response(request_2, 200)
      assert response_2["is_pending_update"] == false
    end

    test "includes is_pending_update field in transaction lists", %{conn: conn} do
      block_refetch_needed = insert(:block, refetch_needed: true)
      block_no_refetch = insert(:block, refetch_needed: false)

      transaction_refetch_needed =
        :transaction
        |> insert()
        |> with_block(block_refetch_needed)

      transaction_no_refetch =
        :transaction
        |> insert()
        |> with_block(block_no_refetch)

      request = get(conn, "/api/v2/transactions")
      assert response = json_response(request, 200)

      # Find the transactions in the response
      refetch_tx_response =
        Enum.find(response["items"], fn item -> item["hash"] == to_string(transaction_refetch_needed.hash) end)

      no_refetch_tx_response =
        Enum.find(response["items"], fn item -> item["hash"] == to_string(transaction_no_refetch.hash) end)

      assert refetch_tx_response["is_pending_update"] == true
      assert no_refetch_tx_response["is_pending_update"] == false
    end

    test "batch 1155 flattened", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      request = get(conn, "/api/v2/transactions/" <> to_string(transaction.hash))

      assert response = json_response(request, 200)
      compare_item(transaction, response)

      assert Enum.count(response["token_transfers"]) == 10
    end

    test "single 1155 flattened", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      tt =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: [1],
          token_type: "ERC-1155",
          amounts: [2],
          amount: nil
        )

      request = get(conn, "/api/v2/transactions/" <> to_string(transaction.hash))

      assert response = json_response(request, 200)
      compare_item(transaction, response)

      assert Enum.count(response["token_transfers"]) == 1
      assert is_map(Enum.at(response["token_transfers"], 0)["total"])
      assert compare_item(%{tt | amount: 2}, Enum.at(response["token_transfers"], 0))
    end

    test "return transaction with input starting with 0x", %{conn: conn} do
      contract =
        insert(:smart_contract,
          contract_code_md5: "123",
          abi: [
            %{
              "constant" => false,
              "inputs" => [%{"name" => "", "type" => "bytes"}],
              "name" => "set",
              "outputs" => [],
              "payable" => false,
              "stateMutability" => "nonpayable",
              "type" => "function"
            }
          ]
        )
        |> Repo.preload(:address)

      input_data =
        "set(bytes)"
        |> ABI.encode([
          <<48, 120, 253, 69, 39, 88, 49, 136, 89, 142, 21, 123, 116, 129, 248, 32, 77, 29, 224, 121, 49, 137, 216, 8,
            212, 195, 239, 11, 174, 75, 56, 126>>
        ])
        |> Base.encode16(case: :lower)

      transaction =
        :transaction
        |> insert(to_address: contract.address, input: "0x" <> input_data)
        |> Repo.preload(to_address: :smart_contract)

      request = get(conn, "/api/v2/transactions/" <> to_string(transaction.hash))

      decoded = json_response(request, 200)["decoded_input"]
      assert decoded["abi"] == hd(contract.abi)
      assert decoded["method_call"] == "set(bytes arg0)"
    end

    test "returns the original custom error ABI and raw revert data", %{conn: conn} do
      abi = %{
        "name" => "InsufficientBalance",
        "type" => "error",
        "inputs" => [%{"name" => "balance", "type" => "uint256"}]
      }

      encoded = ABI.encode("InsufficientBalance(uint256)", [7])
      insert(:contract_method, identifier: binary_part(encoded, 0, 4), abi: abi, type: "error")
      raw = "0x" <> Base.encode16(encoded, case: :lower)

      transaction =
        :transaction
        |> insert(to_address: nil, revert_reason: raw)
        |> with_block(insert(:block), status: :error, error: "execution reverted")

      request = get(conn, "/api/v2/transactions/#{transaction.hash}")

      reason = json_response(request, 200)["revert_reason"]
      assert %{"abi" => ^abi, "raw_data" => ^raw, "method_call" => "InsufficientBalance(uint256 balance)"} = reason
      refute Map.has_key?(reason, "raw")
    end

    test "returns null ABI when only a function signature matches the revert data", %{conn: conn} do
      insert(:contract_method)
      raw = "0x" <> Base.encode16(ABI.encode("set(uint256)", [3]), case: :lower)

      transaction =
        :transaction
        |> insert(to_address: nil, revert_reason: raw)
        |> with_block(insert(:block), status: :error, error: "execution reverted")

      request = get(conn, "/api/v2/transactions/#{transaction.hash}")

      reason = json_response(request, 200)["revert_reason"]
      assert %{"abi" => nil, "raw_data" => ^raw, "method_call" => "set(uint256 x)"} = reason
      refute Map.has_key?(reason, "raw")
    end

    test "keeps undecodable revert reasons raw", %{conn: conn} do
      transaction =
        :transaction
        |> insert(revert_reason: "denied")
        |> with_block(insert(:block), status: :error, error: "execution reverted")

      request = get(conn, "/api/v2/transactions/#{transaction.hash}")
      assert json_response(request, 200)["revert_reason"] == %{"raw" => "denied"}
    end

    if @chain_type == :suave do
      alias Explorer.Utility.LogFirstTopic

      test "returns the ABI for the wrapped input", %{conn: conn} do
        method = insert(:contract_method)
        input = "0x" <> Base.encode16(ABI.encode("set(uint256)", [3]), case: :lower)
        {_bid_contract, transaction} = insert_suave_bid_transaction(input)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")
        assert json_response(request, 200)["wrapped"]["decoded_input"]["abi"] == method.abi
      end

      test "renders peeker starting with 0x", %{conn: conn} do
        {bid_contract, transaction} = insert_suave_bid_transaction()

        insert(:log,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          address: bid_contract,
          first_topic: "0x83481d5b04dea534715acad673a8177a46fc93882760f36bdc16ccac439d504e",
          data:
            "0x11111111111111111111111111111111000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000006000000000000000000000000000000000000000000000000000000000000000010000000000000000000000003078505152535455565758595a5b5c5d5e5f6061"
        )

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")

        assert %{"allowed_peekers" => ["0x3078505152535455565758595a5b5C5D5E5f6061"]} = json_response(request, 200)
      end

      test "renders peekers of a bid event stored in the optimized format", %{conn: conn} do
        {bid_contract, transaction} = insert_suave_bid_transaction()

        # `address_hash`, `first_topic` and `data` are kept only in `address_id`,
        # `first_topic_id` and `compressed_data` since v12
        insert(:log,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          address: bid_contract,
          address_hash: nil,
          first_topic: nil,
          first_topic_id:
            LogFirstTopic.find_or_create("0x83481d5b04dea534715acad673a8177a46fc93882760f36bdc16ccac439d504e").id,
          data: nil,
          compressed_data:
            "0x11111111111111111111111111111111000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000000000000006000000000000000000000000000000000000000000000000000000000000000010000000000000000000000003078505152535455565758595a5b5c5d5e5f6061"
        )

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")

        assert %{"allowed_peekers" => ["0x3078505152535455565758595a5b5C5D5E5f6061"]} = json_response(request, 200)
      end
    end
  end

  describe "/transactions/{transaction_hash}/internal-transactions" do
    test "return 404 on non existing transaction", %{conn: conn} do
      transaction = build(:transaction)
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "return 422 on invalid transaction hash", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/0x/internal-transactions")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{64})$/",
                   "source" => %{"pointer" => "/transaction_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "return empty list", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")

      assert response = json_response(request, 200)
      assert response["items"] == []
      assert response["next_page_params"] == nil
    end

    test "return relevant internal transaction", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:internal_transaction,
        transaction: transaction,
        index: 0,
        block_number: transaction.block_number,
        transaction_index: transaction.index
      )

      internal_transaction =
        insert(:internal_transaction,
          transaction: transaction,
          index: 1,
          block_number: transaction.block_number,
          transaction_index: transaction.index
        )
        |> InternalTransaction.preload_addresses()

      transaction_1 =
        :transaction
        |> insert()
        |> with_block()

      0..5
      |> Enum.map(fn index ->
        insert(:internal_transaction,
          transaction: transaction_1,
          index: index,
          block_number: transaction_1.block_number,
          transaction_index: transaction_1.index
        )
      end)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 1
      assert response["next_page_params"] == nil
      compare_item(internal_transaction, Enum.at(response["items"], 0))
    end

    # `EthereumJSONRPC.RSK` and `EthereumJSONRPC.Filecoin` variants trace whole blocks instead of transactions
    if Application.compile_env(:explorer, :chain_type) not in [:rsk, :filecoin] do
      test "returns internal transactions fetched from the node when their storage is disabled", %{conn: conn} do
        put_internal_transactions_storage_disabled(false)

        transaction =
          :transaction
          |> insert()
          |> with_block()

        expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, params: _}], _ ->
          {:ok,
           [
             %{
               id: id,
               result: %{
                 "type" => "CALL",
                 "from" => "0x117b358218da5a4f647072ddb50ded038ed63d17",
                 "to" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
                 "value" => "0x0",
                 "gas" => "0x106f5",
                 "gasUsed" => "0x106f5",
                 "input" => "0x",
                 "output" => "0x",
                 "calls" => [
                   %{
                     "type" => "CALL",
                     "from" => "0x205a6b72ce16736c9d87172568a9c0cb9304de0d",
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

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")

        assert %{
                 "items" => [
                   %{
                     "index" => 1,
                     "value" => "1",
                     "to" => %{"hash" => "0x4200000000000000000000000000000000000015"}
                   }
                 ],
                 "next_page_params" => nil
               } = json_response(request, 200)
      end
    end

    test "return list with next_page_params", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:internal_transaction,
        transaction: transaction,
        index: 0,
        block_number: transaction.block_number,
        transaction_index: transaction.index
      )

      internal_transactions =
        51..1//-1
        |> Enum.map(fn index ->
          insert(:internal_transaction,
            transaction: transaction,
            index: index,
            block_number: transaction.block_number,
            transaction_index: transaction.index
          )
        end)
        |> InternalTransaction.preload_addresses()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, internal_transactions)
    end

    test "returns pending status when transaction block is pending", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:pending_block_operation, block_hash: transaction.block_hash, block_number: transaction.block_number)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")

      assert response = json_response(request, 200)
      assert response["items"] == []
      assert response["next_page_params"] == nil
      assert response["meta"]["status"] == 2

      assert response["meta"]["message"] ==
               "Some internal transactions within this block range have not yet been processed"
    end

    test "returns pending status when transaction is in pending_transaction_operations", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:pending_transaction_operation, transaction_hash: transaction.hash)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")

      assert response = json_response(request, 200)
      assert response["items"] == []
      assert response["next_page_params"] == nil
      assert response["meta"]["status"] == 2

      assert response["meta"]["message"] ==
               "Some internal transactions within this block range have not yet been processed"
    end

    test "include_zero_value=false excludes zero-value call internal transactions", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:internal_transaction,
        transaction: transaction,
        index: 0,
        block_number: transaction.block_number,
        transaction_index: transaction.index
      )

      insert(:internal_transaction,
        transaction: transaction,
        index: 1,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        type: :call,
        value: Decimal.new(0)
      )

      insert(:internal_transaction,
        transaction: transaction,
        index: 2,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        type: :call,
        value: Decimal.new(1)
      )

      request =
        get(
          conn,
          "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions",
          %{"include_zero_value" => "false"}
        )

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 1
      assert List.first(response["items"])["index"] == 2

      request_default = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/internal-transactions")
      assert response_default = json_response(request_default, 200)
      assert Enum.count(response_default["items"]) == 2
    end
  end

  describe "/transactions/{transaction_hash}/logs" do
    test "return 404 on non existing transaction", %{conn: conn} do
      transaction = build(:transaction)
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/logs")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "return 422 on invalid transaction hash", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/0x/logs")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{64})$/",
                   "source" => %{"pointer" => "/transaction_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "return empty list", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/logs")

      assert response = json_response(request, 200)
      assert response["items"] == []
      assert response["next_page_params"] == nil
      assert response["meta"] == %{"status" => 1, "message" => nil}
    end

    test "reports not processed logs when the block of the transaction has deferred logs", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      # left from a block that lost consensus at this height
      insert(:log, transaction: transaction, block: transaction.block, block_number: transaction.block_number)

      DeferredImportQueue.enqueue(Repo, :logs, [transaction.block_number], Import.timestamps())

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/logs")

      assert response = json_response(request, 200)
      assert response["items"] == []

      assert response["meta"] == %{
               "status" => 2,
               "message" => "Some logs within this block range have not yet been processed"
             }
    end

    test "return relevant log", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      log =
        insert(:log,
          transaction: transaction,
          index: 1,
          block: transaction.block,
          block_number: transaction.block_number
        )

      transaction_1 =
        :transaction
        |> insert()
        |> with_block()

      0..5
      |> Enum.map(fn index ->
        insert(:log,
          transaction: transaction_1,
          index: index,
          block: transaction_1.block,
          block_number: transaction_1.block_number
        )
      end)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/logs")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 1
      assert response["next_page_params"] == nil
      compare_item(log, Enum.at(response["items"], 0))
    end

    test "return list with next_page_params", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      logs =
        50..0//-1
        |> Enum.map(fn index ->
          insert(:log,
            transaction: transaction,
            index: index,
            block: transaction.block,
            block_number: transaction.block_number
          )
        end)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/logs")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/logs", response["next_page_params"])

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, logs)
    end

    test "includes called method ABI and arguments", %{conn: conn} do
      event_abi = %{
        "name" => "Set",
        "type" => "event",
        "inputs" => [%{"name" => "x", "type" => "uint256", "indexed" => false, "internalType" => "uint256"}],
        "anonymous" => false
      }

      contract_address = insert(:contract_address)
      insert(:smart_contract, address_hash: contract_address.hash, abi: [event_abi])

      topic1_bytes = ExKeccak.hash_256("Set(uint256)")
      topic1 = "0x" <> Base.encode16(topic1_bytes, case: :lower)

      log_data = "0x0000000000000000000000000000000000000000000000000000000000000032"

      transaction = :transaction |> insert() |> with_block()

      insert(:log,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        address: contract_address,
        first_topic: TestHelper.topic(topic1),
        data: log_data
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/logs")

      assert response = json_response(request, 200)
      assert [log_from_api] = response["items"]

      assert log_from_api["decoded"]["abi"]["name"] == "Set"
      assert log_from_api["decoded"]["abi"]["type"] == "event"

      assert log_from_api["decoded"]["abi"]["inputs"] == [
               %{"indexed" => false, "internalType" => "uint256", "name" => "x", "type" => "uint256"}
             ]

      refute Map.has_key?(log_from_api["decoded"], "called_method")
    end
  end

  describe "/transactions/{transaction_hash}/token-transfers" do
    test "total carries the ERC-8056 multiplier as of the transfer, not the current one", %{conn: conn} do
      # the token doubled on 2026-06-01 and the transfer predates that; the
      # transfers of a transaction are loaded without their block, which must
      # not leave the multiplier unresolved
      transaction = insert_erc_8056_transfer_before_split()

      request = get(conn, "/api/v2/transactions/#{transaction.hash}/token-transfers")

      assert %{"items" => [%{"total" => total}]} = json_response(request, 200)
      assert total["ui_multiplier"] == "1000000000000000000"
    end

    test "get token-transfers with ok reputation", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      request =
        conn
        |> put_req_cookie("show_scam_tokens", "true")
        |> get("/api/v2/transactions/#{transaction.hash}/token-transfers")

      response = json_response(request, 200)

      assert List.first(response["items"])["token"]["reputation"] == "ok"

      assert response == conn |> get("/api/v2/transactions/#{transaction.hash}/token-transfers") |> json_response(200)
    end

    test "get smart-contract with scam reputation", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      insert(:scam_badge_to_address, address_hash: token.contract_address_hash)

      request =
        conn
        |> put_req_cookie("show_scam_tokens", "true")
        |> get("/api/v2/transactions/#{transaction.hash}/token-transfers")

      response = json_response(request, 200)

      assert List.first(response["items"])["token"]["reputation"] == "scam"

      request = conn |> get("/api/v2/transactions/#{transaction.hash}/token-transfers")
      response = json_response(request, 200)

      assert response["items"] == []
    end

    test "get token-transfers with ok reputation with hide_scam_addresses=false", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, false)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      request = conn |> get("/api/v2/transactions/#{transaction.hash}/token-transfers")
      response = json_response(request, 200)

      assert List.first(response["items"])["token"]["reputation"] == "ok"
    end

    test "get token-transfers with scam reputation with hide_scam_addresses=false", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, false)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_ids: Enum.map(0..50, fn x -> x end),
        token_type: "ERC-1155",
        amounts: Enum.map(0..50, fn x -> x end)
      )

      insert(:scam_badge_to_address, address_hash: token.contract_address_hash)

      request = conn |> get("/api/v2/transactions/#{transaction.hash}/token-transfers")
      response = json_response(request, 200)

      assert List.first(response["items"])["token"]["reputation"] == "ok"
    end

    test "return 404 on non existing transaction", %{conn: conn} do
      transaction = build(:transaction)
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "return 422 on invalid transaction hash", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/0x/token-transfers")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{64})$/",
                   "source" => %{"pointer" => "/transaction_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "return empty list", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")

      assert response = json_response(request, 200)
      assert response["items"] == []
      assert response["next_page_params"] == nil
    end

    test "return relevant token transfer", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_transfer =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        )

      transaction_1 =
        :transaction
        |> insert()
        |> with_block()

      insert_list(6, :token_transfer,
        transaction: transaction_1,
        block: transaction_1.block,
        block_number: transaction_1.block_number
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 1
      assert response["next_page_params"] == nil
      compare_item(token_transfer, Enum.at(response["items"], 0))
    end

    test "return list with next_page_params", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_transfers =
        insert_list(51, :token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number
        )
        |> Enum.reverse()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", response["next_page_params"])

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end

    test "check filters", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      erc_1155_token = insert(:token, type: "ERC-1155")

      erc_1155_tt =
        for x <- 0..50 do
          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: erc_1155_token.contract_address,
            token_ids: [x],
            token_type: "ERC-1155"
          )
        end
        |> Enum.reverse()

      erc_721_token = insert(:token, type: "ERC-721")

      erc_721_tt =
        for x <- 0..50 do
          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: erc_721_token.contract_address,
            token_ids: [x],
            token_type: "ERC-721"
          )
        end
        |> Enum.reverse()

      erc_20_token = insert(:token, type: "ERC-20")

      erc_20_tt =
        for _ <- 0..50 do
          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: erc_20_token.contract_address,
            token_type: "ERC-20"
          )
        end
        |> Enum.reverse()

      # -- ERC-20 --
      filter = %{"type" => "ERC-20"}
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", filter)
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers",
          Map.merge(response["next_page_params"], filter)
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, erc_20_tt)
      # -- ------ --

      # -- ERC-721 --
      filter = %{"type" => "ERC-721"}
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", filter)
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers",
          Map.merge(response["next_page_params"], filter)
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, erc_721_tt)
      # -- ------ --

      # -- ERC-1155 --
      filter = %{"type" => "ERC-1155"}
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", filter)
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers",
          Map.merge(response["next_page_params"], filter)
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, erc_1155_tt)
      # -- ------ --

      # two filters simultaneously
      filter = %{"type" => "ERC-1155,ERC-20,ERC-7984"}
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", filter)
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers",
          Map.merge(response["next_page_params"], filter)
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      # Note: filter now includes ERC-7984, but we didn't create any ERC-7984 transfers in this test
      # So the pagination behavior remains the same as before
      assert Enum.count(response["items"]) == 50
      assert response["next_page_params"] != nil
      compare_item(Enum.at(erc_1155_tt, 50), Enum.at(response["items"], 0))
      compare_item(Enum.at(erc_1155_tt, 1), Enum.at(response["items"], 49))

      assert Enum.count(response_2nd_page["items"]) == 50
      assert response_2nd_page["next_page_params"] != nil
      compare_item(Enum.at(erc_1155_tt, 0), Enum.at(response_2nd_page["items"], 0))
      compare_item(Enum.at(erc_20_tt, 50), Enum.at(response_2nd_page["items"], 1))
      compare_item(Enum.at(erc_20_tt, 2), Enum.at(response_2nd_page["items"], 49))

      request_3rd_page =
        get(
          conn,
          "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers",
          Map.merge(response_2nd_page["next_page_params"], filter)
        )

      assert response_3rd_page = json_response(request_3rd_page, 200)
      assert Enum.count(response_3rd_page["items"]) == 2
      assert response_3rd_page["next_page_params"] == nil
      compare_item(Enum.at(erc_20_tt, 1), Enum.at(response_3rd_page["items"], 0))
      compare_item(Enum.at(erc_20_tt, 0), Enum.at(response_3rd_page["items"], 1))
    end

    test "check that same token_ids within batch squashes", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      id = 0

      insert(:token_instance, token_id: id, token_contract_address_hash: token.contract_address_hash)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      tt =
        for _ <- 0..50 do
          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: token.contract_address,
            token_ids: Enum.map(0..50, fn _x -> id end),
            token_type: "ERC-1155",
            amounts: Enum.map(0..50, fn x -> x end)
          )
        end

      token_transfers =
        for i <- tt do
          %{i | token_ids: [id], amount: Decimal.new(1275)}
        end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", response["next_page_params"])

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, Enum.reverse(token_transfers))
    end

    test "check that pagination works for 721 tokens", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      token_transfers =
        for i <- 0..50 do
          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: token.contract_address,
            token_ids: [i],
            token_type: "ERC-721"
          )
        end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", response["next_page_params"])

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, Enum.reverse(token_transfers))
    end

    test "check that pagination works fine with 1155 batches #1 (large batch)", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      tt =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(0..50, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(0..50, fn x -> x end)
        )

      token_transfers =
        for i <- 0..50 do
          %{tt | token_ids: [i], amount: i}
        end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", response["next_page_params"])

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end

    test "check that pagination works fine with 1155 batches #2 some batches on the first page and one on the second",
         %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      transaction =
        :transaction
        |> insert()
        |> with_block()

      tt_1 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(0..24, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(0..24, fn x -> x end)
        )

      token_transfers_1 =
        for i <- 0..24 do
          %{tt_1 | token_ids: [i], amount: i}
        end

      tt_2 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(25..49, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(25..49, fn x -> x end)
        )

      token_transfers_2 =
        for i <- 25..49 do
          %{tt_2 | token_ids: [i], amount: i}
        end

      tt_3 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: [50],
          token_type: "ERC-1155",
          amounts: [50]
        )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", response["next_page_params"])

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, [tt_3] ++ token_transfers_2 ++ token_transfers_1)
    end

    test "check that pagination works fine with 1155 batches #3", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

      tt_1 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(0..24, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(0..24, fn x -> x end)
        )

      token_transfers_1 =
        for i <- 0..24 do
          %{tt_1 | token_ids: [i], amount: i}
        end

      tt_2 =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(25..50, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(25..50, fn x -> x end)
        )

      token_transfers_2 =
        for i <- 25..50 do
          %{tt_2 | token_ids: [i], amount: i}
        end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/token-transfers", response["next_page_params"])

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers_2 ++ token_transfers_1)
    end
  end

  describe "/transactions/{transaction_hash}/fhe-operations" do
    test "return 404 on non existing transaction", %{conn: conn} do
      transaction = build(:transaction)
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/fhe-operations")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "return 422 on invalid transaction hash", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/0x/fhe-operations")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{64})$/",
                   "source" => %{"pointer" => "/transaction_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "return empty list when no FHE operations", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/fhe-operations")

      assert response = json_response(request, 200)
      assert response["items"] == []
      assert response["total_hcu"] == 0
      assert response["max_depth_hcu"] == 0
      assert response["operation_count"] == 0
    end

    test "return FHE operations for transaction", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      caller = insert(:address)

      fhe_operation_1 =
        insert(:fhe_operation,
          transaction_hash: transaction.hash,
          log_index: 1,
          block_hash: transaction.block.hash,
          block_number: transaction.block_number,
          caller: caller.hash,
          hcu_cost: 100,
          hcu_depth: 1
        )

      fhe_operation_2 =
        insert(:fhe_operation,
          transaction_hash: transaction.hash,
          log_index: 2,
          block_hash: transaction.block.hash,
          block_number: transaction.block_number,
          caller: caller.hash,
          hcu_cost: 200,
          hcu_depth: 2
        )

      # Create another transaction with FHE operations to ensure filtering works
      transaction_2 =
        :transaction
        |> insert()
        |> with_block()

      insert(:fhe_operation,
        transaction_hash: transaction_2.hash,
        log_index: 1,
        block_hash: transaction_2.block.hash,
        block_number: transaction_2.block_number
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/fhe-operations")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 2
      assert response["total_hcu"] == 300
      assert response["max_depth_hcu"] == 2
      assert response["operation_count"] == 2

      # Check first operation
      operation_1 = Enum.at(response["items"], 0)
      assert operation_1["log_index"] == fhe_operation_1.log_index
      assert operation_1["operation"] == fhe_operation_1.operation
      assert operation_1["type"] == fhe_operation_1.operation_type
      assert operation_1["fhe_type"] == fhe_operation_1.fhe_type
      assert operation_1["is_scalar"] == fhe_operation_1.is_scalar
      assert operation_1["hcu_cost"] == fhe_operation_1.hcu_cost
      assert operation_1["hcu_depth"] == fhe_operation_1.hcu_depth
      assert operation_1["block_number"] == fhe_operation_1.block_number
      assert operation_1["caller"] != nil
      assert operation_1["caller"]["hash"] == Address.checksum(caller.hash)
      assert operation_1["result"] == "0x" <> Base.encode16(fhe_operation_1.result_handle, case: :lower)
      assert operation_1["inputs"] == fhe_operation_1.input_handles

      # Check second operation
      operation_2 = Enum.at(response["items"], 1)
      assert operation_2["log_index"] == fhe_operation_2.log_index
      assert operation_2["hcu_cost"] == fhe_operation_2.hcu_cost
      assert operation_2["hcu_depth"] == fhe_operation_2.hcu_depth
    end

    test "return FHE operations without caller", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      fhe_operation =
        insert(:fhe_operation,
          transaction_hash: transaction.hash,
          log_index: 1,
          block_hash: transaction.block.hash,
          block_number: transaction.block_number,
          caller: nil
        )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/fhe-operations")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 1

      operation = Enum.at(response["items"], 0)
      assert operation["caller"] == nil
      assert operation["log_index"] == fhe_operation.log_index
    end

    test "return FHE operations ordered by log_index", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      # Insert operations in non-sequential order
      fhe_operation_3 =
        insert(:fhe_operation,
          transaction_hash: transaction.hash,
          log_index: 3,
          block_hash: transaction.block.hash,
          block_number: transaction.block_number
        )

      fhe_operation_1 =
        insert(:fhe_operation,
          transaction_hash: transaction.hash,
          log_index: 1,
          block_hash: transaction.block.hash,
          block_number: transaction.block_number
        )

      fhe_operation_2 =
        insert(:fhe_operation,
          transaction_hash: transaction.hash,
          log_index: 2,
          block_hash: transaction.block.hash,
          block_number: transaction.block_number
        )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/fhe-operations")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 3

      # Verify ordering
      assert Enum.at(response["items"], 0)["log_index"] == fhe_operation_1.log_index
      assert Enum.at(response["items"], 1)["log_index"] == fhe_operation_2.log_index
      assert Enum.at(response["items"], 2)["log_index"] == fhe_operation_3.log_index
    end
  end

  describe "/transactions/{transaction_hash}/state-changes" do
    test "return 404 on non existing transaction", %{conn: conn} do
      transaction = build(:transaction)
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "return 422 on invalid transaction hash", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/0x/state-changes")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{64})$/",
                   "source" => %{"pointer" => "/transaction_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "accepts pagination params", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      request =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes?state_changes_count=50")

      assert %{} = json_response(request, 200)
    end

    test "return existing transaction", %{conn: conn} do
      block_before = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      insert(:address_coin_balance,
        address: transaction.from_address,
        address_hash: transaction.from_address_hash,
        block_number: block_before.number
      )

      insert(:address_coin_balance,
        address: transaction.to_address,
        address_hash: transaction.to_address_hash,
        block_number: block_before.number
      )

      insert(:address_coin_balance,
        address: transaction.block.miner,
        address_hash: transaction.block.miner_hash,
        block_number: block_before.number
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 3
    end

    test "does not include internal transaction with index 0", %{conn: conn} do
      block_before = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      internal_transaction_from = insert(:address)
      internal_transaction_to = insert(:address)

      insert(:internal_transaction,
        transaction: transaction,
        index: 0,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        value: %Wei{value: Decimal.new(7)},
        from_address_hash: internal_transaction_from.hash,
        from_address: internal_transaction_from,
        to_address_hash: internal_transaction_to.hash,
        to_address: internal_transaction_to
      )

      insert(:address_coin_balance,
        address: transaction.from_address,
        address_hash: transaction.from_address_hash,
        block_number: block_before.number
      )

      insert(:address_coin_balance,
        address: transaction.to_address,
        address_hash: transaction.to_address_hash,
        block_number: block_before.number
      )

      insert(:address_coin_balance,
        address: transaction.block.miner,
        address_hash: transaction.block.miner_hash,
        block_number: block_before.number
      )

      insert(:address_coin_balance,
        address: internal_transaction_from,
        address_hash: internal_transaction_from.hash,
        block_number: block_before.number
      )

      insert(:address_coin_balance,
        address: internal_transaction_to,
        address_hash: internal_transaction_to.hash,
        block_number: block_before.number
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 3
    end

    test "return entries from internal transaction", %{conn: conn} do
      block_before = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      internal_transaction_from = insert(:address)
      internal_transaction_to = insert(:address)

      internal_transaction_from_delegatecall = insert(:address)
      internal_transaction_to_delegatecall = insert(:address)

      insert(:internal_transaction,
        call_type: :call,
        transaction: transaction,
        index: 0,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        value: %Wei{value: Decimal.new(7)},
        from_address_hash: internal_transaction_from.hash,
        from_address: internal_transaction_from,
        to_address_hash: internal_transaction_to.hash,
        to_address: internal_transaction_to
      )

      # must be ignored, hence we expect only 5 state changes
      insert(:internal_transaction,
        call_type: :delegatecall,
        transaction: transaction,
        index: 1,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        value: %Wei{value: Decimal.new(7)},
        from_address_hash: internal_transaction_from_delegatecall.hash,
        from_address: internal_transaction_from_delegatecall,
        to_address_hash: internal_transaction_to_delegatecall.hash,
        to_address: internal_transaction_to_delegatecall
      )

      insert(:internal_transaction,
        call_type: :call,
        transaction: transaction,
        index: 2,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        value: %Wei{value: Decimal.new(7)},
        from_address_hash: internal_transaction_from.hash,
        from_address: internal_transaction_from,
        to_address_hash: internal_transaction_to.hash,
        to_address: internal_transaction_to
      )

      insert(:address_coin_balance,
        address: transaction.from_address,
        address_hash: transaction.from_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.to_address,
        address_hash: transaction.to_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.block.miner,
        address_hash: transaction.block.miner_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: internal_transaction_from,
        address_hash: internal_transaction_from.hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: internal_transaction_to,
        address_hash: internal_transaction_to.hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 5
    end

    test "return state changes with token transfers and verify token is correctly loaded", %{conn: conn} do
      block_before = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      token = insert(:token, type: "ERC-20", symbol: "TEST", name: "Test Token")
      from_address = insert(:address)
      to_address = insert(:address)

      # Create token transfer
      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_contract_address_hash: token.contract_address_hash,
        from_address: from_address,
        from_address_hash: from_address.hash,
        to_address: to_address,
        to_address_hash: to_address.hash,
        amount: Decimal.new(100),
        token: token,
        token_ids: nil
      )

      # Set up coin balances for transaction participants
      insert(:address_coin_balance,
        address: transaction.from_address,
        address_hash: transaction.from_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.to_address,
        address_hash: transaction.to_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.block.miner,
        address_hash: transaction.block.miner_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      # Set up token balances
      insert(:address_current_token_balance,
        address: from_address,
        address_hash: from_address.hash,
        token_contract_address_hash: token.contract_address_hash,
        block_number: block_before.number,
        value: Decimal.new(1000)
      )

      insert(:address_current_token_balance,
        address: to_address,
        address_hash: to_address.hash,
        token_contract_address_hash: token.contract_address_hash,
        block_number: block_before.number,
        value: Decimal.new(0)
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)
      assert is_list(response["items"])

      # Find the token state changes (should have at least from and to addresses)
      token_state_changes = Enum.filter(response["items"], fn item -> item["type"] == "token" end)
      assert length(token_state_changes) >= 2

      # Verify token information is properly loaded in at least one state change
      token_state_change = Enum.find(token_state_changes, fn item -> not is_nil(item["token"]) end)
      assert token_state_change

      token_data = token_state_change["token"]
      assert token_data["symbol"] == "TEST"
      assert token_data["name"] == "Test Token"
      assert token_data["type"] == "ERC-20"
      assert token_data["address_hash"] == to_string(token.contract_address)
      assert token_data["reputation"] == "ok"
    end

    test "balances of an ERC-8056 token carry the multiplier of the transaction, not the current one", %{conn: conn} do
      one = Decimal.new("1000000000000000000")
      two = Decimal.new("2000000000000000000")

      # the token doubled on 2026-06-01, and the transaction below predates that,
      # so its balances have to keep the multiplier they were seen with
      token =
        insert(:token,
          type: "ERC-8056",
          ui_multiplier: two,
          new_ui_multiplier: two,
          ui_multiplier_effective_at: ~U[2026-06-01 00:00:00.000000Z]
        )

      announcement = insert(:block, number: 100, timestamp: ~U[2026-03-01 00:00:00.000000Z])

      insert(:token_ui_multiplier_change,
        token: token,
        block: announcement,
        block_number: announcement.number,
        log_index: 0,
        old_multiplier: one,
        new_multiplier: two,
        effective_at: ~U[2026-06-01 00:00:00.000000Z]
      )

      block_before = insert(:block, number: 149, timestamp: ~U[2026-04-30 00:00:00.000000Z])
      block = insert(:block, number: 150, timestamp: ~U[2026-05-01 00:00:00.000000Z])

      transaction = :transaction |> insert() |> with_block(block, status: :ok)

      from_address = insert(:address)
      to_address = insert(:address)

      insert(:token_transfer,
        transaction: transaction,
        block: block,
        block_number: block.number,
        token_contract_address: token.contract_address,
        from_address: from_address,
        to_address: to_address,
        amount: Decimal.new(100),
        token_ids: nil
      )

      for address <- [transaction.from_address, transaction.to_address, block.miner] do
        insert(:address_coin_balance,
          address: address,
          address_hash: address.hash,
          block_number: block_before.number,
          value: %Wei{value: Decimal.new(1000)}
        )
      end

      for {address, value} <- [{from_address, Decimal.new(1000)}, {to_address, Decimal.new(0)}] do
        insert(:address_current_token_balance,
          address: address,
          address_hash: address.hash,
          token_contract_address_hash: token.contract_address_hash,
          block_number: block_before.number,
          value: value
        )
      end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)

      assert [_ | _] = token_state_changes = Enum.filter(response["items"], &(&1["type"] == "token"))

      for state_change <- token_state_changes do
        assert state_change["ui_multiplier"] == "1000000000000000000"
        # the shared rendering of the token keeps saying what is in force now
        assert state_change["token"]["ui_multiplier"] == "2000000000000000000"
      end

      assert Enum.all?(response["items"], &(&1["type"] == "token" or is_nil(&1["ui_multiplier"])))
    end

    test "balances of an ERC-8056 token account for a change the transaction itself announced", %{conn: conn} do
      one = Decimal.new("1000000000000000000")
      two = Decimal.new("2000000000000000000")

      token =
        insert(:token,
          type: "ERC-8056",
          ui_multiplier: two,
          new_ui_multiplier: two,
          ui_multiplier_effective_at: ~U[2026-05-01 00:00:00.000000Z]
        )

      block_before = insert(:block, number: 149, timestamp: ~U[2026-04-30 00:00:00.000000Z])
      block = insert(:block, number: 150, timestamp: ~U[2026-05-01 00:00:00.000000Z])

      transaction = :transaction |> insert() |> with_block(block, status: :ok)

      from_address = insert(:address)
      to_address = insert(:address)

      token_transfer =
        insert(:token_transfer,
          transaction: transaction,
          block: block,
          block_number: block.number,
          token_contract_address: token.contract_address,
          from_address: from_address,
          to_address: to_address,
          amount: Decimal.new(100),
          token_ids: nil
        )

      # announced by the same transaction, but after the transfer the balances
      # were derived from, and effective right away
      insert(:token_ui_multiplier_change,
        token: token,
        block: block,
        block_number: block.number,
        log_index: token_transfer.log_index + 1,
        transaction_hash: transaction.hash,
        old_multiplier: one,
        new_multiplier: two,
        effective_at: ~U[2026-05-01 00:00:00.000000Z]
      )

      for address <- [transaction.from_address, transaction.to_address, block.miner] do
        insert(:address_coin_balance,
          address: address,
          address_hash: address.hash,
          block_number: block_before.number,
          value: %Wei{value: Decimal.new(1000)}
        )
      end

      for {address, value} <- [{from_address, Decimal.new(1000)}, {to_address, Decimal.new(0)}] do
        insert(:address_current_token_balance,
          address: address,
          address_hash: address.hash,
          token_contract_address_hash: token.contract_address_hash,
          block_number: block_before.number,
          value: value
        )
      end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)

      assert [_ | _] = token_state_changes = Enum.filter(response["items"], &(&1["type"] == "token"))

      for state_change <- token_state_changes do
        assert state_change["ui_multiplier"] == "2000000000000000000"
      end
    end

    test "return state changes with scam token reputation properly set", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      block_before = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      # Create a token
      token = insert(:token, type: "ERC-20", symbol: "SCAM", name: "Scam Token")
      from_address = insert(:address)
      to_address = insert(:address)

      # Create scam badge for the token address to mark it as scam
      insert(:scam_badge_to_address, address_hash: token.contract_address_hash)

      # Create token transfer
      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: token.contract_address,
        token_contract_address_hash: token.contract_address_hash,
        from_address: from_address,
        from_address_hash: from_address.hash,
        to_address: to_address,
        to_address_hash: to_address.hash,
        amount: Decimal.new(100),
        token: token,
        token_ids: nil
      )

      # Set up coin balances for transaction participants
      insert(:address_coin_balance,
        address: transaction.from_address,
        address_hash: transaction.from_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.to_address,
        address_hash: transaction.to_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.block.miner,
        address_hash: transaction.block.miner_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      # Set up token balances
      insert(:address_current_token_balance,
        address: from_address,
        address_hash: from_address.hash,
        token_contract_address_hash: token.contract_address_hash,
        block_number: block_before.number,
        value: Decimal.new(1000)
      )

      insert(:address_current_token_balance,
        address: to_address,
        address_hash: to_address.hash,
        token_contract_address_hash: token.contract_address_hash,
        block_number: block_before.number,
        value: Decimal.new(0)
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)
      assert is_list(response["items"])

      # Find the token state changes
      token_state_changes = Enum.filter(response["items"], fn item -> item["type"] == "token" end)
      assert length(token_state_changes) >= 2

      # Verify that the token has scam reputation
      token_state_change = Enum.find(token_state_changes, fn item -> not is_nil(item["token"]) end)
      assert token_state_change

      token_data = token_state_change["token"]
      assert token_data["reputation"] == "scam"
      assert token_data["symbol"] == "SCAM"
      assert token_data["name"] == "Scam Token"
      assert token_data["address_hash"] == to_string(token.contract_address)
    end

    test "return state changes with null value internal transaction", %{conn: conn} do
      block_before = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      internal_transaction =
        insert(:internal_transaction,
          call_type: :call,
          transaction_hash: transaction.hash,
          transaction: transaction,
          index: 1,
          block_number: transaction.block_number,
          transaction_index: transaction.index,
          value: %Wei{value: Decimal.new(1000)}
        )
        |> InternalTransaction.preload_addresses()

      insert(:internal_transaction,
        call_type: :call,
        transaction_hash: transaction.hash,
        transaction: transaction,
        index: 2,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        value: nil,
        from_address_hash: internal_transaction.from_address_hash,
        from_address: internal_transaction.from_address,
        to_address_hash: internal_transaction.to_address_hash,
        to_address: internal_transaction.to_address
      )

      insert(:address_coin_balance,
        address: transaction.from_address,
        address_hash: transaction.from_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.to_address,
        address_hash: transaction.to_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.block.miner,
        address_hash: transaction.block.miner_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: internal_transaction.from_address,
        address_hash: internal_transaction.from_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: internal_transaction.to_address,
        address_hash: internal_transaction.to_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 5
    end

    test "return state changes with ERC-7984 token transfer", %{conn: conn} do
      block_before = insert(:block)

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      confidential_token = insert(:token, type: "ERC-7984", symbol: "CT", name: "Confidential Token")
      erc20_token = insert(:token, type: "ERC-20", symbol: "ERC20", name: "ERC20 Token")

      erc20_token_transfer =
        insert(:token_transfer,
          token_type: "ERC-20",
          transaction: transaction,
          transaction_hash: transaction.hash,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: erc20_token.contract_address,
          amount: Decimal.new(100),
          token_ids: nil
        )

      from_address = erc20_token_transfer.from_address
      to_address = erc20_token_transfer.to_address

      # Create ERC-7984 token transfer - should be skipped in state changes
      insert(:token_transfer,
        token_type: "ERC-7984",
        transaction: transaction,
        transaction_hash: transaction.hash,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: confidential_token.contract_address,
        from_address: from_address,
        to_address: to_address,
        amount: nil,
        token_ids: nil
      )

      insert(:address_coin_balance,
        address: transaction.from_address,
        address_hash: transaction.from_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.to_address,
        address_hash: transaction.to_address_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      insert(:address_coin_balance,
        address: transaction.block.miner,
        address_hash: transaction.block.miner_hash,
        block_number: block_before.number,
        value: %Wei{value: Decimal.new(1000)}
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

      assert response = json_response(request, 200)
      assert Enum.count(response["items"]) == 5
    end

    # `EthereumJSONRPC.RSK` and `EthereumJSONRPC.Filecoin` variants trace blocks with `trace_block`
    if @chain_type not in [:rsk, :filecoin] do
      test "takes the internal transactions traced on the node into account when their storage is disabled", %{
        conn: conn
      } do
        put_internal_transactions_storage_disabled(true)

        block_before = insert(:block)

        transaction =
          :transaction
          |> insert()
          |> with_block(status: :ok)
          |> Repo.preload(block: :miner)

        recipient = insert(:address)
        contract = insert(:contract_address)

        for address <- [transaction.from_address, transaction.to_address, transaction.block.miner, recipient, contract] do
          insert(:address_coin_balance,
            address: address,
            address_hash: address.hash,
            block_number: block_before.number,
            value: %Wei{value: Decimal.new(1000)}
          )
        end

        block_quantity = EthereumJSONRPC.integer_to_quantity(transaction.block_number)

        expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, params: [^block_quantity, _]}], _ ->
          {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}
        end)

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

        # the coin balance changes would miss the value moved by the internal transactions
        assert %{"message" => message} = json_response(request, 500)
        assert message == "Failed to fetch internal transactions of block #{transaction.block_number} from the node"

        # `debug_traceBlockByNumber` result with the transaction transferring value in nested calls: to the recipient,
        # and to the contract it creates, which is credited like the created contract stored in the DB
        expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, params: [^block_quantity, _]}], _ ->
          {:ok,
           [
             %{
               id: id,
               result: [
                 %{
                   "result" => %{
                     "calls" => [
                       %{
                         "from" => to_string(transaction.to_address_hash),
                         "gas" => "0xe9a3c",
                         "gasUsed" => "0x4a28",
                         "input" => "0x",
                         "output" => "0x",
                         "to" => to_string(recipient.hash),
                         "type" => "CALL",
                         "value" => "0x7"
                       },
                       %{
                         "from" => to_string(transaction.to_address_hash),
                         "gas" => "0xe9a3c",
                         "gasUsed" => "0x4a28",
                         "input" => "0x6080604052",
                         "output" => "0x6080604052",
                         "to" => to_string(contract.hash),
                         "type" => "CREATE",
                         "value" => "0x5"
                       }
                     ],
                     "from" => to_string(transaction.from_address_hash),
                     "gas" => "0xf4240",
                     "gasUsed" => "0xb6f9",
                     "input" => "0x",
                     "output" => "0x",
                     "to" => to_string(transaction.to_address_hash),
                     "type" => "CALL",
                     "value" => "0x0"
                   },
                   "txHash" => to_string(transaction.hash)
                 }
               ]
             }
           ]}
        end)

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/state-changes")

        assert %{"items" => items} = json_response(request, 200)
        changes = Map.new(items, &{&1["address"]["hash"], &1["change"]})
        assert changes[Address.checksum(recipient.hash)] == "7"
        assert changes[Address.checksum(contract.hash)] == "5"
      end

      test "traces the transactions of the block up to the requested one when their storage is disabled", %{
        conn: conn
      } do
        put_internal_transactions_storage_disabled(false)

        block = insert(:block)
        transaction = :transaction |> insert() |> with_block(block, status: :ok)
        # the later transaction of the block is not traced
        :transaction |> insert() |> with_block(block, status: :ok)
        transaction_hash_str = to_string(transaction.hash)

        expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, params: [^transaction_hash_str, _]}], _ ->
          {:ok,
           [
             %{
               id: id,
               result: %{
                 "from" => to_string(transaction.from_address_hash),
                 "gas" => "0xf4240",
                 "gasUsed" => "0xb6f9",
                 "input" => "0x",
                 "output" => "0x",
                 "to" => to_string(transaction.to_address_hash),
                 "type" => "CALL",
                 "value" => "0x0"
               }
             }
           ]}
        end)

        request = get(conn, "/api/v2/transactions/#{transaction_hash_str}/state-changes")

        assert %{"items" => _} = json_response(request, 200)
      end
    end
  end

  if @chain_identity == {:optimism, :celo} do
    describe "celo gas token" do
      test "when gas is paid with token and token is present in db", %{conn: conn} do
        token = insert(:token)

        transaction =
          :transaction
          |> insert(gas_token_contract_address: token.contract_address)
          |> with_block()

        request = get(conn, "/api/v2/transactions")

        token_address_hash = Address.checksum(token.contract_address_hash)
        token_type = token.type
        token_name = token.name
        token_symbol = token.symbol

        assert %{
                 "items" => [
                   %{
                     "celo" => %{
                       "gas_token" => %{
                         "address_hash" => ^token_address_hash,
                         "name" => ^token_name,
                         "symbol" => ^token_symbol,
                         "type" => ^token_type
                       }
                     }
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}")

        assert %{
                 "celo" => %{
                   "gas_token" => %{
                     "address_hash" => ^token_address_hash,
                     "name" => ^token_name,
                     "symbol" => ^token_symbol,
                     "type" => ^token_type
                   }
                 }
               } = json_response(request, 200)

        request = get(conn, "/api/v2/addresses/#{to_string(transaction.from_address_hash)}/transactions")

        assert %{
                 "items" => [
                   %{
                     "celo" => %{
                       "gas_token" => %{
                         "address_hash" => ^token_address_hash,
                         "name" => ^token_name,
                         "symbol" => ^token_symbol,
                         "type" => ^token_type
                       }
                     }
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/main-page/transactions")

        assert [
                 %{
                   "celo" => %{
                     "gas_token" => %{
                       "address_hash" => ^token_address_hash,
                       "name" => ^token_name,
                       "symbol" => ^token_symbol,
                       "type" => ^token_type
                     }
                   }
                 }
               ] = json_response(request, 200)
      end

      test "when gas is paid with token and token is not present in db", %{conn: conn} do
        unknown_token_address = insert(:address)

        transaction =
          :transaction
          |> insert(gas_token_contract_address: unknown_token_address)
          |> with_block()

        unknown_token_address_hash = Address.checksum(unknown_token_address.hash)

        request = get(conn, "/api/v2/transactions")

        assert %{
                 "items" => [
                   %{
                     "celo" => %{
                       "gas_token" => %{
                         "address_hash" => ^unknown_token_address_hash
                       }
                     }
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}")

        assert %{
                 "celo" => %{
                   "gas_token" => %{
                     "address_hash" => ^unknown_token_address_hash
                   }
                 }
               } = json_response(request, 200)

        request = get(conn, "/api/v2/addresses/#{to_string(transaction.from_address_hash)}/transactions")

        assert %{
                 "items" => [
                   %{
                     "celo" => %{
                       "gas_token" => %{
                         "address_hash" => ^unknown_token_address_hash
                       }
                     }
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/main-page/transactions")

        assert [
                 %{
                   "celo" => %{
                     "gas_token" => %{
                       "address_hash" => ^unknown_token_address_hash
                     }
                   }
                 }
               ] = json_response(request, 200)
      end

      test "when gas is paid in native coin", %{conn: conn} do
        transaction = :transaction |> insert() |> with_block()

        request = get(conn, "/api/v2/transactions")

        assert %{
                 "items" => [
                   %{
                     "celo" => %{"gas_token" => nil}
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}")

        assert %{
                 "celo" => %{"gas_token" => nil}
               } = json_response(request, 200)

        request = get(conn, "/api/v2/addresses/#{to_string(transaction.from_address_hash)}/transactions")

        assert %{
                 "items" => [
                   %{
                     "celo" => %{"gas_token" => nil}
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/main-page/transactions")

        assert [
                 %{
                   "celo" => %{"gas_token" => nil}
                 }
               ] = json_response(request, 200)
      end
    end
  end

  if Application.compile_env(:explorer, :chain_type) == :optimism do
    describe "OP Stack post-exec transaction" do
      test "has no nonce", %{conn: conn} do
        post_exec = :transaction |> insert(type: 0x7D, nonce: 0, to_address: nil) |> with_block(status: :ok)
        regular = :transaction |> insert(type: 2, nonce: 0) |> with_block(status: :ok)

        assert %{"nonce" => nil} = conn |> get("/api/v2/transactions/#{post_exec.hash}") |> json_response(200)
        assert %{"nonce" => 0} = conn |> get("/api/v2/transactions/#{regular.hash}") |> json_response(200)
      end
    end
  end

  describe "/transactions/{transaction_hash}/raw-trace" do
    test "returns raw trace from node", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      raw_trace = %{
        "action" => %{
          "callType" => "call",
          "from" => "0xa931c862e662134b85e4dc4baf5c70cc9ba74db4",
          "to" => "0x1469b17ebf82fedf56f04109e5207bdc4554288c",
          "gas" => "0x8600",
          "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
          "value" => "0x174876e800"
        },
        "result" => %{
          "gasUsed" => "0x7d37",
          "output" => "0x"
        },
        "subtraces" => 0,
        "traceAddress" => [],
        "transactionHash" => to_string(transaction.hash),
        "type" => "call"
      }

      expect(EthereumJSONRPC.Mox, :json_rpc, fn _, _ -> {:ok, [raw_trace]} end)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/raw-trace")

      assert response = json_response(request, 200)
      assert response == [raw_trace]
    end

    test "returns correct error", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      expect(EthereumJSONRPC.Mox, :json_rpc, fn _, _ -> {:error, "error"} end)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/raw-trace")

      assert response = json_response(request, 500)
      assert response == "Error while raw trace fetching"
    end

    test "returns empty trace for a pending transaction", %{conn: conn} do
      transaction = insert(:transaction)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/raw-trace")

      assert json_response(request, 200) == []
    end

    test "returns empty trace for an OP Stack post-exec transaction without requesting the node", %{conn: conn} do
      initial_chain_type = Application.get_env(:explorer, :chain_type)
      Application.put_env(:explorer, :chain_type, :optimism)
      on_exit(fn -> Application.put_env(:explorer, :chain_type, initial_chain_type) end)

      transaction = :transaction |> insert(type: 0x7D, to_address: nil) |> with_block(status: :ok)

      # no `EthereumJSONRPC.Mox` expectation is set, so a request to the node would fail the test
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/raw-trace")

      assert json_response(request, 200) == []
    end
  end

  if Application.compile_env(:explorer, :chain_type) == :stability do
    @first_topic_hex_string_1 "0x99e7b0ba56da2819c37c047f0511fd2bf6c9b4e27b4a979a19d6da0f74be8155"

    describe "stability fees" do
      test "check stability fees", %{conn: conn} do
        transaction = insert(:transaction) |> with_block()

        _log =
          insert(:log,
            transaction: transaction,
            index: 1,
            block: transaction.block,
            block_number: transaction.block_number,
            first_topic: TestHelper.topic(@first_topic_hex_string_1),
            data:
              "0x000000000000000000000000dc2b93f3291030f3f7a6d9363ac37757f7ad5c4300000000000000000000000000000000000000000000000000002824369a100000000000000000000000000046b555cb3962bf9533c437cbd04a2f702dfdb999000000000000000000000000000000000000000000000000000014121b4d0800000000000000000000000000faf7a981360c2fab3a5ab7b3d6d8d0cf97a91eb9000000000000000000000000000000000000000000000000000014121b4d0800"
          )

        insert(:token, contract_address: build(:address, hash: "0xDc2B93f3291030F3F7a6D9363ac37757f7AD5C43"))
        request = get(conn, "/api/v2/transactions")

        assert %{
                 "items" => [
                   %{
                     "stability_fee" => %{
                       "token" => %{"address_hash" => "0xDc2B93f3291030F3F7a6D9363ac37757f7AD5C43"},
                       "validator_address" => %{"hash" => "0x46B555CB3962bF9533c437cBD04A2f702dfdB999"},
                       "dapp_address" => %{"hash" => "0xFAf7a981360c2FAb3a5Ab7b3D6d8D0Cf97a91Eb9"},
                       "total_fee" => "44136000000000",
                       "dapp_fee" => "22068000000000",
                       "validator_fee" => "22068000000000"
                     }
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}")

        assert %{
                 "stability_fee" => %{
                   "token" => %{"address_hash" => "0xDc2B93f3291030F3F7a6D9363ac37757f7AD5C43"},
                   "validator_address" => %{"hash" => "0x46B555CB3962bF9533c437cBD04A2f702dfdB999"},
                   "dapp_address" => %{"hash" => "0xFAf7a981360c2FAb3a5Ab7b3D6d8D0Cf97a91Eb9"},
                   "total_fee" => "44136000000000",
                   "dapp_fee" => "22068000000000",
                   "validator_fee" => "22068000000000"
                 }
               } = json_response(request, 200)

        request = get(conn, "/api/v2/addresses/#{to_string(transaction.from_address_hash)}/transactions")

        assert %{
                 "items" => [
                   %{
                     "stability_fee" => %{
                       "token" => %{"address_hash" => "0xDc2B93f3291030F3F7a6D9363ac37757f7AD5C43"},
                       "validator_address" => %{"hash" => "0x46B555CB3962bF9533c437cBD04A2f702dfdB999"},
                       "dapp_address" => %{"hash" => "0xFAf7a981360c2FAb3a5Ab7b3D6d8D0Cf97a91Eb9"},
                       "total_fee" => "44136000000000",
                       "dapp_fee" => "22068000000000",
                       "validator_fee" => "22068000000000"
                     }
                   }
                 ]
               } = json_response(request, 200)
      end

      test "check stability if token absent in DB", %{conn: conn} do
        transaction = insert(:transaction) |> with_block()

        _log =
          insert(:log,
            transaction: transaction,
            index: 1,
            block: transaction.block,
            block_number: transaction.block_number,
            first_topic: TestHelper.topic(@first_topic_hex_string_1),
            data:
              "0x000000000000000000000000dc2b93f3291030f3f7a6d9363ac37757f7ad5c4300000000000000000000000000000000000000000000000000002824369a100000000000000000000000000046b555cb3962bf9533c437cbd04a2f702dfdb999000000000000000000000000000000000000000000000000000014121b4d0800000000000000000000000000faf7a981360c2fab3a5ab7b3d6d8d0cf97a91eb9000000000000000000000000000000000000000000000000000014121b4d0800"
          )

        request = get(conn, "/api/v2/transactions")

        assert %{
                 "items" => [
                   %{
                     "stability_fee" => %{
                       "token" => %{"address_hash" => "0xDc2B93f3291030F3F7a6D9363ac37757f7AD5C43"},
                       "validator_address" => %{"hash" => "0x46B555CB3962bF9533c437cBD04A2f702dfdB999"},
                       "dapp_address" => %{"hash" => "0xFAf7a981360c2FAb3a5Ab7b3D6d8D0Cf97a91Eb9"},
                       "total_fee" => "44136000000000",
                       "dapp_fee" => "22068000000000",
                       "validator_fee" => "22068000000000"
                     }
                   }
                 ]
               } = json_response(request, 200)

        request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}")

        assert %{
                 "stability_fee" => %{
                   "token" => %{"address_hash" => "0xDc2B93f3291030F3F7a6D9363ac37757f7AD5C43"},
                   "validator_address" => %{"hash" => "0x46B555CB3962bF9533c437cBD04A2f702dfdB999"},
                   "dapp_address" => %{"hash" => "0xFAf7a981360c2FAb3a5Ab7b3D6d8D0Cf97a91Eb9"},
                   "total_fee" => "44136000000000",
                   "dapp_fee" => "22068000000000",
                   "validator_fee" => "22068000000000"
                 }
               } = json_response(request, 200)

        request = get(conn, "/api/v2/addresses/#{to_string(transaction.from_address_hash)}/transactions")

        assert %{
                 "items" => [
                   %{
                     "stability_fee" => %{
                       "token" => %{"address_hash" => "0xDc2B93f3291030F3F7a6D9363ac37757f7AD5C43"},
                       "validator_address" => %{"hash" => "0x46B555CB3962bF9533c437cBD04A2f702dfdB999"},
                       "dapp_address" => %{"hash" => "0xFAf7a981360c2FAb3a5Ab7b3D6d8D0Cf97a91Eb9"},
                       "total_fee" => "44136000000000",
                       "dapp_fee" => "22068000000000",
                       "validator_fee" => "22068000000000"
                     }
                   }
                 ]
               } = json_response(request, 200)
      end
    end
  end

  if @chain_type == :ethereum do
    describe "transactions/{transaction_hash}/beacon/deposits" do
      test "get 404 on non-existing transaction", %{conn: conn} do
        transaction = build(:transaction)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/beacon/deposits")
        response = json_response(request, 404)
      end

      test "get deposits", %{conn: conn} do
        transaction = insert(:transaction)

        deposits = insert_list(51, :beacon_deposit, transaction: transaction)

        insert(:beacon_deposit)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/beacon/deposits")
        assert response = json_response(request, 200)

        request_2nd_page =
          get(conn, "/api/v2/transactions/#{transaction.hash}/beacon/deposits", response["next_page_params"])

        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, deposits)
      end
    end

    describe "transactions/{transaction_hash}/blobs" do
      test "get 404 on non-existing transaction", %{conn: conn} do
        transaction = build(:transaction)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/blobs")
        assert %{"message" => "Not found"} = json_response(request, 404)
      end

      test "get blobs in the order the transaction references them", %{conn: conn} do
        fetched_blob = insert(:blob)
        not_fetched_blob = build(:blob)
        transaction = insert(:transaction, type: 3) |> with_block()

        insert(:blob_transaction,
          hash: transaction.hash,
          blob_versioned_hashes: [not_fetched_blob.hash, fetched_blob.hash]
        )

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/blobs")
        assert %{"items" => [not_fetched_item, fetched_item]} = json_response(request, 200)

        assert not_fetched_item == %{
                 "hash" => to_string(not_fetched_blob.hash),
                 "blob_data" => nil,
                 "kzg_commitment" => nil,
                 "kzg_proof" => nil
               }

        assert fetched_item == %{
                 "hash" => to_string(fetched_blob.hash),
                 "blob_data" => to_string(fetched_blob.blob_data),
                 "kzg_commitment" => to_string(fetched_blob.kzg_commitment),
                 "kzg_proof" => to_string(fetched_blob.kzg_proof)
               }
      end
    end
  end

  defp compare_item(%Transaction{} = transaction, json) do
    assert to_string(transaction.hash) == json["hash"]
    assert transaction.block_number == json["block_number"]
    assert to_string(transaction.value.value) == json["value"]
    assert Address.checksum(transaction.from_address_hash) == json["from"]["hash"]
    assert Address.checksum(transaction.to_address_hash) == json["to"]["hash"]
  end

  defp compare_item(%InternalTransaction{} = internal_transaction, json) do
    assert internal_transaction.block_number == json["block_number"]
    assert to_string(internal_transaction.gas) == json["gas_limit"]
    assert internal_transaction.index == json["index"]
    assert to_string(internal_transaction.transaction.hash) == json["transaction_hash"]
    assert Address.checksum(internal_transaction.from_address_hash) == json["from"]["hash"]
    assert Address.checksum(internal_transaction.to_address_hash) == json["to"]["hash"]
  end

  defp compare_item(%Log{} = log, json) do
    assert to_string(log.data) == json["data"]
    assert log.index == json["index"]
    assert Address.checksum(log.address_hash) == json["address"]["hash"]
    assert to_string(log.transaction_hash) == json["transaction_hash"]
    assert json["block_number"] == log.block_number
    assert json["block_timestamp"] != nil
  end

  defp compare_item(%TokenTransfer{} = token_transfer, json) do
    assert Address.checksum(token_transfer.from_address_hash) == json["from"]["hash"]
    assert Address.checksum(token_transfer.to_address_hash) == json["to"]["hash"]
    assert to_string(token_transfer.transaction_hash) == json["transaction_hash"]
    assert json["timestamp"] == nil
    assert json["method"] == nil
    assert to_string(token_transfer.block_hash) == json["block_hash"]
    assert token_transfer.log_index == json["log_index"]
    assert check_total(Repo.preload(token_transfer, [{:token, :contract_address}]).token, json["total"], token_transfer)
  end

  defp compare_item(%BeaconDeposit{} = deposit, json) do
    index = deposit.index
    transaction_hash = to_string(deposit.transaction_hash)
    block_hash = to_string(deposit.block_hash)
    block_number = deposit.block_number
    pubkey = to_string(deposit.pubkey)
    withdrawal_credentials = to_string(deposit.withdrawal_credentials)
    signature = to_string(deposit.signature)
    from_address_hash = Address.checksum(deposit.from_address_hash)

    if deposit.withdrawal_address_hash do
      withdrawal_address_hash = Address.checksum(deposit.withdrawal_address_hash)

      assert %{
               "index" => ^index,
               "transaction_hash" => ^transaction_hash,
               "block_hash" => ^block_hash,
               "block_number" => ^block_number,
               "pubkey" => ^pubkey,
               "withdrawal_credentials" => ^withdrawal_credentials,
               "withdrawal_address" => %{"hash" => ^withdrawal_address_hash},
               "signature" => ^signature,
               "from_address" => %{"hash" => ^from_address_hash}
             } = json
    else
      assert %{
               "index" => ^index,
               "transaction_hash" => ^transaction_hash,
               "block_hash" => ^block_hash,
               "block_number" => ^block_number,
               "pubkey" => ^pubkey,
               "withdrawal_credentials" => ^withdrawal_credentials,
               "withdrawal_address" => nil,
               "signature" => ^signature,
               "from_address" => %{"hash" => ^from_address_hash}
             } = json
    end
  end

  defp compare_item(%Transaction{} = transaction, json, wl_names) do
    assert to_string(transaction.hash) == json["hash"]
    assert transaction.block_number == json["block_number"]
    assert to_string(transaction.value.value) == json["value"]
    assert Address.checksum(transaction.from_address_hash) == json["from"]["hash"]
    assert Address.checksum(transaction.to_address_hash) == json["to"]["hash"]

    assert json["to"]["watchlist_names"] ==
             if(wl_names[transaction.to_address_hash],
               do: [
                 %{
                   "display_name" => wl_names[transaction.to_address_hash],
                   "label" => wl_names[transaction.to_address_hash]
                 }
               ],
               else: []
             )

    assert json["from"]["watchlist_names"] ==
             if(wl_names[transaction.from_address_hash],
               do: [
                 %{
                   "display_name" => wl_names[transaction.from_address_hash],
                   "label" => wl_names[transaction.from_address_hash]
                 }
               ],
               else: []
             )
  end

  defp check_paginated_response(first_page_resp, second_page_resp, transactions) do
    assert Enum.count(first_page_resp["items"]) == 50
    assert first_page_resp["next_page_params"] != nil
    compare_item(Enum.at(transactions, 50), Enum.at(first_page_resp["items"], 0))
    compare_item(Enum.at(transactions, 1), Enum.at(first_page_resp["items"], 49))

    assert Enum.count(second_page_resp["items"]) == 1
    assert second_page_resp["next_page_params"] == nil
    compare_item(Enum.at(transactions, 0), Enum.at(second_page_resp["items"], 0))
  end

  defp check_paginated_response(first_page_resp, second_page_resp, transactions, wl_names) do
    assert Enum.count(first_page_resp["items"]) == 50
    assert first_page_resp["next_page_params"] != nil
    compare_item(Enum.at(transactions, 50), Enum.at(first_page_resp["items"], 0), wl_names)
    compare_item(Enum.at(transactions, 1), Enum.at(first_page_resp["items"], 49), wl_names)

    assert Enum.count(second_page_resp["items"]) == 1
    assert second_page_resp["next_page_params"] == nil
    compare_item(Enum.at(transactions, 0), Enum.at(second_page_resp["items"], 0), wl_names)
  end

  # with the current implementation no transfers should come with list in totals
  defp check_total(%Token{type: nft}, json, _token_transfer) when nft in ["ERC-721", "ERC-1155"] and is_list(json) do
    false
  end

  defp check_total(%Token{type: nft}, json, token_transfer) when nft in ["ERC-1155"] do
    json["token_id"] in Enum.map(token_transfer.token_ids, fn x -> to_string(x) end) and
      json["value"] == to_string(token_transfer.amount)
  end

  defp check_total(%Token{type: nft}, json, token_transfer) when nft in ["ERC-721"] do
    json["token_id"] in Enum.map(token_transfer.token_ids, fn x -> to_string(x) end)
  end

  defp check_total(_, _, _), do: true

  # The internal transactions are traced on the node by the Geth variant: by blocks, or by transactions when the blocks
  # are not traceable
  defp put_internal_transactions_storage_disabled(block_traceable?) do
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

  # An ERC-8056 token that doubled on 2026-06-01, and a transaction that moved
  # it a month before, while the multiplier was still 1.0.
  defp insert_erc_8056_transfer_before_split do
    token =
      insert(:token,
        type: "ERC-8056",
        ui_multiplier: Decimal.new("2000000000000000000"),
        new_ui_multiplier: Decimal.new("2000000000000000000"),
        ui_multiplier_effective_at: ~U[2026-06-01 00:00:00.000000Z]
      )

    insert(:token_ui_multiplier_change,
      token: token,
      block_number: 100,
      log_index: 0,
      old_multiplier: Decimal.new("1000000000000000000"),
      new_multiplier: Decimal.new("2000000000000000000"),
      effective_at: ~U[2026-06-01 00:00:00.000000Z]
    )

    block = insert(:block, number: 150, timestamp: ~U[2026-05-01 00:00:00.000000Z])
    transaction = :transaction |> insert() |> with_block(block)

    insert(:token_transfer,
      transaction: transaction,
      block: block,
      block_number: block.number,
      token_contract_address: token.contract_address
    )

    transaction
  end

  describe "/transactions/{transaction_hash}/summary?just_request_body=true" do
    setup do
      original_config =
        Application.get_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation)

      Application.put_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
        enabled: true,
        service_url: "http://localhost:4000"
      )

      original_chain_id = Application.get_env(:block_scout_web, :chain_id)
      Application.put_env(:block_scout_web, :chain_id, 1)

      on_exit(fn ->
        Application.put_env(
          :block_scout_web,
          BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
          original_config
        )

        Application.put_env(:block_scout_web, :chain_id, original_chain_id)
      end)
    end

    test "return 404 on non existing transaction", %{conn: conn} do
      transaction = build(:transaction)
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "return 422 on invalid transaction hash", %{conn: conn} do
      request = get(conn, "/api/v2/transactions/0x/summary?just_request_body=true")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{64})$/",
                   "source" => %{"pointer" => "/transaction_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "return 403 when transaction interpretation service is disabled", %{conn: conn} do
      Application.put_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
        enabled: false
      )

      transaction =
        :transaction
        |> insert()
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert %{"message" => "Transaction Interpretation Service is disabled"} = json_response(request, 403)
    end

    test "return request body for existing transaction", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)

      # Verify the structure of the request body
      assert Map.has_key?(response, "data")
      assert Map.has_key?(response, "logs_data")
      assert Map.has_key?(response, "chain_id")

      # Verify data structure
      data = response["data"]
      assert Map.has_key?(data, "to")
      assert Map.has_key?(data, "from")
      assert Map.has_key?(data, "hash")
      assert Map.has_key?(data, "type")
      assert Map.has_key?(data, "value")
      assert Map.has_key?(data, "method")
      assert Map.has_key?(data, "status")
      assert Map.has_key?(data, "transaction_types")
      assert Map.has_key?(data, "raw_input")
      assert Map.has_key?(data, "decoded_input")
      assert Map.has_key?(data, "token_transfers")
      assert Map.has_key?(data, "internal_transactions")

      # Verify logs_data structure
      logs_data = response["logs_data"]
      assert Map.has_key?(logs_data, "items")
      assert is_list(logs_data["items"])

      # Verify chain_id is present and is an integer
      assert is_integer(response["chain_id"])

      # Verify transaction data matches
      assert to_string(transaction.hash) == data["hash"]
      assert transaction.type == data["type"]
      assert to_string(transaction.value.value) == data["value"]
      assert to_string(transaction.status) == data["status"]
    end

    test "return request body with token transfers", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert is_list(response["data"]["token_transfers"])
      assert Enum.count(response["data"]["token_transfers"]) >= 1
    end

    test "return request body with internal transactions", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:internal_transaction,
        transaction_hash: transaction.hash,
        index: 1,
        block_number: transaction.block_number,
        transaction_index: transaction.index,
        type: :reward
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert is_list(response["data"]["internal_transactions"])
      assert Enum.count(response["data"]["internal_transactions"]) >= 1
    end

    test "return request body with logs", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:log,
        transaction: transaction,
        index: 1,
        block: transaction.block,
        block_number: transaction.block_number
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert is_list(response["logs_data"]["items"])
      assert Enum.count(response["logs_data"]["items"]) >= 1
    end

    test "return request body with smart contract transaction", %{conn: conn} do
      contract =
        insert(:smart_contract,
          contract_code_md5: "123",
          abi: [
            %{
              "constant" => false,
              "inputs" => [%{"name" => "", "type" => "bytes"}],
              "name" => "set",
              "outputs" => [],
              "payable" => false,
              "stateMutability" => "nonpayable",
              "type" => "function"
            }
          ]
        )
        |> Repo.preload(:address)

      input_data =
        "set(bytes)"
        |> ABI.encode([
          <<48, 120, 253, 69, 39, 88, 49, 136, 89, 142, 21, 123, 116, 129, 248, 32, 77, 29, 224, 121, 49, 137, 216, 8,
            212, 195, 239, 11, 174, 75, 56, 126>>
        ])
        |> Base.encode16(case: :lower)

      transaction =
        :transaction
        |> insert(to_address: contract.address, input: "0x" <> input_data)
        |> with_block()
        |> Repo.preload(to_address: :smart_contract)

      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)

      # Verify that the transaction has input data
      assert response["data"]["raw_input"] == "0x" <> input_data

      assert response["data"]["decoded_input"] == %{
               "method_call" => "set(bytes arg0)",
               "method_id" => "0399321e",
               "parameters" => [
                 %{
                   "name" => "arg0",
                   "type" => "bytes",
                   "value" => "0x3078fd4527583188598e157b7481f8204d1de0793189d808d4c3ef0bae4b387e"
                 }
               ]
             }
    end

    test "return request body with proper address information", %{conn: conn} do
      from_address = insert(:address)
      to_address = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: from_address, to_address: to_address)
        |> with_block()

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)

      # Verify from address
      from_data = response["data"]["from"]
      assert Map.has_key?(from_data, "hash")
      assert from_data["hash"] == Address.checksum(from_address.hash)

      # Verify to address
      to_data = response["data"]["to"]
      assert Map.has_key?(to_data, "hash")
      assert to_data["hash"] == Address.checksum(to_address.hash)
    end

    test "limits token transfers to 50 items", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      # Insert more than 50 token transfers
      insert_list(60, :token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert Enum.count(response["data"]["token_transfers"]) <= 50
    end

    test "limits internal transactions to 50 items", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      # Insert more than 50 internal transactions
      for index <- 1..60 do
        insert(:internal_transaction,
          transaction: transaction,
          index: index,
          block_number: transaction.block_number,
          transaction_index: transaction.index
        )
      end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert Enum.count(response["data"]["internal_transactions"]) <= 50
    end

    test "limits logs to 50 items", %{conn: conn} do
      transaction =
        :transaction
        |> insert()
        |> with_block()

      # Insert more than 50 logs
      for index <- 1..60 do
        insert(:log,
          transaction: transaction,
          index: index,
          block: transaction.block,
          block_number: transaction.block_number
        )
      end

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert Enum.count(response["logs_data"]["items"]) <= 50
    end

    test "log could be decoded via verified implementation", %{conn: conn} do
      address = insert(:contract_address)

      contract_address = insert(:contract_address)

      smart_contract =
        insert(:smart_contract,
          address_hash: contract_address.hash,
          abi: [
            %{
              "name" => "OptionSettled",
              "type" => "event",
              "inputs" => [
                %{"name" => "accountId", "type" => "uint256", "indexed" => true, "internalType" => "uint256"},
                %{"name" => "option", "type" => "address", "indexed" => false, "internalType" => "address"},
                %{"name" => "subId", "type" => "uint256", "indexed" => false, "internalType" => "uint256"},
                %{"name" => "amount", "type" => "int256", "indexed" => false, "internalType" => "int256"},
                %{"name" => "value", "type" => "int256", "indexed" => false, "internalType" => "int256"}
              ],
              "anonymous" => false
            }
          ]
        )

      topic1_bytes = ExKeccak.hash_256("OptionSettled(uint256,address,uint256,int256,int256)")
      topic1 = "0x" <> Base.encode16(topic1_bytes, case: :lower)
      topic2 = "0x0000000000000000000000000000000000000000000000000000000000005d19"

      log_data =
        "0x000000000000000000000000aeb81cbe6b19ceeb0dbe0d230cffe35bb40a13a700000000000000000000000000000000000000000000045d964b80006597b700fffffffffffffffffffffffffffffffffffffffffffffffffe55aca2c2f40000ffffffffffffffffffffffffffffffffffffffffffffffe3a8289da3d7a13ef2"

      transaction = :transaction |> insert() |> with_block()

      insert(:log,
        transaction: transaction,
        first_topic: TestHelper.topic(topic1),
        second_topic: TestHelper.topic(topic2),
        third_topic: nil,
        fourth_topic: nil,
        data: log_data,
        address: address,
        block: transaction.block,
        block_number: transaction.block_number
      )

      insert(:proxy_implementation,
        proxy_address_hash: address.hash,
        proxy_type: "eip1167",
        address_hashes: [smart_contract.address_hash],
        names: ["Test"]
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert is_list(response["logs_data"]["items"])
      assert Enum.count(response["logs_data"]["items"]) == 1

      log_from_api = Enum.at(response["logs_data"]["items"], 0)
      assert not is_nil(log_from_api["decoded"])

      assert Map.drop(log_from_api["decoded"], ["abi"]) == %{
               "method_call" =>
                 "OptionSettled(uint256 indexed accountId, address option, uint256 subId, int256 amount, int256 value)",
               "method_id" => "d20a68b2",
               "parameters" => [
                 %{
                   "indexed" => true,
                   "name" => "accountId",
                   "type" => "uint256",
                   "value" => "23833"
                 },
                 %{
                   "indexed" => false,
                   "name" => "option",
                   "type" => "address",
                   "value" => Address.checksum("0xAeB81cbe6b19CeEB0dBE0d230CFFE35Bb40a13a7")
                 },
                 %{
                   "indexed" => false,
                   "name" => "subId",
                   "type" => "uint256",
                   "value" => "20615843020801704441600"
                 },
                 %{
                   "indexed" => false,
                   "name" => "amount",
                   "type" => "int256",
                   "value" => "-120000000000000000"
                 },
                 %{
                   "indexed" => false,
                   "name" => "value",
                   "type" => "int256",
                   "value" => "-522838470013113778446"
                 }
               ]
             }

      assert log_from_api["decoded"]["abi"]["name"] == "OptionSettled"
      assert log_from_api["decoded"]["abi"]["type"] == "event"
    end

    test "test corner case, when preload functions face absent smart contract", %{conn: conn} do
      address = insert(:contract_address)

      contract_address = insert(:contract_address)

      topic1_bytes = ExKeccak.hash_256("OptionSettled(uint256,address,uint256,int256,int256)")
      topic1 = "0x" <> Base.encode16(topic1_bytes, case: :lower)
      topic2 = "0x0000000000000000000000000000000000000000000000000000000000005d19"

      log_data =
        "0x000000000000000000000000aeb81cbe6b19ceeb0dbe0d230cffe35bb40a13a700000000000000000000000000000000000000000000045d964b80006597b700fffffffffffffffffffffffffffffffffffffffffffffffffe55aca2c2f40000ffffffffffffffffffffffffffffffffffffffffffffffe3a8289da3d7a13ef2"

      transaction = :transaction |> insert() |> with_block()

      insert(:log,
        transaction: transaction,
        first_topic: TestHelper.topic(topic1),
        second_topic: TestHelper.topic(topic2),
        third_topic: nil,
        fourth_topic: nil,
        data: log_data,
        address: address,
        block: transaction.block,
        block_number: transaction.block_number
      )

      insert(:proxy_implementation,
        proxy_address_hash: address.hash,
        proxy_type: "eip1167",
        address_hashes: [contract_address.hash],
        names: ["Test"]
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary?just_request_body=true")

      assert response = json_response(request, 200)
      assert is_list(response["logs_data"]["items"])
      assert Enum.count(response["logs_data"]["items"]) == 1

      log_from_api = Enum.at(response["logs_data"]["items"], 0)
      # In this case, the log should not be decoded since the smart contract is absent
      assert is_nil(log_from_api["decoded"])
    end
  end

  describe "/transactions/{transaction_hash}/summary" do
    setup do
      original_config =
        Application.get_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation)

      original_tesla_adapter = Application.get_env(:tesla, :adapter)
      Application.put_env(:tesla, :adapter, Tesla.Adapter.Mint)

      on_exit(fn ->
        Application.put_env(
          :block_scout_web,
          BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
          original_config
        )

        Application.put_env(:tesla, :adapter, original_tesla_adapter)
      end)
    end

    test "success preload template variables", %{conn: conn} do
      bypass = Bypass.open()

      Application.put_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
        enabled: true,
        service_url: "http://localhost:#{bypass.port}"
      )

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      token = insert(:token)
      address = insert(:address)

      tx_interpretation_response = """
       {
        "success": true,
        "data": {
            "summaries": [
                {
                    "summary_template": "{action_type} {outgoing_amount} {native} for {incoming_amount} {incoming_token} on {market}",
                    "summary_template_variables": {
                        "action_type": {
                            "type": "string",
                            "value": "Swap"
                        },
                        "outgoing_amount": {
                            "type": "currency",
                            "value": "0.3"
                        },
                        "incoming_amount": {
                            "type": "currency",
                            "value": "9693.997876398680187001"
                        },
                        "incoming_token": {
                            "type": "token",
                            "value": {
                                "address_hash": "#{token.contract_address_hash}"
                            }
                        },
                        "rnd_address": {
                            "type": "address",
                            "value": {
                                "hash": "#{address.hash}"
                            }
                        },
                        "market": {
                            "type": "dexTag",
                            "value": {
                                "name": "Uniswap V3",
                                "icon": "https://blockscout-content.s3.amazonaws.com/uniswap.png",
                                "url": "https://uniswap.org/?utm_source=Blockscout"
                            }
                        }
                    }
                }
            ]
        }
      }
      """

      Bypass.expect_once(
        bypass,
        "GET",
        "/cache/#{to_string(transaction.hash)}",
        fn conn ->
          Plug.Conn.resp(conn, 404, "Not Found")
        end
      )

      Bypass.expect_once(
        bypass,
        "POST",
        "/transactions/summary",
        fn conn ->
          Plug.Conn.resp(conn, 200, tx_interpretation_response)
        end
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary")
      assert response = json_response(request, 200)

      token_json = Enum.at(response["data"]["summaries"], 0)["summary_template_variables"]["incoming_token"]["value"]
      assert token_json["address_hash"] == to_string(token.contract_address_hash)
      assert token_json["symbol"] == token.symbol
      assert token_json["reputation"] == "ok"

      address_json = Enum.at(response["data"]["summaries"], 0)["summary_template_variables"]["rnd_address"]["value"]
      assert Map.has_key?(address_json, "ens_domain_name")
      assert address_json["hash"] == to_string(address.hash)

      Bypass.down(bypass)
    end

    test "returns no summaries for an OP Stack post-exec transaction without requesting the interpreter", %{conn: conn} do
      initial_chain_type = Application.get_env(:explorer, :chain_type)
      Application.put_env(:explorer, :chain_type, :optimism)
      on_exit(fn -> Application.put_env(:explorer, :chain_type, initial_chain_type) end)

      # no expectations are set, so any request, including the one to the cache, would fail the test
      bypass = Bypass.open()

      Application.put_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
        enabled: true,
        service_url: "http://localhost:#{bypass.port}"
      )

      transaction = :transaction |> insert(type: 0x7D, to_address: nil) |> with_block(status: :ok)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary")

      assert json_response(request, 200) == %{"success" => true, "data" => %{"summaries" => []}}
    end

    test "returns an error when the interpreter response can't be decoded", %{conn: conn} do
      bypass = Bypass.open()

      Application.put_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
        enabled: true,
        service_url: "http://localhost:#{bypass.port}"
      )

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      Bypass.expect_once(bypass, "GET", "/cache/#{to_string(transaction.hash)}", fn conn ->
        Plug.Conn.resp(conn, 404, "Not Found")
      end)

      Bypass.expect_once(bypass, "POST", "/transactions/summary", fn conn ->
        Plug.Conn.resp(conn, 200, "{not a json")
      end)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary")

      assert json_response(request, 500) == %{"error" => "Error while transaction interpreter response decoding"}

      Bypass.down(bypass)
    end

    test "success preload template variables when scam token", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      bypass = Bypass.open()

      Application.put_env(:block_scout_web, BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation,
        enabled: true,
        service_url: "http://localhost:#{bypass.port}"
      )

      transaction =
        :transaction
        |> insert()
        |> with_block(status: :ok)

      token = insert(:token)
      address = insert(:address)

      insert(:scam_badge_to_address, address_hash: token.contract_address_hash)
      insert(:scam_badge_to_address, address_hash: address.hash)

      tx_interpretation_response = """
       {
        "success": true,
        "data": {
            "summaries": [
                {
                    "summary_template": "{action_type} {outgoing_amount} {native} for {incoming_amount} {incoming_token} on {market}",
                    "summary_template_variables": {
                        "action_type": {
                            "type": "string",
                            "value": "Swap"
                        },
                        "outgoing_amount": {
                            "type": "currency",
                            "value": "0.3"
                        },
                        "incoming_amount": {
                            "type": "currency",
                            "value": "9693.997876398680187001"
                        },
                        "incoming_token": {
                            "type": "token",
                            "value": {
                                "address_hash": "#{token.contract_address_hash}"
                            }
                        },
                        "rnd_address": {
                            "type": "address",
                            "value": {
                                "hash": "#{address.hash}"
                            }
                        },
                        "market": {
                            "type": "dexTag",
                            "value": {
                                "name": "Uniswap V3",
                                "icon": "https://blockscout-content.s3.amazonaws.com/uniswap.png",
                                "url": "https://uniswap.org/?utm_source=Blockscout"
                            }
                        }
                    }
                }
            ]
        }
      }
      """

      Bypass.expect_once(
        bypass,
        "GET",
        "/cache/#{to_string(transaction.hash)}",
        fn conn ->
          Plug.Conn.resp(conn, 404, "Not Found")
        end
      )

      Bypass.expect_once(
        bypass,
        "POST",
        "/transactions/summary",
        fn conn ->
          Plug.Conn.resp(conn, 200, tx_interpretation_response)
        end
      )

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/summary")
      assert response = json_response(request, 200)

      token_json = Enum.at(response["data"]["summaries"], 0)["summary_template_variables"]["incoming_token"]["value"]
      assert token_json["address_hash"] == to_string(token.contract_address_hash)
      assert token_json["symbol"] == token.symbol
      assert token_json["reputation"] == "scam"

      address_json = Enum.at(response["data"]["summaries"], 0)["summary_template_variables"]["rnd_address"]["value"]
      assert Map.has_key?(address_json, "ens_domain_name")
      assert address_json["hash"] == to_string(address.hash)
      assert address_json["reputation"] == "scam"
      assert address_json["is_scam"] == true

      Bypass.down(bypass)
    end
  end

  if @chain_type == :eden do
    describe "eden sponsored transactions" do
      @eden_calls [
        %{"to" => "0x11f60a633dd30a8d1a26dd6e20167a9293fb4647", "value" => 1, "input" => "0xdeadbeef"},
        %{"to" => nil, "value" => 2, "input" => "0xc0ffee"}
      ]

      test "returns fee payer, calls and the sponsored transaction tag", %{conn: conn} do
        fee_payer = insert(:address)

        transaction =
          :transaction
          |> insert(type: 118, fee_payer_address_hash: fee_payer.hash, calls: @eden_calls)
          |> with_block()

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")

        assert response = json_response(request, 200)

        assert response["fee_payer"]["hash"] == Address.checksum(fee_payer.hash)

        assert response["calls"] == [
                 %{
                   "to" => Address.checksum("0x11f60a633dd30a8d1a26dd6e20167a9293fb4647"),
                   "value" => "1",
                   "input" => "0xdeadbeef"
                 },
                 %{"to" => nil, "value" => "2", "input" => "0xc0ffee"}
               ]

        assert "sponsored_transaction" in response["transaction_types"]
      end

      test "returns nil eden fields and no tag for regular transactions", %{conn: conn} do
        transaction = :transaction |> insert(type: 2) |> with_block()

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")

        assert response = json_response(request, 200)

        assert response["fee_payer"] == nil
        assert response["calls"] == nil
        refute "sponsored_transaction" in response["transaction_types"]
      end

      test "omits calls in the transactions list", %{conn: conn} do
        fee_payer = insert(:address)

        transaction =
          :transaction
          |> insert(type: 118, fee_payer_address_hash: fee_payer.hash, calls: @eden_calls)
          |> with_block()

        request = get(conn, "/api/v2/transactions")

        assert %{"items" => [item]} = json_response(request, 200)

        assert item["hash"] == to_string(transaction.hash)
        assert item["fee_payer"]["hash"] == Address.checksum(fee_payer.hash)
        assert item["calls"] == nil
        assert "sponsored_transaction" in item["transaction_types"]
      end

      test "attributes the fee state change to the fee payer instead of the sender", %{conn: conn} do
        block_before = insert(:block)
        fee_payer = insert(:address)
        recipient = insert(:address)

        transaction =
          :transaction
          |> insert(
            type: 118,
            fee_payer_address_hash: fee_payer.hash,
            calls: [%{"to" => to_string(recipient.hash), "value" => 0, "input" => "0xdeadbeef"}],
            to_address: recipient,
            gas_price: 1_000,
            value: 0
          )
          |> with_block(status: :ok, gas_used: 147)

        insert_coin_balances_before(transaction, [fee_payer, recipient], block_before)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/state-changes")

        assert response = json_response(request, 200)

        changes =
          Map.new(response["items"], fn item -> {item["address"]["hash"], item["change"]} end)

        assert changes[Address.checksum(fee_payer.hash)] == "-147000"

        refute Map.has_key?(changes, Address.checksum(transaction.from_address_hash))

        assert changes[Address.checksum(transaction.block.miner_hash)] == "147000"
      end

      test "credits every recipient of the batched calls with its own value", %{conn: conn} do
        block_before = insert(:block)
        fee_payer = insert(:address)
        recipient_a = insert(:address)
        recipient_b = insert(:address)

        transaction =
          :transaction
          |> insert(
            type: 118,
            fee_payer_address_hash: fee_payer.hash,
            calls: [
              %{"to" => to_string(recipient_a.hash), "value" => 1, "input" => "0x"},
              %{"to" => to_string(recipient_b.hash), "value" => 2, "input" => "0x"}
            ],
            to_address: recipient_a,
            value: 3,
            gas_price: 1_000
          )
          |> with_block(status: :ok, gas_used: 147)

        insert_coin_balances_before(transaction, [fee_payer, recipient_a, recipient_b], block_before)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/state-changes")

        assert response = json_response(request, 200)

        changes =
          Map.new(response["items"], fn item -> {item["address"]["hash"], item["change"]} end)

        assert changes[Address.checksum(fee_payer.hash)] == "-147000"
        assert changes[Address.checksum(transaction.from_address_hash)] == "-3"
        assert changes[Address.checksum(recipient_a.hash)] == "1"
        assert changes[Address.checksum(recipient_b.hash)] == "2"
      end

      test "sums up the batched calls sharing the same recipient", %{conn: conn} do
        block_before = insert(:block)
        fee_payer = insert(:address)
        recipient = insert(:address)

        transaction =
          :transaction
          |> insert(
            type: 118,
            fee_payer_address_hash: fee_payer.hash,
            calls: [
              %{"to" => to_string(recipient.hash), "value" => 1, "input" => "0x"},
              %{"to" => to_string(recipient.hash), "value" => 2, "input" => "0x"}
            ],
            to_address: recipient,
            value: 3,
            gas_price: 1_000
          )
          |> with_block(status: :ok, gas_used: 147)

        insert_coin_balances_before(transaction, [fee_payer, recipient], block_before)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/state-changes")

        assert response = json_response(request, 200)

        changes =
          Map.new(response["items"], fn item -> {item["address"]["hash"], item["change"]} end)

        assert changes[Address.checksum(transaction.from_address_hash)] == "-3"
        assert changes[Address.checksum(recipient.hash)] == "3"
      end

      test "credits the recipients of the calls which have no address indexed yet", %{conn: conn} do
        block_before = insert(:block)
        fee_payer = insert(:address)
        recipient_hash = "0x11f60a633dd30a8d1a26dd6e20167a9293fb4647"

        transaction =
          :transaction
          |> insert(
            type: 118,
            fee_payer_address_hash: fee_payer.hash,
            calls: [%{"to" => recipient_hash, "value" => 3, "input" => "0x"}],
            value: 3,
            gas_price: 1_000
          )
          |> with_block(status: :ok, gas_used: 147)

        insert_coin_balances_before(transaction, [fee_payer], block_before)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/state-changes")

        assert response = json_response(request, 200)

        changes =
          Map.new(response["items"], fn item -> {item["address"]["hash"], item["change"]} end)

        assert changes[Address.checksum(recipient_hash)] == "3"
      end

      test "charges the sender for both the value and the fee for regular transactions", %{conn: conn} do
        block_before = insert(:block)

        transaction =
          :transaction
          |> insert(type: 2, gas_price: 1_000, value: 3)
          |> with_block(status: :ok, gas_used: 147)

        insert_coin_balances_before(transaction, [], block_before)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}/state-changes")

        assert response = json_response(request, 200)

        changes =
          Map.new(response["items"], fn item -> {item["address"]["hash"], item["change"]} end)

        assert changes[Address.checksum(transaction.from_address_hash)] == "-147003"
        assert changes[Address.checksum(transaction.to_address_hash)] == "3"
      end
    end

    defp insert_coin_balances_before(transaction, extra_addresses, block_before) do
      [
        {transaction.from_address, transaction.from_address_hash},
        {transaction.to_address, transaction.to_address_hash},
        {transaction.block.miner, transaction.block.miner_hash}
      ]
      |> Enum.concat(Enum.map(extra_addresses, &{&1, &1.hash}))
      |> Enum.uniq_by(fn {_address, address_hash} -> address_hash end)
      |> Enum.each(fn {address, address_hash} ->
        insert(:address_coin_balance,
          address: address,
          address_hash: address_hash,
          block_number: block_before.number
        )
      end)
    end
  end

  if @chain_type == :arbitrum do
    describe "/transactions/arbitrum-batch/:batch_number_param" do
      test "returns empty list when batch has no transactions", %{conn: conn} do
        batch = insert(:arbitrum_l1_batch)

        request = get(conn, "/api/v2/transactions/arbitrum-batch/#{batch.number}")
        assert response = json_response(request, 200)
        assert response["items"] == []
        assert response["next_page_params"] == nil
      end

      test "returns transactions in the batch", %{conn: conn} do
        batch = insert(:arbitrum_l1_batch)
        transaction = :transaction |> insert() |> with_block()

        insert(:arbitrum_batch_transaction, batch_number: batch.number, transaction_hash: transaction.hash)

        request = get(conn, "/api/v2/transactions/arbitrum-batch/#{batch.number}")
        assert response = json_response(request, 200)
        assert length(response["items"]) == 1
        assert hd(response["items"])["hash"] == to_string(transaction.hash)
      end

      test "can paginate transactions in Arbitrum batch", %{conn: conn} do
        batch = insert(:arbitrum_l1_batch)
        transactions = 51 |> insert_list(:transaction) |> with_block()

        Enum.each(transactions, fn tx ->
          insert(:arbitrum_batch_transaction, batch_number: batch.number, transaction_hash: tx.hash)
        end)

        request = get(conn, "/api/v2/transactions/arbitrum-batch/#{batch.number}")
        assert response = json_response(request, 200)

        request_2nd_page =
          get(conn, "/api/v2/transactions/arbitrum-batch/#{batch.number}", response["next_page_params"])

        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, transactions)
      end

      test "returns 422 for non-integer batch_number_param", %{conn: conn} do
        request = get(conn, "/api/v2/transactions/arbitrum-batch/invalid")
        assert %{"errors" => [_]} = json_response(request, 422)
      end
    end

    # The confirmation of a transaction is the confirmation of its rollup block.
    # It comes from the table of confirmations: the row with the lowest `top` not
    # below the block.
    describe "/transactions/{transaction_hash} with Arbitrum confirmations" do
      test "shows the confirmation transaction of a transaction in a confirmed block", %{conn: conn} do
        transaction = :transaction |> insert() |> with_block()
        confirmation = insert(:arbitrum_lifecycle_transaction)
        insert(:arbitrum_rollup_block_confirmation, top: transaction.block_number, confirmation_id: confirmation.id)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")
        assert response = json_response(request, 200)
        assert response["arbitrum"]["confirmation_transaction"]["hash"] == to_string(confirmation.hash)
        assert response["arbitrum"]["status"] == "Confirmed on base"
      end

      test "shows no confirmation transaction for a transaction above the highest confirmed block", %{conn: conn} do
        transaction = :transaction |> insert() |> with_block()
        insert(:arbitrum_rollup_block_confirmation, top: transaction.block_number - 1)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")
        assert response = json_response(request, 200)
        assert is_nil(response["arbitrum"]["confirmation_transaction"]["hash"])
      end

      test "shows no confirmation transaction for a pending transaction", %{conn: conn} do
        transaction = insert(:transaction)
        insert(:arbitrum_rollup_block_confirmation, top: 1_000_000)

        request = get(conn, "/api/v2/transactions/#{transaction.hash}")
        assert response = json_response(request, 200)
        assert is_nil(response["arbitrum"]["confirmation_transaction"]["hash"])
      end
    end
  end

  describe "/transactions/{transaction_hash}/preview" do
    setup do
      bypass = Bypass.open()
      old_bens_env = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.BENS, [])
      old_metadata_env = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.Metadata, [])
      old_chain_id = Application.get_env(:block_scout_web, :chain_id)

      Application.put_env(:block_scout_web, :chain_id, 1)

      Application.put_env(
        :explorer,
        Explorer.MicroserviceInterfaces.BENS,
        Keyword.merge(old_bens_env || [],
          service_url: "http://localhost:#{bypass.port}",
          enabled: true
        )
      )

      Application.put_env(
        :explorer,
        Explorer.MicroserviceInterfaces.Metadata,
        Keyword.merge(old_metadata_env || [],
          service_url: "http://localhost:#{bypass.port}",
          enabled: true
        )
      )

      on_exit(fn ->
        Bypass.down(bypass)
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.BENS, old_bens_env)
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.Metadata, old_metadata_env)
        Application.put_env(:block_scout_web, :chain_id, old_chain_id)
      end)

      {:ok, bypass: bypass}
    end

    test "preloads ENS names when preload_ens is requested", %{conn: conn, bypass: bypass} do
      transaction = :transaction |> insert() |> with_block(status: :ok)
      from_hash = Address.checksum(transaction.from_address_hash)

      Bypass.expect_once(bypass, "POST", "/api/v1/1/addresses:batch_resolve_names", fn conn ->
        Plug.Conn.resp(conn, 200, Jason.encode!(%{"names" => %{from_hash => "preview.eth"}}))
      end)

      request =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/preview", %{"preload_ens" => "true"})

      assert %{"from" => %{"ens_domain_name" => "preview.eth"}} = json_response(request, 200)
    end

    test "preloads metadata when preload_metadata is requested", %{conn: conn, bypass: bypass} do
      transaction = :transaction |> insert() |> with_block(status: :ok)
      from_hash = Address.checksum(transaction.from_address_hash)
      to_hash = Address.checksum(transaction.to_address_hash)

      metadata_tag = %{
        "slug" => "test-1",
        "name" => "Test 1",
        "tagType" => "name",
        "ordinal" => 0,
        "meta" => Jason.encode!(%{})
      }

      Bypass.expect_once(bypass, "GET", "/api/v1/metadata", fn conn ->
        Plug.Conn.resp(
          conn,
          200,
          Jason.encode!(%{
            "addresses" => %{
              from_hash => %{"tags" => [metadata_tag]},
              to_hash => %{"tags" => [metadata_tag]}
            }
          })
        )
      end)

      request =
        get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/preview", %{"preload_metadata" => "true"})

      response = json_response(request, 200)

      assert %{"from" => %{"metadata" => %{"tags" => [%{"name" => "Test 1"}]}}} = response
      assert %{"to" => %{"metadata" => %{"tags" => [%{"name" => "Test 1"}]}}} = response
    end

    test "returns nil metadata when preload_metadata is not requested", %{conn: conn} do
      transaction = :transaction |> insert() |> with_block(status: :ok)

      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/preview")

      response = json_response(request, 200)
      assert %{"from" => %{"metadata" => nil}} = response
      assert %{"to" => %{"metadata" => nil}} = response
    end

    test "queries no microservice when neither preload is requested", %{conn: conn} do
      transaction = :transaction |> insert() |> with_block(status: :ok)

      # any request to the bypass would fail the test, since nothing is expected
      request = get(conn, "/api/v2/transactions/#{to_string(transaction.hash)}/preview")

      assert %{"from" => %{"ens_domain_name" => nil}} = json_response(request, 200)
    end
  end

  if @chain_type == :suave do
    # Inserts a Suave transaction sent to a bid contract, which is registered in
    # the `suave_bid_contracts` setting for the test. The wrapped transaction
    # fields required by the API schema are filled.
    defp insert_suave_bid_transaction(wrapped_input \\ "0x") do
      bid_contract = insert(:address)

      old_env = Application.get_env(:explorer, Transaction, [])

      Application.put_env(
        :explorer,
        Transaction,
        Keyword.merge(old_env, suave_bid_contracts: to_string(bid_contract.hash))
      )

      on_exit(fn ->
        Application.put_env(:explorer, Transaction, old_env)
      end)

      # logs are matched by the transaction position, so the transaction is collated
      transaction =
        :transaction
        |> insert(
          to_address_hash: bid_contract.hash,
          to_address: bid_contract,
          execution_node_hash: bid_contract.hash,
          wrapped_type: 0,
          wrapped_to_address_hash: bid_contract.hash,
          wrapped_input: wrapped_input,
          wrapped_hash: transaction_hash()
        )
        |> with_block()

      {bid_contract, transaction}
    end
  end
end
