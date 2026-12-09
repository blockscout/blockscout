# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.TokenControllerTest do
  use EthereumJSONRPC.Case, async: false
  use BlockScoutWeb.ConnCase
  use BlockScoutWeb.ChannelCase, async: false

  use Utils.CompileTimeEnvHelper,
    bridged_tokens_enabled: [:explorer, [Explorer.Chain.BridgedToken, :enabled]]

  import Mox
  import Ecto.Query, only: [from: 2], warn: false

  alias Explorer.{Repo, TestHelper}

  alias Explorer.Chain.{
    Address,
    Block,
    Token,
    Token.Instance,
    Token.UIMultiplierChange,
    TokenTransfer
  }

  alias Explorer.Chain.Address.CurrentTokenBalance
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Chain.Cache.Counters.TokenCountersConsolidator
  alias Explorer.Chain.Events.Subscriber

  alias Indexer.Fetcher.OnDemand.TokenInstanceMetadataRefetch,
    as: TokenInstanceMetadataRefetchOnDemand

  alias Indexer.Fetcher.OnDemand.NFTCollectionMetadataRefetch,
    as: NFTCollectionMetadataRefetchOnDemand

  @one Decimal.new("1000000000000000000")
  @two Decimal.new("2000000000000000000")

  describe "/tokens/{address_hash}" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get token", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert response = json_response(request, 200)

      compare_item(token, response)
    end

    test "burned supply is null without indexed burn address balances", %{conn: conn} do
      token = insert(:token, type: "ERC-20", total_supply: 1000)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "burn_address_balances" => nil,
               "burned_supply" => nil,
               "calculated_circulating_supply" => nil
             } = json_response(request, 200)
    end

    test "burned supply sums the burn address balances", %{conn: conn} do
      token = insert(:token, type: "ERC-20", total_supply: 1000, total_supply_updated_at_block: 10)
      insert_burn_address_balances(token, zero: {300, 10}, dead: {200, 8})

      dead_address_hash = dead_address_checksum()

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "burn_address_balances" => [
                 %{"address_hash" => "0x0000000000000000000000000000000000000000", "value" => "300"},
                 %{"address_hash" => ^dead_address_hash, "value" => "200"}
               ],
               "burned_supply" => "500",
               "calculated_circulating_supply" => "500"
             } = json_response(request, 200)
    end

    test "calculated circulating supply is null when the dead address balance is newer than total supply",
         %{conn: conn} do
      # a transfer to the dead address at block 12, after the total supply read at block 10
      token = insert(:token, type: "ERC-20", total_supply: 1000, total_supply_updated_at_block: 10)
      insert_burn_address_balances(token, zero: {300, 10}, dead: {200, 12})

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{"burned_supply" => "500", "calculated_circulating_supply" => nil} = json_response(request, 200)
    end

    test "a balance kept from an earlier block but not fetched at its latest transfer is not used", %{conn: conn} do
      # the dead address had a transfer at block 9: its row moved to block 9 and
      # still holds the block 5 value until the new balance is read
      token = insert(:token, type: "ERC-20", total_supply: 1000, total_supply_updated_at_block: 10)
      insert_burn_address_balances(token, zero: {300, 10})
      dead = insert(:address, hash: "0x000000000000000000000000000000000000dEaD")

      insert(:address_current_token_balance,
        address: dead,
        token_contract_address_hash: token.contract_address_hash,
        token_type: "ERC-20",
        value: 10,
        value_fetched_at: nil,
        block_number: 9
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "burn_address_balances" => [
                 %{"address_hash" => "0x0000000000000000000000000000000000000000", "value" => "300"}
               ],
               "burned_supply" => nil,
               "calculated_circulating_supply" => nil
             } = json_response(request, 200)
    end

    test "burned supply is null while a burn address balance is not indexed yet", %{conn: conn} do
      token = insert(:token, type: "ERC-20", total_supply: 1000, total_supply_updated_at_block: 10)
      insert_burn_address_balances(token, dead: {250, 5})

      dead_address_hash = dead_address_checksum()

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "burn_address_balances" => [
                 %{"address_hash" => ^dead_address_hash, "value" => "250"}
               ],
               "burned_supply" => nil,
               "calculated_circulating_supply" => nil
             } = json_response(request, 200)
    end

    test "an unfetched burn address balance counts as not indexed", %{conn: conn} do
      token = insert(:token, type: "ERC-20", total_supply: 1000, total_supply_updated_at_block: 10)
      insert_burn_address_balances(token, zero: {nil, 5}, dead: {250, 5})

      dead_address_hash = dead_address_checksum()

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "burn_address_balances" => [
                 %{"address_hash" => ^dead_address_hash, "value" => "250"}
               ],
               "burned_supply" => nil,
               "calculated_circulating_supply" => nil
             } = json_response(request, 200)
    end

    test "calculated circulating supply is null when the zero address balance is newer than total supply",
         %{conn: conn} do
      # a mint or burn at block 11 that the total supply read at block 10 may not include
      token = insert(:token, type: "ERC-20", total_supply: 1000, total_supply_updated_at_block: 10)
      insert_burn_address_balances(token, zero: {300, 11}, dead: {200, 5})

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{"burned_supply" => "500", "calculated_circulating_supply" => nil} = json_response(request, 200)
    end

    test "calculated circulating supply is null when total supply was never read at a known block", %{conn: conn} do
      token = insert(:token, type: "ERC-20", total_supply: 1000, total_supply_updated_at_block: nil)
      insert_burn_address_balances(token, zero: {300, 1}, dead: {200, 1})

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{"burned_supply" => "500", "calculated_circulating_supply" => nil} = json_response(request, 200)
    end

    test "burned and circulating supply stay exact beyond 28 significant digits", %{conn: conn} do
      # 10^28 + 8 and 10^28 + 5: the default Decimal context would round the sum
      token =
        insert(:token,
          type: "ERC-20",
          total_supply: Decimal.new("10000000000000000000000000008"),
          total_supply_updated_at_block: 10
        )

      insert_burn_address_balances(token,
        zero: {Decimal.new("10000000000000000000000000000"), 10},
        dead: {Decimal.new(5), 10}
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "burned_supply" => "10000000000000000000000000005",
               "calculated_circulating_supply" => "3"
             } = json_response(request, 200)
    end

    test "calculated circulating supply is null when burned supply exceeds total supply", %{conn: conn} do
      token = insert(:token, type: "ERC-20", total_supply: 100, total_supply_updated_at_block: 10)
      insert_burn_address_balances(token, zero: {300, 10}, dead: {0, 10})

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{"burned_supply" => "300", "calculated_circulating_supply" => nil} = json_response(request, 200)
    end

    test "burned supply is null for an NFT token", %{conn: conn} do
      token = insert(:token, type: "ERC-721", total_supply: 100)
      dead = insert(:address, hash: "0x000000000000000000000000000000000000dEaD")

      insert(:address_current_token_balance,
        address: dead,
        token_contract_address_hash: token.contract_address_hash,
        token_type: "ERC-721",
        value: 3
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{"burn_address_balances" => nil, "burned_supply" => nil, "calculated_circulating_supply" => nil} =
               json_response(request, 200)
    end

    test "get token without ERC-8056 support", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "ui_multiplier" => nil,
               "new_ui_multiplier" => nil,
               "ui_multiplier_effective_at" => nil
             } =
               json_response(request, 200)
    end

    test "get ERC-8056 token with a pending multiplier change", %{conn: conn} do
      token =
        insert(:token,
          ui_multiplier: Decimal.new("1000000000000000000"),
          new_ui_multiplier: Decimal.new("2000000000000000000"),
          ui_multiplier_effective_at: DateTime.add(DateTime.utc_now(), 1, :hour)
        )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{
               "ui_multiplier" => "1000000000000000000",
               "new_ui_multiplier" => "2000000000000000000"
             } = json_response(request, 200)
    end

    test "get ERC-8056 token whose scheduled multiplier change has matured", %{conn: conn} do
      # the change takes effect with no transaction on chain and no write to the
      # database: the response has to follow the clock, not the stored column
      token =
        insert(:token,
          ui_multiplier: Decimal.new("1000000000000000000"),
          new_ui_multiplier: Decimal.new("2000000000000000000"),
          ui_multiplier_effective_at: DateTime.add(DateTime.utc_now(), -1, :hour)
        )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}")

      assert %{"ui_multiplier" => "2000000000000000000"} = json_response(request, 200)
    end
  end

  describe "/tokens/{address_hash}/counters" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/counters")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/counters")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get counters", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/counters")

      assert response = json_response(request, 200)

      assert response["transfers_count"] == "0"
      assert response["token_holders_count"] == "0"
      assert response["ui_multiplier_changes_count"] == "0"
    end

    test "counts the ERC-8056 multiplier changes of the token", %{conn: conn} do
      token = insert(:token, ui_multiplier: Decimal.new("2000000000000000000"))
      block = insert(:block, number: 100)
      reorged = insert(:block, number: 101, consensus: false)

      for {block, log_index} <- [{block, 0}, {block, 1}, {reorged, 0}] do
        insert(:token_ui_multiplier_change,
          token: token,
          block: block,
          block_number: block.number,
          log_index: log_index,
          old_multiplier: Decimal.new("1000000000000000000"),
          new_multiplier: Decimal.new("2000000000000000000"),
          effective_at: ~U[2026-06-01 00:00:00.000000Z]
        )
      end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/counters")

      # the change of the reorged block is not listed, so it is not counted
      assert %{"ui_multiplier_changes_count" => "2"} = json_response(request, 200)
    end

    test "get not zero counters", %{conn: conn} do
      contract_token_address = insert(:contract_address)
      token = insert(:token, contract_address: contract_token_address)

      transaction =
        :transaction
        |> insert(to_address: contract_token_address)
        |> with_block()

      insert_list(
        3,
        :token_transfer,
        transaction: transaction,
        block: transaction.block,
        block_number: transaction.block_number,
        token_contract_address: contract_token_address
      )

      _second_page_token_balances =
        1..5
        |> Enum.map(
          &insert(
            :address_current_token_balance,
            token_contract_address_hash: token.contract_address_hash,
            value: &1 + 1000
          )
        )

      safe_block = Repo.aggregate(Block, :max, :number)
      TokenCountersConsolidator.consolidate_tokens([token.contract_address_hash], safe_block)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/counters")
      assert response = json_response(request, 200)

      assert response["transfers_count"] == "3"
      assert response["token_holders_count"] == "5"
    end
  end

  describe "/tokens/{address_hash}/transfers" do
    test "get 200 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/transfers")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get empty list", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")

      assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
    end

    test "total carries the ERC-8056 multiplier as of the transfer, not the current one", %{
      conn: conn
    } do
      # the token doubled on 2026-06-01; a transfer from before that has to keep
      # showing the multiplier its holders saw at the time
      token =
        insert(:token,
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

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")

      assert %{"items" => [%{"total" => total}]} = json_response(request, 200)
      assert total["ui_multiplier"] == "1000000000000000000"
    end

    test "check pagination", %{conn: conn} do
      token = insert(:token)

      token_transfers =
        for _ <- 0..50 do
          transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: token.contract_address
          )
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end

    test "check that same token_ids within batch squashes", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      id = 0

      insert(:token_instance,
        token_id: id,
        token_contract_address_hash: token.contract_address_hash
      )

      tt =
        for _ <- 0..50 do
          transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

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

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end

    test "check that pagination works for 721 tokens", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      token_transfers =
        for i <- 0..50 do
          transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: token.contract_address,
            token_ids: [i],
            token_type: "ERC-721"
          )
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end

    test "check that pagination works fine with 1155 batches #1 (large batch)", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")
      transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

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

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end

    test "check that pagination works fine with 1155 batches #2 some batches on the first page and one on the second",
         %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      transaction_1 = insert(:transaction, input: "0xabcd010203040506") |> with_block()

      tt_1 =
        insert(:token_transfer,
          transaction: transaction_1,
          block: transaction_1.block,
          block_number: transaction_1.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(0..24, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(0..24, fn x -> x end)
        )

      token_transfers_1 =
        for i <- 0..24 do
          %{tt_1 | token_ids: [i], amount: i}
        end

      transaction_2 = insert(:transaction, input: "0xabcd010203040506") |> with_block()

      tt_2 =
        insert(:token_transfer,
          transaction: transaction_2,
          block: transaction_2.block,
          block_number: transaction_2.block_number,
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
          transaction: transaction_2,
          block: transaction_2.block,
          block_number: transaction_2.block_number,
          token_contract_address: token.contract_address,
          token_ids: [50],
          token_type: "ERC-1155",
          amounts: [50]
        )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(
        response,
        response_2nd_page,
        token_transfers_1 ++ token_transfers_2 ++ [tt_3]
      )
    end

    test "check that pagination works fine with 1155 batches #3", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      transaction_1 = insert(:transaction, input: "0xabcd010203040506") |> with_block()

      tt_1 =
        insert(:token_transfer,
          transaction: transaction_1,
          block: transaction_1.block,
          block_number: transaction_1.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(0..24, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(0..24, fn x -> x end)
        )

      token_transfers_1 =
        for i <- 0..24 do
          %{tt_1 | token_ids: [i], amount: i}
        end

      transaction_2 = insert(:transaction, input: "0xabcd010203040506") |> with_block()

      tt_2 =
        insert(:token_transfer,
          transaction: transaction_2,
          block: transaction_2.block,
          block_number: transaction_2.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(25..50, fn x -> x end),
          token_type: "ERC-1155",
          amounts: Enum.map(25..50, fn x -> x end)
        )

      token_transfers_2 =
        for i <- 25..50 do
          %{tt_2 | token_ids: [i], amount: i}
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/transfers")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(
        response,
        response_2nd_page,
        token_transfers_1 ++ token_transfers_2
      )
    end
  end

  describe "/tokens/{address_hash}/holders" do
    test "get 200 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/holders")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/holders")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get empty list", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/holders")

      assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
    end

    test "lists the burn addresses of a fungible token and flags them", %{conn: conn} do
      token = insert(:token, type: "ERC-20")
      zero = insert(:address, hash: "0x0000000000000000000000000000000000000000")
      dead = insert(:address, hash: "0x000000000000000000000000000000000000dEaD")

      for {address, value} <- [{zero, 300}, {dead, 200}] do
        insert(:address_current_token_balance,
          address: address,
          token_contract_address_hash: token.contract_address_hash,
          token_type: "ERC-20",
          value: value
        )
      end

      holder =
        insert(:address_current_token_balance,
          token_contract_address_hash: token.contract_address_hash,
          token_type: "ERC-20",
          value: 100
        )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/holders")
      assert %{"items" => items} = json_response(request, 200)

      assert [
               {Address.checksum(zero.hash), true},
               {Address.checksum(dead.hash), true},
               {Address.checksum(holder.address_hash), false}
             ] == Enum.map(items, &{&1["address"]["hash"], &1["is_burn_address"]})
    end

    test "does not list the zero address of an NFT token", %{conn: conn} do
      token = insert(:token, type: "ERC-721")
      zero = insert(:address, hash: "0x0000000000000000000000000000000000000000")

      insert(:address_current_token_balance,
        address: zero,
        token_contract_address_hash: token.contract_address_hash,
        token_type: "ERC-721",
        value: 3
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/holders")
      assert %{"items" => []} = json_response(request, 200)
    end

    test "check pagination", %{conn: conn} do
      token = insert(:token)

      token_balances =
        for i <- 0..50 do
          insert(
            :address_current_token_balance,
            token_contract_address_hash: token.contract_address_hash,
            value: i + 1000
          )
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/holders")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/holders",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_holders_paginated_response(response, response_2nd_page, token_balances)
    end

    test "paginates holders with balances close to the uint256 maximum", %{conn: conn} do
      token = insert(:token)
      max_uint256 = Bitwise.bsl(1, 256) - 1

      token_balances =
        for offset <- 50..0//-1 do
          insert(
            :address_current_token_balance,
            token_contract_address_hash: token.contract_address_hash,
            value: max_uint256 - offset
          )
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/holders")
      assert response = json_response(request, 200)

      assert %{"value" => value} = response["next_page_params"]
      assert String.length(value) == 78

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/holders",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_holders_paginated_response(response, response_2nd_page, token_balances)
    end

    test "check pagination with the same values", %{conn: conn} do
      token = insert(:token)

      token_balances =
        for _ <- 0..50 do
          insert(
            :address_current_token_balance,
            token_contract_address_hash: token.contract_address_hash,
            value: 1000
          )
        end
        |> Enum.sort_by(fn x -> x.address_hash end, :asc)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/holders")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/holders",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_holders_paginated_response(response, response_2nd_page, token_balances)
    end
  end

  describe "/tokens/{address_hash}/ui-multiplier-changes" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/ui-multiplier-changes")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/ui-multiplier-changes")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "is empty for a token without ERC-8056 support", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/ui-multiplier-changes")

      assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
    end

    test "lists the history newest first, with the transaction and the moment of each change", %{
      conn: conn
    } do
      token = insert(:token, ui_multiplier: @two)
      block = insert(:block, number: 100, timestamp: ~U[2026-03-01 00:00:00.000000Z])
      transaction = :transaction |> insert() |> with_block(block)

      insert(:token_ui_multiplier_change,
        token: token,
        block: block,
        block_number: block.number,
        log_index: 3,
        transaction_hash: transaction.hash,
        old_multiplier: @one,
        new_multiplier: @two,
        effective_at: ~U[2026-03-05 00:00:00.000000Z]
      )

      older = insert(:block, number: 50, timestamp: ~U[2026-01-01 00:00:00.000000Z])

      insert(:token_ui_multiplier_change,
        token: token,
        block: older,
        block_number: older.number,
        log_index: 0,
        old_multiplier: @one,
        new_multiplier: @one,
        effective_at: ~U[2026-01-05 00:00:00.000000Z]
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/ui-multiplier-changes")

      assert %{"items" => [newest, oldest], "next_page_params" => nil} =
               json_response(request, 200)

      assert %{
               "block_number" => 100,
               "log_index" => 3,
               "old_multiplier" => "1000000000000000000",
               "new_multiplier" => "2000000000000000000"
             } = newest

      assert newest["block_hash"] == to_string(block.hash)
      assert newest["transaction_hash"] == to_string(transaction.hash)
      assert newest["timestamp"] == "2026-03-01T00:00:00.000000Z"
      assert newest["effective_at"] == "2026-03-05T00:00:00.000000Z"

      assert %{"block_number" => 50, "log_index" => 0, "transaction_hash" => nil} = oldest
    end

    test "keeps a change that is announced but not yet in force", %{conn: conn} do
      token = insert(:token, ui_multiplier: @one)
      block = insert(:block, number: 100)
      effective_at = DateTime.add(DateTime.utc_now(), 1, :hour)

      insert(:token_ui_multiplier_change,
        token: token,
        block: block,
        block_number: block.number,
        log_index: 0,
        old_multiplier: @one,
        new_multiplier: @two,
        effective_at: effective_at
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/ui-multiplier-changes")

      assert %{"items" => [%{"new_multiplier" => "2000000000000000000"}]} =
               json_response(request, 200)
    end

    test "leaves out a change whose block lost consensus", %{conn: conn} do
      token = insert(:token, ui_multiplier: @two)
      reorged = insert(:block, number: 100, consensus: false)

      insert(:token_ui_multiplier_change,
        token: token,
        block: reorged,
        block_number: reorged.number,
        log_index: 0,
        old_multiplier: @one,
        new_multiplier: @two,
        effective_at: ~U[2026-03-05 00:00:00.000000Z]
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/ui-multiplier-changes")

      assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
    end

    test "check pagination", %{conn: conn} do
      token = insert(:token, ui_multiplier: @two)
      block = insert(:block, number: 100)

      changes =
        for log_index <- 0..50 do
          insert(:token_ui_multiplier_change,
            token: token,
            block: block,
            block_number: block.number,
            log_index: log_index,
            old_multiplier: @one,
            new_multiplier: @two,
            effective_at: ~U[2026-03-05 00:00:00.000000Z]
          )
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/ui-multiplier-changes")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/ui-multiplier-changes",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, changes)
    end
  end

  describe "/tokens" do
    setup do
      initial_value = :persistent_term.get(:market_token_fetcher_enabled, false)
      :persistent_term.put(:market_token_fetcher_enabled, true)

      on_exit(fn ->
        :persistent_term.put(:market_token_fetcher_enabled, initial_value)
      end)
    end

    defp check_tokens_pagination(tokens, conn, additional_params \\ %{}) do
      request = get(conn, "/api/v2/tokens", additional_params)
      assert response = json_response(request, 200)

      request_2nd_page =
        get(conn, "/api/v2/tokens", additional_params |> Map.merge(response["next_page_params"]))

      assert response_2nd_page = json_response(request_2nd_page, 200)
      check_paginated_response(response, response_2nd_page, tokens)

      # by fiat_value
      tokens_ordered_by_fiat_value =
        Enum.sort(tokens, &(Decimal.compare(&1.fiat_value, &2.fiat_value) in [:eq, :lt]))

      request_ordered_by_fiat_value =
        get(
          conn,
          "/api/v2/tokens",
          additional_params |> Map.merge(%{"sort" => "fiat_value", "order" => "desc"})
        )

      assert response_ordered_by_fiat_value = json_response(request_ordered_by_fiat_value, 200)

      request_ordered_by_fiat_value_2nd_page =
        get(
          conn,
          "/api/v2/tokens",
          additional_params
          |> Map.merge(%{"sort" => "fiat_value", "order" => "desc"})
          |> Map.merge(response_ordered_by_fiat_value["next_page_params"])
        )

      assert response_ordered_by_fiat_value_2nd_page =
               json_response(request_ordered_by_fiat_value_2nd_page, 200)

      check_paginated_response(
        response_ordered_by_fiat_value,
        response_ordered_by_fiat_value_2nd_page,
        tokens_ordered_by_fiat_value
      )

      # the ascending order is the exact reverse of the descending one, the ties included
      tokens_ordered_by_fiat_value_asc = Enum.reverse(tokens_ordered_by_fiat_value)

      request_ordered_by_fiat_value_asc =
        get(
          conn,
          "/api/v2/tokens",
          additional_params |> Map.merge(%{"sort" => "fiat_value", "order" => "asc"})
        )

      assert response_ordered_by_fiat_value_asc =
               json_response(request_ordered_by_fiat_value_asc, 200)

      request_ordered_by_fiat_value_asc_2nd_page =
        get(
          conn,
          "/api/v2/tokens",
          additional_params
          |> Map.merge(%{"sort" => "fiat_value", "order" => "asc"})
          |> Map.merge(response_ordered_by_fiat_value_asc["next_page_params"])
        )

      assert response_ordered_by_fiat_value_asc_2nd_page =
               json_response(request_ordered_by_fiat_value_asc_2nd_page, 200)

      check_paginated_response(
        response_ordered_by_fiat_value_asc,
        response_ordered_by_fiat_value_asc_2nd_page,
        tokens_ordered_by_fiat_value_asc
      )

      # by holders
      tokens_ordered_by_holders = Enum.sort(tokens, &(&1.holder_count <= &2.holder_count))

      request_ordered_by_holders =
        get(
          conn,
          "/api/v2/tokens",
          additional_params |> Map.merge(%{"sort" => "holders_count", "order" => "desc"})
        )

      assert response_ordered_by_holders = json_response(request_ordered_by_holders, 200)

      request_ordered_by_holders_2nd_page =
        get(
          conn,
          "/api/v2/tokens",
          additional_params
          |> Map.merge(%{"sort" => "holders_count", "order" => "desc"})
          |> Map.merge(response_ordered_by_holders["next_page_params"])
        )

      assert response_ordered_by_holders_2nd_page =
               json_response(request_ordered_by_holders_2nd_page, 200)

      check_paginated_response(
        response_ordered_by_holders,
        response_ordered_by_holders_2nd_page,
        tokens_ordered_by_holders
      )

      tokens_ordered_by_holders_asc = Enum.reverse(tokens_ordered_by_holders)

      request_ordered_by_holders_asc =
        get(
          conn,
          "/api/v2/tokens",
          additional_params |> Map.merge(%{"sort" => "holders_count", "order" => "asc"})
        )

      assert response_ordered_by_holders_asc = json_response(request_ordered_by_holders_asc, 200)

      request_ordered_by_holders_asc_2nd_page =
        get(
          conn,
          "/api/v2/tokens",
          additional_params
          |> Map.merge(%{"sort" => "holders_count", "order" => "asc"})
          |> Map.merge(response_ordered_by_holders_asc["next_page_params"])
        )

      assert response_ordered_by_holders_asc_2nd_page =
               json_response(request_ordered_by_holders_asc_2nd_page, 200)

      check_paginated_response(
        response_ordered_by_holders_asc,
        response_ordered_by_holders_asc_2nd_page,
        tokens_ordered_by_holders_asc
      )

      :timer.sleep(200)

      # by circulating_market_cap
      tokens_ordered_by_circulating_market_cap =
        Enum.sort(tokens, &(&1.circulating_market_cap <= &2.circulating_market_cap))

      request_ordered_by_circulating_market_cap =
        get(
          conn,
          "/api/v2/tokens",
          additional_params |> Map.merge(%{"sort" => "circulating_market_cap", "order" => "desc"})
        )

      assert response_ordered_by_circulating_market_cap =
               json_response(request_ordered_by_circulating_market_cap, 200)

      request_ordered_by_circulating_market_cap_2nd_page =
        get(
          conn,
          "/api/v2/tokens",
          additional_params
          |> Map.merge(%{"sort" => "circulating_market_cap", "order" => "desc"})
          |> Map.merge(response_ordered_by_circulating_market_cap["next_page_params"])
        )

      assert response_ordered_by_circulating_market_cap_2nd_page =
               json_response(request_ordered_by_circulating_market_cap_2nd_page, 200)

      check_paginated_response(
        response_ordered_by_circulating_market_cap,
        response_ordered_by_circulating_market_cap_2nd_page,
        tokens_ordered_by_circulating_market_cap
      )

      tokens_ordered_by_circulating_market_cap_asc =
        Enum.reverse(tokens_ordered_by_circulating_market_cap)

      request_ordered_by_circulating_market_cap_asc =
        get(
          conn,
          "/api/v2/tokens",
          additional_params |> Map.merge(%{"sort" => "circulating_market_cap", "order" => "asc"})
        )

      assert response_ordered_by_circulating_market_cap_asc =
               json_response(request_ordered_by_circulating_market_cap_asc, 200)

      request_ordered_by_circulating_market_cap_asc_2nd_page =
        get(
          conn,
          "/api/v2/tokens",
          additional_params
          |> Map.merge(%{"sort" => "circulating_market_cap", "order" => "asc"})
          |> Map.merge(response_ordered_by_circulating_market_cap_asc["next_page_params"])
        )

      assert response_ordered_by_circulating_market_cap_asc_2nd_page =
               json_response(request_ordered_by_circulating_market_cap_asc_2nd_page, 200)

      check_paginated_response(
        response_ordered_by_circulating_market_cap_asc,
        response_ordered_by_circulating_market_cap_asc_2nd_page,
        tokens_ordered_by_circulating_market_cap_asc
      )
    end

    test "get empty list", %{conn: conn} do
      request = get(conn, "/api/v2/tokens")

      assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
    end

    test "accepts limit", %{conn: conn} do
      request = get(conn, "/api/v2/tokens?limit=5")

      assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
    end

    test "get token with ok reputation", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      insert(:token)

      request = conn |> put_req_cookie("show_scam_tokens", "true") |> get("/api/v2/tokens")
      response = json_response(request, 200)

      assert List.first(response["items"])["reputation"] == "ok"

      assert response == conn |> get("/api/v2/tokens") |> json_response(200)
    end

    test "get token with scam reputation", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      target_token = insert(:token)
      insert(:scam_badge_to_address, address_hash: target_token.contract_address_hash)

      request = conn |> put_req_cookie("show_scam_tokens", "true") |> get("/api/v2/tokens")
      response = json_response(request, 200)

      assert List.first(response["items"])["reputation"] == "scam"

      request = conn |> get("/api/v2/tokens")
      response = json_response(request, 200)

      assert response["items"] == []
    end

    test "get token with ok reputation with hide_scam_addresses=false", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, false)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      insert(:token)

      request = conn |> get("/api/v2/tokens")
      response = json_response(request, 200)

      assert List.first(response["items"])["reputation"] == "ok"
    end

    test "get token with scam reputation with hide_scam_addresses=false", %{conn: conn} do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, false)
      on_exit(fn -> Application.put_env(:block_scout_web, :hide_scam_addresses, init_value) end)

      target_token = insert(:token)
      insert(:scam_badge_to_address, address_hash: target_token.contract_address_hash)

      request = conn |> get("/api/v2/tokens")
      response = json_response(request, 200)

      assert List.first(response["items"])["reputation"] == "ok"
    end

    test "tokens are filtered by single type", %{conn: conn} do
      erc_20_tokens =
        for i <- 0..50 do
          insert(:token, fiat_value: i)
        end

      erc_721_tokens =
        for _i <- 0..50 do
          insert(:token, type: "ERC-721")
        end

      erc_1155_tokens =
        for _i <- 0..50 do
          insert(:token, type: "ERC-1155")
        end

      erc_404_tokens =
        for _i <- 0..50 do
          insert(:token, type: "ERC-404")
        end

      erc_7984_tokens =
        for _i <- 0..50 do
          insert(:token, type: "ERC-7984")
        end

      check_tokens_pagination(erc_20_tokens, conn, %{"type" => "ERC-20"})
      check_tokens_pagination(erc_721_tokens |> Enum.reverse(), conn, %{"type" => "ERC-721"})
      check_tokens_pagination(erc_1155_tokens |> Enum.reverse(), conn, %{"type" => "ERC-1155"})
      check_tokens_pagination(erc_404_tokens |> Enum.reverse(), conn, %{"type" => "ERC-404"})
      check_tokens_pagination(erc_7984_tokens |> Enum.reverse(), conn, %{"type" => "ERC-7984"})
    end

    test "ERC-8056 is a type of its own, kept apart from ERC-20", %{conn: conn} do
      erc_20_token = insert(:token)

      erc_8056_token =
        insert(:token, type: "ERC-8056", ui_multiplier: Decimal.new("2000000000000000000"))

      erc_20_hash = Address.checksum(erc_20_token.contract_address_hash)
      erc_8056_hash = Address.checksum(erc_8056_token.contract_address_hash)

      # asking for ERC-20 must not widen to ERC-8056
      assert %{"items" => [%{"address_hash" => ^erc_20_hash, "type" => "ERC-20"}]} =
               conn |> get("/api/v2/tokens", %{"type" => "ERC-20"}) |> json_response(200)

      assert %{"items" => [%{"address_hash" => ^erc_8056_hash, "type" => "ERC-8056"}]} =
               conn |> get("/api/v2/tokens", %{"type" => "ERC-8056"}) |> json_response(200)

      # a caller after every fungible token has to ask for both
      assert %{"items" => both} =
               conn |> get("/api/v2/tokens", %{"type" => "ERC-20,ERC-8056"}) |> json_response(200)

      assert both |> Enum.map(& &1["address_hash"]) |> Enum.sort() ==
               Enum.sort([erc_20_hash, erc_8056_hash])
    end

    test "tokens are filtered by multiple type", %{conn: conn} do
      erc_20_tokens =
        for i <- 11..36 do
          insert(:token, fiat_value: i)
        end

      erc_721_tokens =
        for _i <- 0..25 do
          insert(:token, type: "ERC-721")
        end

      erc_1155_tokens =
        for _i <- 0..24 do
          insert(:token, type: "ERC-1155")
        end

      erc_404_tokens =
        for _i <- 0..24 do
          insert(:token, type: "ERC-404")
        end

      erc_7984_tokens =
        for _i <- 0..24 do
          insert(:token, type: "ERC-7984")
        end

      check_tokens_pagination(
        erc_721_tokens |> Kernel.++(erc_1155_tokens) |> Enum.reverse(),
        conn,
        %{
          "type" => "ERC-1155,ERC-721"
        }
      )

      check_tokens_pagination(
        erc_1155_tokens |> Enum.reverse() |> Kernel.++(erc_20_tokens),
        conn,
        %{
          "type" => "[erc-20,ERC-1155]"
        }
      )

      check_tokens_pagination(
        erc_404_tokens |> Enum.reverse() |> Kernel.++(erc_20_tokens),
        conn,
        %{
          "type" => "[erc-20,ERC-404]"
        }
      )

      check_tokens_pagination(
        erc_7984_tokens |> Enum.reverse() |> Kernel.++(erc_20_tokens),
        conn,
        %{
          "type" => "[erc-20,ERC-7984]"
        }
      )
    end

    test "sorting by fiat_value", %{conn: conn} do
      tokens =
        for i <- 0..50 do
          insert(:token, fiat_value: i)
        end

      check_tokens_pagination(tokens, conn)
    end

    # these tests that tokens paginates by each parameter separately and by any combination of them
    test "pagination by address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token, name: nil)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by name", %{conn: conn} do
      named_token = insert(:token, holder_count: 0)
      empty_named_token = insert(:token, name: "", holder_count: 0)

      tokens =
        for i <- 1..49 do
          insert(:token, holder_count: i)
        end

      tokens = [named_token, empty_named_token | tokens]

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by holders", %{conn: conn} do
      tokens =
        for i <- 0..50 do
          insert(:token, holder_count: i, name: nil)
        end

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap", %{conn: conn} do
      tokens =
        for i <- 0..50 do
          insert(:token, circulating_market_cap: i, name: nil)
        end

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by name and address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by holders and address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token, holder_count: 1, name: nil)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap and address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token, circulating_market_cap: 1, name: nil)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by holders and name", %{conn: conn} do
      tokens =
        for i <- 1..51 do
          insert(:token, holder_count: 1, name: List.to_string([i]))
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap and name", %{conn: conn} do
      tokens =
        for i <- 1..51 do
          insert(:token, circulating_market_cap: 1, name: List.to_string([i]))
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap and holders", %{conn: conn} do
      tokens =
        for i <- 0..50 do
          insert(:token, circulating_market_cap: 1, holder_count: i, name: nil)
        end

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by holders, name and address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token, holder_count: 1)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap, name and address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token, circulating_market_cap: 1)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap, holders and address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token, circulating_market_cap: 1, holder_count: 1, name: nil)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap, holders and name", %{conn: conn} do
      tokens =
        for i <- 1..51 do
          insert(:token, circulating_market_cap: 1, holder_count: 1, name: List.to_string([i]))
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "pagination by circulating_market_cap, holders, name and address", %{conn: conn} do
      tokens =
        for _i <- 0..50 do
          insert(:token, holder_count: 1, circulating_market_cap: 1)
        end
        |> Enum.reverse()

      check_tokens_pagination(tokens, conn)
    end

    test "check nil", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens")

      assert %{"items" => [token_json], "next_page_params" => nil} = json_response(request, 200)

      compare_item(token, token_json)
    end
  end

  describe "/tokens read in two parts by market data" do
    setup do
      initial_fetcher_enabled = :persistent_term.get(:market_token_fetcher_enabled, false)
      :persistent_term.put(:market_token_fetcher_enabled, true)

      initial_hide_scam_addresses = Application.get_env(:block_scout_web, :hide_scam_addresses)
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)

      on_exit(fn ->
        :persistent_term.put(:market_token_fetcher_enabled, initial_fetcher_enabled)
        Application.put_env(:block_scout_web, :hide_scam_addresses, initial_hide_scam_addresses)
        set_tokens_list_indexes_finished(false)
      end)

      # Every combination of the market columns, with ties in each sorted column,
      # so that the pages cross from one part of the list to the other.
      tokens =
        for i <- 0..41 do
          {circulating_market_cap, fiat_value} =
            case rem(i, 6) do
              1 -> {div(i, 12) * 100, nil}
              3 -> {nil, div(i, 12) + 1}
              5 -> {div(i, 12) * 100, div(i, 18) + 1}
              _ -> {nil, nil}
            end

          insert(:token,
            circulating_market_cap: circulating_market_cap,
            fiat_value: fiat_value,
            holder_count: Enum.at([nil, 0, 1, 1, 5], rem(i, 5)),
            name: Enum.at([nil, "Alpha", "Beta", "Beta", "", "Gamma", "Alpha"], rem(i, 7)),
            type: Enum.at(["ERC-20", "ERC-721"], rem(i, 2))
          )
        end

      for token <- [Enum.at(tokens, 0), Enum.at(tokens, 5)] do
        insert(:scam_badge_to_address, address_hash: token.contract_address_hash)
      end

      :ok
    end

    for {sort, order} <- [
          {nil, nil},
          {"fiat_value", "desc"},
          {"fiat_value", "asc"},
          {"holders_count", "desc"},
          {"holders_count", "asc"},
          {"circulating_market_cap", "desc"},
          {"circulating_market_cap", "asc"}
        ],
        {type, tokens_count} <- [{nil, 40}, {"ERC-20", 20}] do
      test "lists the same tokens in the same order as a single query, sort=#{sort} order=#{order} type=#{type}", %{
        conn: conn
      } do
        params =
          %{"limit" => "7", "sort" => unquote(sort), "order" => unquote(order), "type" => unquote(type)}
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        set_tokens_list_indexes_finished(false)
        single_query_list = all_tokens_list_address_hashes(conn, params)

        set_tokens_list_indexes_finished(true)

        assert BackgroundMigrations.get_heavy_indexes_create_tokens_no_market_data_holder_count_name_hash_index_finished()

        assert BackgroundMigrations.get_heavy_indexes_create_tokens_market_data_partial_index_finished()

        assert Enum.count(single_query_list) == unquote(tokens_count)
        assert Enum.uniq(single_query_list) == single_query_list
        assert all_tokens_list_address_hashes(conn, params) == single_query_list
      end
    end

    test "returns the scam tokens with their reputation when asked to show them", %{conn: conn} do
      set_tokens_list_indexes_finished(true)

      response =
        conn |> put_req_cookie("show_scam_tokens", "true") |> get("/api/v2/tokens") |> json_response(200)

      assert Enum.count(response["items"]) == 42
      assert response["items"] |> Enum.frequencies_by(& &1["reputation"]) == %{"ok" => 40, "scam" => 2}
    end

    defp set_tokens_list_indexes_finished(finished?) do
      BackgroundMigrations.set_heavy_indexes_create_tokens_no_market_data_holder_count_name_hash_index_finished(
        finished?
      )

      BackgroundMigrations.set_heavy_indexes_create_tokens_market_data_partial_index_finished(finished?)
    end

    defp all_tokens_list_address_hashes(conn, params, address_hashes \\ []) do
      response = conn |> get("/api/v2/tokens", params) |> json_response(200)
      address_hashes = address_hashes ++ Enum.map(response["items"], & &1["address_hash"])

      case response["next_page_params"] do
        nil -> address_hashes
        next_page_params -> all_tokens_list_address_hashes(conn, Map.merge(params, next_page_params), address_hashes)
      end
    end
  end

  describe "/tokens/{address_hash}/instances" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/instances")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get empty list", %{conn: conn} do
      token = insert(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances")

      assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
    end

    test "get instances list", %{conn: conn} do
      token = insert(:token)

      for _ <- 0..50 do
        insert(:token_instance)
      end

      instances =
        for _ <- 0..50 do
          insert(:token_instance, token_contract_address_hash: token.contract_address_hash)
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address_hash}/instances",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, instances)
    end

    test "paginates instances with token ids close to the uint256 maximum", %{conn: conn} do
      token = insert(:token, type: "ERC-721")
      max_uint256 = Bitwise.bsl(1, 256) - 1

      instances =
        for offset <- 50..0//-1 do
          insert(:token_instance,
            token_contract_address_hash: token.contract_address_hash,
            token_id: max_uint256 - offset
          )
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances")
      assert response = json_response(request, 200)

      assert %{"unique_token" => unique_token} = response["next_page_params"]
      assert unique_token |> to_string() |> String.length() == 78

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address_hash}/instances",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, instances)
    end

    test "get instances list by holder erc-721", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      insert_list(51, :token_instance, token_contract_address_hash: token.contract_address_hash)

      address = insert(:address, contract_code: Enum.random([nil, "0x010101"]))

      insert_list(51, :token_instance)

      token_instances =
        for _ <- 0..50 do
          insert(:token_instance,
            owner_address_hash: address.hash,
            token_contract_address_hash: token.contract_address_hash
          )
          |> Repo.preload([:token, :owner])
        end

      filter = %{"holder_address_hash" => to_string(address.hash)}

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances", filter)
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address_hash}/instances",
          Map.merge(response["next_page_params"], filter)
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_instances)
    end

    test "get instances list by holder erc-1155", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      insert_list(51, :token_instance, token_contract_address_hash: token.contract_address_hash)

      address = insert(:address, contract_code: Enum.random([nil, "0x010101"]))

      insert_list(51, :token_instance)

      token_instances =
        for _ <- 0..50 do
          ti =
            insert(:token_instance,
              token_contract_address_hash: token.contract_address_hash
            )
            |> Repo.preload([:token])

          current_token_balance =
            insert(:address_current_token_balance_with_token_id_and_fixed_token_type,
              address: address,
              token_type: "ERC-1155",
              token_id: ti.token_id,
              token_contract_address_hash: token.contract_address_hash,
              value: Enum.random(1..2)
            )

          %{ti | current_token_balance: current_token_balance, owner: address}
        end

      filter = %{"holder_address_hash" => to_string(address.hash)}

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances", filter)
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address_hash}/instances",
          Map.merge(response["next_page_params"], filter)
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_instances)
    end
  end

  describe "/tokens/{address_hash}/instances/{token_id}" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/12")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/instances/12")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get token instance by token id", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      for _ <- 0..50 do
        insert(:token_instance, token_id: 0)
      end

      transaction =
        :transaction
        |> insert()
        |> with_block()

      instance =
        insert(:token_instance,
          token_id: 0,
          token_contract_address_hash: token.contract_address_hash,
          skip_metadata_url: true
        )

      _transfer =
        insert(:token_transfer,
          token_contract_address: token.contract_address,
          transaction: transaction,
          token_ids: [0],
          token_type: "ERC-721"
        )

      for _ <- 1..50 do
        insert(:token_instance, token_contract_address_hash: token.contract_address_hash)
      end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0")

      assert data = json_response(request, 200)
      assert compare_item(instance, data)
      assert Address.checksum(instance.owner_address_hash) == data["owner"]["hash"]
      assert data["token"]["address_hash"] == Address.checksum(token.contract_address_hash)
      assert data["token"]["type"] == token.type
    end

    test "get 404 on token instance which is not presented in DB", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    # https://github.com/blockscout/blockscout/issues/9906
    test "regression for #9906", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      insert(:token_instance,
        token_id: 0,
        token_contract_address_hash: token.contract_address_hash,
        skip_metadata_url: true,
        metadata: %{
          "image_url" => "ipfs://QmTQBtvkCQKnxbUejwYHrs2G74JR2qFwxPUqRb3BQ6BM3S/gm%20gm%20feelin%20blue%204k.png"
        }
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0")

      assert %{
               "image_url" =>
                 "https://ipfs.io/ipfs/QmTQBtvkCQKnxbUejwYHrs2G74JR2qFwxPUqRb3BQ6BM3S/gm%20gm%20feelin%20blue%204k.png"
             } = json_response(request, 200)
    end

    # https://github.com/blockscout/blockscout/issues/11149
    test "regression for #11149", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      old_env = Application.get_env(:indexer, :ipfs)

      public_ipfs_gateway = "https://ipfs_custom.io/ipfs"

      Application.put_env(
        :indexer,
        :ipfs,
        Keyword.merge(old_env,
          gateway_url_param_key: "secret_key",
          gateway_url_param_value: "secret_value",
          gateway_url_param_location: :query,
          gateway_url: "http://localhost/",
          public_gateway_url: public_ipfs_gateway
        )
      )

      insert(:token_instance,
        token_id: 0,
        token_contract_address_hash: token.contract_address_hash,
        skip_metadata_url: true,
        metadata: %{
          "image_url" => "ipfs://QmTQBtvkCQKnxbUejwYHrs2G74JR2qFwxPUqRb3BQ6BM3S/123.png"
        }
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0")

      assert %{
               "image_url" => "https://ipfs_custom.io/ipfs/QmTQBtvkCQKnxbUejwYHrs2G74JR2qFwxPUqRb3BQ6BM3S/123.png"
             } = json_response(request, 200)

      Application.put_env(:indexer, :ipfs, old_env)
    end

    test "metadata dropped on token uri on demand filler", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      insert(:token_instance,
        token_id: 0,
        token_contract_address_hash: token.contract_address_hash,
        metadata: %{"awesome" => "metadata"}
      )

      encoded_url_1 =
        "0x" <>
          (ABI.TypeEncoder.encode(["http://240.0.0.0/api/metadata.json"], %ABI.FunctionSelector{
             function: nil,
             types: [
               :string
             ]
           })
           |> Base.encode16(case: :lower))

      token_contract_address_hash_string = to_string(token.contract_address_hash)

      expect(
        EthereumJSONRPC.Mox,
        :json_rpc,
        fn [
             %{
               id: id_1,
               jsonrpc: "2.0",
               method: "eth_call",
               params: [
                 %{
                   data: "0xc87b56dd0000000000000000000000000000000000000000000000000000000000000000",
                   to: ^token_contract_address_hash_string
                 },
                 "latest"
               ]
             }
           ],
           _options ->
          {:ok, [%{id: id_1, jsonrpc: "2.0", result: encoded_url_1}]}
        end
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0")

      assert data = json_response(request, 200)
      assert data["metadata"] == nil

      instance = Repo.one(Instance)
      assert instance.metadata == nil
      assert instance.error == "blacklist"
      assert instance.skip_metadata_url == false
    end

    test "preloads ENS and metadata for owner address", %{conn: conn} do
      owner = insert(:address)
      token = insert(:token, type: "ERC-721")

      insert(:token_instance,
        token_id: 0,
        token_contract_address_hash: token.contract_address_hash,
        owner_address_hash: owner.hash,
        skip_metadata_url: true
      )

      bypass = Bypass.open()

      old_tesla_adapter = Application.get_env(:tesla, :adapter)
      old_chain_id = Application.get_env(:block_scout_web, :chain_id)
      old_env_bens = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.BENS)
      old_env_metadata = Application.get_env(:explorer, Explorer.MicroserviceInterfaces.Metadata)

      on_exit(fn ->
        Application.put_env(:tesla, :adapter, old_tesla_adapter)
        Application.put_env(:block_scout_web, :chain_id, old_chain_id)
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.BENS, old_env_bens)
        Application.put_env(:explorer, Explorer.MicroserviceInterfaces.Metadata, old_env_metadata)
        Bypass.down(bypass)
      end)

      Application.put_env(:tesla, :adapter, Tesla.Adapter.Mint)

      chain_id = 1
      Application.put_env(:block_scout_web, :chain_id, chain_id)

      Application.put_env(:explorer, Explorer.MicroserviceInterfaces.BENS,
        service_url: "http://localhost:#{bypass.port}",
        enabled: true
      )

      Application.put_env(:explorer, Explorer.MicroserviceInterfaces.Metadata,
        service_url: "http://localhost:#{bypass.port}",
        enabled: true
      )

      owner_hash_string = Address.checksum(owner.hash)

      Bypass.expect_once(
        bypass,
        "POST",
        "api/v1/#{chain_id}/addresses:batch_resolve_names",
        fn conn ->
          Plug.Conn.resp(
            conn,
            200,
            Utils.JSON.encode!(%{"names" => %{owner_hash_string => "owner.eth"}})
          )
        end
      )

      Bypass.expect_once(bypass, "GET", "api/v1/metadata", fn conn ->
        Plug.Conn.resp(
          conn,
          200,
          Utils.JSON.encode!(%{
            "addresses" => %{
              owner_hash_string => %{
                "tags" => [
                  %{
                    "name" => "Known Address",
                    "ordinal" => 0,
                    "slug" => "known-address",
                    "tagType" => "generic",
                    "meta" => "{}"
                  }
                ]
              }
            }
          })
        )
      end)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0")

      assert data = json_response(request, 200)
      assert data["owner"]["ens_domain_name"] == "owner.eth"

      assert data["owner"]["metadata"] == %{
               "tags" => [
                 %{
                   "name" => "Known Address",
                   "ordinal" => 0,
                   "slug" => "known-address",
                   "tagType" => "generic",
                   "meta" => %{}
                 }
               ]
             }
    end
  end

  describe "/tokens/{address_hash}/instances/{token_id}/transfers" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/12/transfers")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/instances/12/transfers")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get token transfers by instance", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      for _ <- 0..50 do
        insert(:token_instance, token_id: 0)
      end

      id = :rand.uniform(1_000_000)

      transaction =
        :transaction
        |> insert(input: "0xabcd010203040506")
        |> with_block()

      insert(:token_instance,
        token_id: id,
        token_contract_address_hash: token.contract_address_hash
      )

      insert_list(100, :token_transfer,
        token_contract_address: token.contract_address,
        transaction: transaction,
        token_ids: [id + 1],
        token_type: "ERC-1155",
        amounts: [1]
      )

      transfers_0 =
        insert_list(26, :token_transfer,
          token_contract_address: token.contract_address,
          transaction: transaction,
          token_ids: [id, id + 1],
          token_type: "ERC-1155",
          amounts: [1, 2]
        )

      transfers_1 =
        for _ <- 26..50 do
          transaction =
            :transaction
            |> insert(input: "0xabcd010203040506")
            |> with_block()

          insert(:token_transfer,
            token_contract_address: token.contract_address,
            transaction: transaction,
            token_ids: [id],
            token_type: "ERC-1155"
          )
        end

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances/#{id}/transfers")

      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address_hash}/instances/#{id}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)
      check_paginated_response(response, response_2nd_page, transfers_0 ++ transfers_1)
    end

    test "check that pagination works for 404 tokens", %{conn: conn} do
      token = insert(:token, type: "ERC-404")

      for _ <- 0..50 do
        insert(:token_instance, token_id: 0)
      end

      id = :rand.uniform(1_000_000)

      transaction =
        :transaction
        |> insert(input: "0xabcd010203040506")
        |> with_block()

      insert(:token_instance,
        token_id: id,
        token_contract_address_hash: token.contract_address_hash
      )

      insert_list(100, :token_transfer,
        token_contract_address: token.contract_address,
        transaction: transaction,
        token_ids: [id + 1],
        token_type: "ERC-404",
        amounts: [1]
      )

      transfers_0 =
        insert_list(26, :token_transfer,
          token_contract_address: token.contract_address,
          transaction: transaction,
          token_ids: [id, id + 1],
          token_type: "ERC-404",
          amounts: [1, 2]
        )

      transfers_1 =
        for _ <- 26..50 do
          transaction =
            :transaction
            |> insert(input: "0xabcd010203040506")
            |> with_block()

          insert(:token_transfer,
            token_contract_address: token.contract_address,
            transaction: transaction,
            token_ids: [id],
            token_type: "ERC-404"
          )
        end

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances/#{id}/transfers")

      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address_hash}/instances/#{id}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)
      check_paginated_response(response, response_2nd_page, transfers_0 ++ transfers_1)
    end

    test "check that pagination works for 721 tokens", %{conn: conn} do
      token = insert(:token, type: "ERC-721")
      id = 0

      insert(:token_instance,
        token_id: id,
        token_contract_address_hash: token.contract_address_hash
      )

      token_transfers =
        for _i <- 0..50 do
          transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: token.contract_address,
            token_ids: [id],
            token_type: "ERC-721"
          )
        end

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/#{id}/transfers")

      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{id}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end

    test "check that same token_ids within batch squashes", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      id = 0

      insert(:token_instance,
        token_id: id,
        token_contract_address_hash: token.contract_address_hash
      )

      transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

      tt =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token_contract_address: token.contract_address,
          token_ids: Enum.map(0..50, fn _x -> id end),
          token_type: "ERC-1155",
          amounts: Enum.map(0..50, fn x -> x end)
        )

      token_transfer = %{tt | token_ids: [id], amount: Decimal.new(1275)}

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/#{id}/transfers")

      assert %{"next_page_params" => nil, "items" => [item]} = json_response(request, 200)
      compare_item(token_transfer, item)
    end

    test "check that pagination works fine with 1155 batches #1 (51 batch with twice repeated id. Repeated id squashed into one element)",
         %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      id = 0
      amount = 101

      insert(:token_instance,
        token_id: id,
        token_contract_address_hash: token.contract_address_hash
      )

      transaction = insert(:transaction, input: "0xabcd010203040506") |> with_block()

      tt =
        for _ <- 0..50 do
          insert(:token_transfer,
            transaction: transaction,
            block: transaction.block,
            block_number: transaction.block_number,
            token_contract_address: token.contract_address,
            token_ids: Enum.map(0..50, fn x -> x end) ++ [id],
            token_type: "ERC-1155",
            amounts: Enum.map(1..51, fn x -> x end) ++ [amount]
          )
        end

      token_transfers =
        for i <- tt do
          %{i | token_ids: [id], amount: amount + 1}
        end

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/#{id}/transfers")

      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{id}/transfers",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_paginated_response(response, response_2nd_page, token_transfers)
    end
  end

  describe "/tokens/{address_hash}/instances/{token_id}/holders" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/12/holders")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/instances/12/holders")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get 422 on invalid id", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances/123ab/holders")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^-?([1-9][0-9]*|0)$/",
                   "source" => %{"pointer" => "/token_id_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "get token transfers by instance", %{conn: conn} do
      token = insert(:token, type: "ERC-1155")

      id = :rand.uniform(1_000_000)

      insert(:token_instance,
        token_id: id - 1,
        token_contract_address_hash: token.contract_address_hash
      )

      insert(
        :address_current_token_balance,
        token_contract_address_hash: token.contract_address_hash,
        value: 1000,
        token_id: id - 1
      )

      insert(:token_instance,
        token_id: id,
        token_contract_address_hash: token.contract_address_hash
      )

      token_balances =
        for i <- 0..50 do
          insert(
            :address_current_token_balance_with_token_id,
            token_contract_address_hash: token.contract_address_hash,
            value: i + 1000,
            token_id: id
          )
        end

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/#{id}/holders")
      assert response = json_response(request, 200)

      request_2nd_page =
        get(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{id}/holders",
          response["next_page_params"]
        )

      assert response_2nd_page = json_response(request_2nd_page, 200)

      check_holders_paginated_response(response, response_2nd_page, token_balances)
    end
  end

  describe "/tokens/{address_hash}/instances/{token_id}/transfers-count" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/12/transfers-count")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/instances/12/transfers-count")

      assert %{
               "errors" => [
                 %{
                   "detail" => "Invalid format. Expected ~r/^0x([A-Fa-f0-9]{40})$/",
                   "source" => %{"pointer" => "/address_hash_param"},
                   "title" => "Invalid value"
                 }
               ]
             } = json_response(request, 422)
    end

    test "receive 0 count", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      insert(:token_instance,
        token_id: 0,
        token_contract_address_hash: token.contract_address_hash
      )

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0/transfers-count")

      assert %{"transfers_count" => 0} = json_response(request, 200)
    end

    test "get count > 0", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      for _ <- 0..50 do
        insert(:token_instance, token_id: 0)
      end

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(:token_instance,
        token_id: 0,
        token_contract_address_hash: token.contract_address_hash
      )

      count = :rand.uniform(1000)

      insert_list(count, :token_transfer,
        token_contract_address: token.contract_address,
        transaction: transaction,
        token_ids: [0],
        token_type: "ERC-721"
      )

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0/transfers-count")

      assert %{"transfers_count" => ^count} = json_response(request, 200)
    end
  end

  describe "/tokens/{address_hash}/instances/{token_id}/refetch-metadata" do
    setup :set_mox_from_context

    setup :verify_on_exit!

    setup %{json_rpc_named_arguments: json_rpc_named_arguments} do
      original_config = :persistent_term.get(:rate_limit_config)
      old_recaptcha_env = Application.get_env(:block_scout_web, :recaptcha)
      original_api_rate_limit = Application.get_env(:block_scout_web, :api_rate_limit)

      v2_secret_key = "v2_secret_key"
      v3_secret_key = "v3_secret_key"

      Application.put_env(:block_scout_web, :recaptcha,
        v2_secret_key: v2_secret_key,
        v3_secret_key: v3_secret_key,
        is_disabled: false
      )

      mocked_json_rpc_named_arguments =
        Keyword.put(json_rpc_named_arguments, :transport, EthereumJSONRPC.Mox)

      start_supervised!({Task.Supervisor, name: Indexer.TaskSupervisor})

      start_supervised!(
        {TokenInstanceMetadataRefetchOnDemand,
         [mocked_json_rpc_named_arguments, [name: TokenInstanceMetadataRefetchOnDemand]]}
      )

      %{json_rpc_named_arguments: mocked_json_rpc_named_arguments}

      Subscriber.to(:fetched_token_instance_metadata, :on_demand)
      Subscriber.to(:not_fetched_token_instance_metadata, :on_demand)

      Application.put_env(
        :block_scout_web,
        :api_rate_limit,
        Keyword.put(original_api_rate_limit, :disabled, false)
      )

      config = %{
        static_match: %{},
        wildcard_match: %{},
        parametrized_match: %{
          ["api", "v2", "tokens", ":param", "instances", ":param", "refetch-metadata"] => %{
            ip: %{period: 3_600_000, limit: 1},
            recaptcha_to_bypass_429: true,
            bypass_token_scope: "token_instance_refetch_metadata",
            bucket_key_prefix: "api/v2/tokens/:param/instances/:param/refetch-metadata_",
            isolate_rate_limit?: true
          }
        }
      }

      :persistent_term.put(:rate_limit_config, config)

      on_exit(fn ->
        :persistent_term.put(:rate_limit_config, original_config)
        Application.put_env(:block_scout_web, :recaptcha, old_recaptcha_env)
        Application.put_env(:block_scout_web, :api_rate_limit, original_api_rate_limit)
        :ets.delete_all_objects(BlockScoutWeb.RateLimit.Hammer.ETS)
      end)

      {:ok, %{v2_secret_key: v2_secret_key, v3_secret_key: v3_secret_key}}
    end

    test "token instance metadata on-demand re-fetcher is called; recaptcha is required after rate limit is exceeded",
         %{conn: conn, v2_secret_key: v2_secret_key} do
      token = insert(:token, type: "ERC-721")
      token_id = 1

      insert(:token_instance,
        token_id: token_id,
        token_contract_address_hash: token.contract_address_hash,
        metadata: %{}
      )

      metadata = %{"name" => "Super Token"}
      url = "http://metadata.endpoint.com"
      token_contract_address_hash_string = to_string(token.contract_address_hash)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      token_instance_success_metadata_expectation(url, metadata)

      topic = "token_instances:#{token_contract_address_hash_string}"

      {:ok, _reply, _socket} =
        BlockScoutWeb.V2.UserSocket
        |> socket("no_id", %{})
        |> subscribe_and_join(topic)

      request =
        patch(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, ^metadata]}
      )

      token_id_string = to_string(token_id)

      assert_receive %Phoenix.Socket.Message{
                       payload: %{token_id: ^token_id_string, fetched_metadata: ^metadata},
                       event: "fetched_token_instance_metadata",
                       topic: ^topic
                     },
                     :timer.seconds(1)

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address_hash
        )

      assert(token_instance_from_db)
      assert token_instance_from_db.metadata == metadata

      expected_body = "secret=#{v2_secret_key}&response=123"

      token_instance_success_metadata_expectation_with_req_body(expected_body)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      token_instance_success_metadata_expectation(url, metadata)

      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert json_response(request, 429)

      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> put_req_header("recaptcha-v2-response", "123")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, ^metadata]}
      )

      token_id_string = to_string(token_id)

      assert_receive %Phoenix.Socket.Message{
                       payload: %{token_id: ^token_id_string, fetched_metadata: ^metadata},
                       event: "fetched_token_instance_metadata",
                       topic: ^topic
                     },
                     :timer.seconds(1)

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address_hash
        )

      assert(token_instance_from_db)
      assert token_instance_from_db.metadata == metadata
    end

    test "don't fetch token instance metadata for non-existent token instance", %{
      conn: conn,
      v2_secret_key: _v2_secret_key
    } do
      token = insert(:token, type: "ERC-721")
      token_id = 0

      insert(:token_instance,
        token_id: token_id,
        token_contract_address_hash: token.contract_address_hash
      )

      request =
        patch(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/1/refetch-metadata",
          %{}
        )

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "fetch token instance metadata for existing token instance with no metadata", %{
      conn: conn
    } do
      token = insert(:token, type: "ERC-721")
      token_id = 1

      insert(:token_instance,
        token_id: token_id,
        token_contract_address_hash: token.contract_address_hash,
        metadata: nil
      )

      metadata = %{"name" => "Super Token"}
      url = "http://metadata.endpoint.com"
      token_contract_address_hash_string = to_string(token.contract_address_hash)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      token_instance_success_metadata_expectation(url, metadata)

      topic = "token_instances:#{token_contract_address_hash_string}"

      {:ok, _reply, _socket} =
        BlockScoutWeb.V2.UserSocket
        |> socket("no_id", %{})
        |> subscribe_and_join(topic)

      request =
        patch(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, ^metadata]}
      )

      token_id_string = to_string(token_id)

      assert_receive %Phoenix.Socket.Message{
                       payload: %{token_id: ^token_id_string, fetched_metadata: ^metadata},
                       event: "fetched_token_instance_metadata",
                       topic: ^topic
                     },
                     :timer.seconds(1)

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address_hash
        )

      assert(token_instance_from_db)
      assert token_instance_from_db.metadata == metadata
    end

    test "emit not_fetched_token_instance_metadata event when fetching token instance metadata fails",
         %{
           conn: conn
         } do
      token = insert(:token, type: "ERC-721")
      token_id = 1

      insert(:token_instance,
        token_id: token_id,
        token_contract_address_hash: token.contract_address_hash,
        metadata: nil
      )

      url = "http://metadata.endpoint.com"
      token_contract_address_hash_string = to_string(token.contract_address_hash)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      Tesla.Test.expect_tesla_call(
        times: 1,
        returns: fn %{url: ^url}, _opts ->
          {:ok,
           %Tesla.Env{
             status: 500,
             body: "Error"
           }}
        end
      )

      topic = "token_instances:#{token_contract_address_hash_string}"

      {:ok, _reply, _socket} =
        BlockScoutWeb.V2.UserSocket
        |> socket("no_id", %{})
        |> subscribe_and_join(topic)

      request =
        patch(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{
            "recaptcha_response" => "123"
          }
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :not_fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, "error"]}
      )

      token_id_string = to_string(token_id)

      assert_receive %Phoenix.Socket.Message{
                       payload: %{token_id: ^token_id_string, reason: "error"},
                       event: "not_fetched_token_instance_metadata",
                       topic: ^topic
                     },
                     :timer.seconds(1)

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address_hash
        )

      assert(token_instance_from_db)
      assert is_nil(token_instance_from_db.metadata)
    end

    test "fetch token instance metadata using scoped bypass api key", %{conn: conn} do
      # Configure scoped bypass api key for this test
      old_recaptcha_env = Application.get_env(:block_scout_web, :recaptcha)
      scoped_bypass_token = "test_scoped_token_123"

      Application.put_env(
        :block_scout_web,
        :recaptcha,
        Keyword.merge(old_recaptcha_env,
          scoped_bypass_tokens: [
            token_instance_refetch_metadata: scoped_bypass_token
          ]
        )
      )

      on_exit(fn ->
        Application.put_env(:block_scout_web, :recaptcha, old_recaptcha_env)
      end)

      token = insert(:token, type: "ERC-721")
      token_id = 1

      insert(:token_instance,
        token_id: token_id,
        token_contract_address_hash: token.contract_address_hash,
        metadata: %{}
      )

      metadata = %{"name" => "Super Token"}
      url = "http://metadata.endpoint.com"
      token_contract_address_hash_string = to_string(token.contract_address_hash)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      token_instance_success_metadata_expectation(url, metadata)

      topic = "token_instances:#{token_contract_address_hash_string}"

      {:ok, _reply, _socket} =
        BlockScoutWeb.V2.UserSocket
        |> socket("no_id", %{})
        |> subscribe_and_join(topic)

      request =
        patch(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata?scoped_recaptcha_bypass_token=#{scoped_bypass_token}",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, ^metadata]}
      )

      token_id_string = to_string(token_id)

      assert_receive %Phoenix.Socket.Message{
                       payload: %{token_id: ^token_id_string, fetched_metadata: ^metadata},
                       event: "fetched_token_instance_metadata",
                       topic: ^topic
                     },
                     :timer.seconds(1)

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address_hash
        )

      assert(token_instance_from_db)
      assert token_instance_from_db.metadata == metadata

      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert json_response(request, 429)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      token_instance_success_metadata_expectation(url, metadata)

      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata?scoped_recaptcha_bypass_token=#{scoped_bypass_token}",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, ^metadata]}
      )

      token_id_string = to_string(token_id)

      assert_receive %Phoenix.Socket.Message{
                       payload: %{token_id: ^token_id_string, fetched_metadata: ^metadata},
                       event: "fetched_token_instance_metadata",
                       topic: ^topic
                     },
                     :timer.seconds(1)

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address_hash
        )

      assert(token_instance_from_db)
      assert token_instance_from_db.metadata == metadata

      # Verify header-based scoped bypass token also works (prevent regression)
      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert json_response(request, 429)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      token_instance_success_metadata_expectation(url, metadata)

      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> put_req_header("scoped-recaptcha-bypass-token", scoped_bypass_token)
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, ^metadata]}
      )

      assert_receive %Phoenix.Socket.Message{
                       payload: %{token_id: ^token_id_string, fetched_metadata: ^metadata},
                       event: "fetched_token_instance_metadata",
                       topic: ^topic
                     },
                     :timer.seconds(1)
    end

    test "falls back to normal reCAPTCHA when incorrect scoped bypass api key is supplied", %{
      conn: conn,
      v2_secret_key: v2_secret_key
    } do
      # Configure scoped bypass api key for this test
      old_recaptcha_env = Application.get_env(:block_scout_web, :recaptcha)
      scoped_bypass_token = "test_scoped_token_123"

      Application.put_env(
        :block_scout_web,
        :recaptcha,
        Keyword.merge(old_recaptcha_env,
          scoped_bypass_tokens: [
            token_instance_refetch_metadata: scoped_bypass_token
          ]
        )
      )

      on_exit(fn ->
        Application.put_env(:block_scout_web, :recaptcha, old_recaptcha_env)
      end)

      token = insert(:token, type: "ERC-721")
      token_id = 1

      insert(:token_instance,
        token_id: token_id,
        token_contract_address_hash: token.contract_address_hash,
        metadata: %{}
      )

      url = "http://metadata.endpoint.com"
      token_contract_address_hash_string = to_string(token.contract_address_hash)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)
      token_instance_success_metadata_expectation(url, %{})

      request =
        patch(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)
      :timer.sleep(100)

      # First request after hitting rate limit with wrong scoped token - should fail
      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> put_req_header("scoped-recaptcha-bypass-token", "wrong_scoped_token")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{
               "message" => "Too many requests. Increase limits now at https://dev.blockscout.com"
             } =
               json_response(request, 429)

      :timer.sleep(100)

      # Set up normal reCAPTCHA validation for the second request
      expected_body = "secret=#{v2_secret_key}&response=correct_recaptcha_token"

      token_instance_success_metadata_expectation_with_req_body(expected_body)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)

      metadata = %{"name" => "Super Token"}
      token_instance_success_metadata_expectation(url, metadata)

      topic = "token_instances:#{token_contract_address_hash_string}"

      {:ok, _reply, _socket} =
        BlockScoutWeb.V2.UserSocket
        |> socket("no_id", %{})
        |> subscribe_and_join(topic)

      # Second request with correct reCAPTCHA token - should work
      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> put_req_header("recaptcha-v2-response", "correct_recaptcha_token")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      assert_receive(
        {:chain_event, :fetched_token_instance_metadata, :on_demand,
         [^token_contract_address_hash_string, ^token_id, ^metadata]}
      )

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address_hash
        )

      assert(token_instance_from_db)
      assert token_instance_from_db.metadata == metadata
    end

    test "rejects scoped bypass api key when scoped tokens are not configured", %{
      conn: conn,
      v2_secret_key: v2_secret_key
    } do
      # Make sure we don't have scoped tokens configured
      old_recaptcha_env = Application.get_env(:block_scout_web, :recaptcha)

      # Ensure there are no scoped_bypass_tokens in the configuration
      Application.put_env(
        :block_scout_web,
        :recaptcha,
        Keyword.merge(old_recaptcha_env,
          scoped_bypass_tokens: [
            token_instance_refetch_metadata: nil
          ]
        )
      )

      on_exit(fn ->
        Application.put_env(:block_scout_web, :recaptcha, old_recaptcha_env)
      end)

      token = insert(:token, type: "ERC-721")
      token_id = 1

      insert(:token_instance,
        token_id: token_id,
        token_contract_address_hash: token.contract_address_hash,
        metadata: %{}
      )

      url = "http://metadata.endpoint.com"
      token_contract_address_hash_string = to_string(token.contract_address_hash)
      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)
      token_instance_success_metadata_expectation(url, %{})

      request =
        patch(
          conn,
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      # First request after hitting rate limit with a scoped token that isn't configured - should fail
      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> put_req_header("scoped-recaptcha-bypass-token", "some_token_that_does_not_exist")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{
               "message" => "Too many requests. Increase limits now at https://dev.blockscout.com"
             } =
               json_response(request, 429)

      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> put_req_header("scoped-recaptcha-bypass-token", "")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{
               "message" => "Too many requests. Increase limits now at https://dev.blockscout.com"
             } =
               json_response(request, 429)

      :timer.sleep(100)

      # Set up normal reCAPTCHA validation for the second request
      expected_body = "secret=#{v2_secret_key}&response=correct_recaptcha_token"

      token_instance_success_metadata_expectation_with_req_body(expected_body)

      TestHelper.fetch_token_uri_mock(url, token_contract_address_hash_string)
      metadata = %{"name" => "Super Token"}
      token_instance_success_metadata_expectation(url, metadata)

      # Second request with correct reCAPTCHA token - should work
      request =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("user-agent", "test-agent")
        |> put_req_header("recaptcha-v2-response", "correct_recaptcha_token")
        |> patch(
          "/api/v2/tokens/#{token.contract_address.hash}/instances/#{token_id}/refetch-metadata",
          %{}
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      token_instance_from_db =
        Repo.get_by(Instance,
          token_id: token_id,
          token_contract_address_hash: token.contract_address.hash
        )

      assert(token_instance_from_db)
      assert token_instance_from_db.metadata == metadata
    end
  end

  describe "/tokens/{address_hash}/instances/refetch-metadata" do
    setup :set_mox_from_context

    setup :verify_on_exit!

    setup %{json_rpc_named_arguments: json_rpc_named_arguments} do
      Application.put_env(:block_scout_web, :sensitive_endpoints_api_key, "abc")

      mocked_json_rpc_named_arguments =
        Keyword.put(json_rpc_named_arguments, :transport, EthereumJSONRPC.Mox)

      start_supervised!({Task.Supervisor, name: Indexer.TaskSupervisor})

      start_supervised!(
        {NFTCollectionMetadataRefetchOnDemand,
         [mocked_json_rpc_named_arguments, [name: NFTCollectionMetadataRefetchOnDemand]]}
      )

      %{json_rpc_named_arguments: mocked_json_rpc_named_arguments}

      on_exit(fn ->
        Application.put_env(:block_scout_web, :sensitive_endpoints_api_key, nil)
      end)

      :ok
    end

    test "token instance metadata on-demand re-fetcher is called", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      for id <- 1..5 do
        insert(:token_instance,
          token_id: id,
          token_contract_address_hash: token.contract_address_hash,
          metadata: %{}
        )
      end

      request =
        patch(
          conn |> put_req_header("x-api-key", "abc"),
          "/api/v2/tokens/#{token.contract_address.hash}/instances/refetch-metadata"
        )

      assert %{"message" => "OK"} = json_response(request, 200)

      :timer.sleep(100)

      token_instances_from_db =
        Repo.all(Instance, token_contract_address_hash: token.contract_address_hash)

      assert(token_instances_from_db)

      for token_instance_from_db <- token_instances_from_db do
        assert token_instance_from_db.metadata == nil
        assert token_instance_from_db.error == ":marked_to_refetch"
      end
    end

    test "don't trigger metadata re-fetch, if no admin api key is provided", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      request =
        patch(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/refetch-metadata")

      assert %{"message" => "Wrong API key"} = json_response(request, 401)
    end
  end

  # The checksum casing of the dead address depends on the chain type (RSKIP-60
  # mixes the chain id in on Rootstock)
  defp dead_address_checksum do
    Address.checksum("0x000000000000000000000000000000000000dEaD")
  end

  defp insert_burn_address_balances(token, balances) do
    hashes = [
      zero: "0x0000000000000000000000000000000000000000",
      dead: "0x000000000000000000000000000000000000dEaD"
    ]

    for {key, {value, block_number}} <- balances do
      address = insert(:address, hash: hashes[key])

      insert(:address_current_token_balance,
        address: address,
        token_contract_address_hash: token.contract_address_hash,
        token_type: token.type,
        value: value,
        value_fetched_at: if(is_nil(value), do: nil, else: DateTime.utc_now()),
        block_number: block_number
      )
    end
  end

  defp compare_holders_item(%CurrentTokenBalance{} = ctb, json) do
    assert Address.checksum(ctb.address_hash) == json["address"]["hash"]
    assert (ctb.token_id && to_string(ctb.token_id)) == json["token_id"]
    assert to_string(ctb.value) == json["value"]
  end

  def compare_item(%Address{} = address, json) do
    assert Address.checksum(address.hash) == json["hash"]
  end

  def compare_item(%Token{} = token, json) do
    assert Address.checksum(token.contract_address.hash) == json["address_hash"]
    assert token.symbol == json["symbol"]
    assert token.name == json["name"]
    assert to_string(token.decimals) == json["decimals"]
    assert token.type == json["type"]

    assert (is_nil(token.holder_count) and is_nil(json["holders_count"])) or
             (to_string(token.holder_count) == json["holders_count"] and
                !is_nil(token.holder_count))

    assert to_string(token.total_supply) == json["total_supply"]
    assert Map.has_key?(json, "exchange_rate")
  end

  def compare_item(%TokenTransfer{} = token_transfer, json) do
    assert Address.checksum(token_transfer.from_address_hash) == json["from"]["hash"]
    assert Address.checksum(token_transfer.to_address_hash) == json["to"]["hash"]
    assert to_string(token_transfer.transaction_hash) == json["transaction_hash"]
    assert json["timestamp"] != nil
    assert json["method"] != nil
    assert to_string(token_transfer.block_hash) == json["block_hash"]
    assert token_transfer.log_index == json["log_index"]

    assert check_total(
             Repo.preload(token_transfer, [{:token, :contract_address}]).token,
             json["total"],
             token_transfer
           )
  end

  def compare_item(%CurrentTokenBalance{} = ctb, json) do
    compare_holders_item(ctb, json)
    compare_item(Repo.preload(ctb, [{:token, :contract_address}]).token, json["token"])
  end

  def compare_item(%UIMultiplierChange{} = change, json) do
    assert change.block_number == json["block_number"]
    assert change.log_index == json["log_index"]
    assert to_string(change.block_hash) == json["block_hash"]
    assert to_string(change.old_multiplier) == json["old_multiplier"]
    assert to_string(change.new_multiplier) == json["new_multiplier"]
  end

  def compare_item(%Instance{token: %Token{} = token} = instance, json) do
    value = to_string(value(token.type, instance))
    id = to_string(instance.token_id)
    metadata = instance.metadata
    app_url = instance.metadata["external_url"]
    animation_url = instance.metadata["animation_url"]
    image_url = instance.metadata["image_url"]
    owner_address_hash = Address.checksum(instance.owner.hash)
    is_contract = !is_nil(instance.owner.contract_code)
    is_unique = value == "1"

    assert %{
             "id" => ^id,
             "metadata" => ^metadata,
             "external_app_url" => ^app_url,
             "animation_url" => ^animation_url,
             "image_url" => ^image_url,
             "is_unique" => ^is_unique
           } = json

    if is_unique do
      assert owner_address_hash == json["owner"]["hash"]
      assert is_contract == json["owner"]["is_contract"]
    else
      assert json["owner"] == nil
    end
  end

  def compare_item(%Instance{} = instance, json) do
    assert to_string(instance.token_id) == json["id"]
    assert Utils.JSON.decode!(Utils.JSON.encode!(instance.metadata)) == json["metadata"]
    assert json["is_unique"]
  end

  defp value("ERC-721", _), do: 1
  defp value(_, nft), do: nft.current_token_balance.value

  # with the current implementation no transfers should come with list in totals
  def check_total(%Token{type: nft}, json, _token_transfer)
      when nft in ["ERC-721", "ERC-1155"] and is_list(json) do
    false
  end

  def check_total(%Token{type: nft}, json, token_transfer) when nft in ["ERC-1155"] do
    json["token_id"] in Enum.map(token_transfer.token_ids, fn x -> to_string(x) end) and
      json["value"] == to_string(token_transfer.amount)
  end

  def check_total(%Token{type: nft}, json, token_transfer) when nft in ["ERC-721"] do
    json["token_id"] in Enum.map(token_transfer.token_ids, fn x -> to_string(x) end)
  end

  def check_total(_, _, _), do: true

  defp check_paginated_response(first_page_resp, second_page_resp, list) do
    assert Enum.count(first_page_resp["items"]) == 50
    assert first_page_resp["next_page_params"] != nil
    compare_item(Enum.at(list, 50), Enum.at(first_page_resp["items"], 0))
    compare_item(Enum.at(list, 1), Enum.at(first_page_resp["items"], 49))

    assert Enum.count(second_page_resp["items"]) == 1
    assert second_page_resp["next_page_params"] == nil
    compare_item(Enum.at(list, 0), Enum.at(second_page_resp["items"], 0))
  end

  defp check_holders_paginated_response(first_page_resp, second_page_resp, list) do
    assert Enum.count(first_page_resp["items"]) == 50
    assert first_page_resp["next_page_params"] != nil
    compare_holders_item(Enum.at(list, 50), Enum.at(first_page_resp["items"], 0))
    compare_holders_item(Enum.at(list, 1), Enum.at(first_page_resp["items"], 49))

    assert Enum.count(second_page_resp["items"]) == 1
    assert second_page_resp["next_page_params"] == nil
    compare_holders_item(Enum.at(list, 0), Enum.at(second_page_resp["items"], 0))
  end

  if @bridged_tokens_enabled do
    describe "/tokens/bridged" do
      test "returns empty list when no bridged tokens", %{conn: conn} do
        request = get(conn, "/api/v2/tokens/bridged")

        assert %{"items" => [], "next_page_params" => nil} = json_response(request, 200)
      end

      test "returns bridged tokens list", %{conn: conn} do
        # Create a token
        token = insert(:token, %{total_supply: 1000})

        # Update token to set bridged flag directly in the database
        Explorer.Repo.update_all(
          from(t in Explorer.Chain.Token,
            where: t.contract_address_hash == ^token.contract_address_hash
          ),
          set: [bridged: true]
        )

        # Create a bridged token record
        {:ok, _bridged_token} =
          Explorer.Repo.insert(%Explorer.Chain.BridgedToken{
            home_token_contract_address_hash: token.contract_address_hash,
            foreign_chain_id: 1,
            foreign_token_contract_address_hash: build(:address).hash,
            type: "omni",
            exchange_rate: Decimal.new("1.5")
          })

        request = get(conn, "/api/v2/tokens/bridged")

        assert response = json_response(request, 200)
        assert %{"items" => items, "next_page_params" => _} = response
        assert length(items) == 1

        item = List.first(items)
        assert item["address_hash"] == Address.checksum(token.contract_address_hash)
        assert item["name"] == token.name
        assert item["symbol"] == token.symbol
        assert item["bridge_type"] == "omni"
        assert item["origin_chain_id"] == "1"
        assert is_binary(item["foreign_address"])
      end

      test "filters bridged tokens by search query", %{conn: conn} do
        # Create first token
        token1 = insert(:token, %{total_supply: 1000, name: "TestToken", symbol: "TEST"})

        Explorer.Repo.update_all(
          from(t in Explorer.Chain.Token,
            where: t.contract_address_hash == ^token1.contract_address_hash
          ),
          set: [bridged: true]
        )

        {:ok, _bridged_token1} =
          Explorer.Repo.insert(%Explorer.Chain.BridgedToken{
            home_token_contract_address_hash: token1.contract_address_hash,
            foreign_chain_id: 1,
            foreign_token_contract_address_hash: build(:address).hash,
            type: "omni"
          })

        # Create second token with different name
        token2 = insert(:token, %{total_supply: 2000, name: "OtherToken", symbol: "OTHER"})

        Explorer.Repo.update_all(
          from(t in Explorer.Chain.Token,
            where: t.contract_address_hash == ^token2.contract_address_hash
          ),
          set: [bridged: true]
        )

        {:ok, _bridged_token2} =
          Explorer.Repo.insert(%Explorer.Chain.BridgedToken{
            home_token_contract_address_hash: token2.contract_address_hash,
            foreign_chain_id: 1,
            foreign_token_contract_address_hash: build(:address).hash,
            type: "amb"
          })

        # Search for "Test"
        request = get(conn, "/api/v2/tokens/bridged", %{"q" => "Test"})

        assert response = json_response(request, 200)
        assert %{"items" => items} = response
        assert length(items) == 1

        item = List.first(items)
        assert item["name"] == "TestToken"
        assert item["symbol"] == "TEST"
      end

      test "filters bridged tokens by chain ids", %{conn: conn} do
        # Create tokens on different chains
        token1 = insert(:token, %{total_supply: 1000})

        Explorer.Repo.update_all(
          from(t in Explorer.Chain.Token,
            where: t.contract_address_hash == ^token1.contract_address_hash
          ),
          set: [bridged: true]
        )

        {:ok, _bridged_token1} =
          Explorer.Repo.insert(%Explorer.Chain.BridgedToken{
            home_token_contract_address_hash: token1.contract_address_hash,
            foreign_chain_id: 1,
            foreign_token_contract_address_hash: build(:address).hash,
            type: "omni"
          })

        token2 = insert(:token, %{total_supply: 2000})

        Explorer.Repo.update_all(
          from(t in Explorer.Chain.Token,
            where: t.contract_address_hash == ^token2.contract_address_hash
          ),
          set: [bridged: true]
        )

        {:ok, _bridged_token2} =
          Explorer.Repo.insert(%Explorer.Chain.BridgedToken{
            home_token_contract_address_hash: token2.contract_address_hash,
            foreign_chain_id: 56,
            foreign_token_contract_address_hash: build(:address).hash,
            type: "amb"
          })

        # Filter by chain id 1
        request = get(conn, "/api/v2/tokens/bridged", %{"chain_ids" => "1"})

        assert response = json_response(request, 200)
        assert %{"items" => items} = response
        assert length(items) == 1

        item = List.first(items)
        assert item["origin_chain_id"] == "1"
      end

      test "supports pagination", %{conn: conn} do
        # Create 51 bridged tokens to trigger pagination (default page size is 50)
        _tokens =
          for i <- 1..51 do
            token = insert(:token, %{total_supply: 1000 * i, name: "Token#{i}", symbol: "T#{i}"})

            Explorer.Repo.update_all(
              from(t in Explorer.Chain.Token,
                where: t.contract_address_hash == ^token.contract_address_hash
              ),
              set: [bridged: true]
            )

            {:ok, _bridged_token} =
              Explorer.Repo.insert(%Explorer.Chain.BridgedToken{
                home_token_contract_address_hash: token.contract_address_hash,
                foreign_chain_id: 1,
                foreign_token_contract_address_hash: build(:address).hash,
                type: "omni"
              })

            token
          end

        # Test first page (should have 50 items and next_page_params)
        request = get(conn, "/api/v2/tokens/bridged")

        assert response = json_response(request, 200)
        assert %{"items" => items, "next_page_params" => next_page_params} = response
        assert length(items) == 50
        assert next_page_params != nil

        # Test second page (should have 1 item and no next_page_params)
        request = get(conn, "/api/v2/tokens/bridged", next_page_params)

        assert response = json_response(request, 200)
        assert %{"items" => items, "next_page_params" => next_page_params} = response
        assert length(items) == 1
        assert next_page_params == nil
      end

      test "regression: sort and order params are applied for bridged tokens", %{conn: conn} do
        parameter_names =
          BlockScoutWeb.API.V2.TokenController.open_api_operation(:bridged_tokens_list).parameters
          |> Enum.map(fn
            %OpenApiSpex.Parameter{name: name} -> to_string(name)
            %OpenApiSpex.Reference{} -> nil
          end)
          |> Enum.reject(&is_nil/1)

        assert "sort" in parameter_names
        assert "order" in parameter_names

        high_fiat_token =
          insert(:token, %{total_supply: 20_000, name: "BridgeTokenHigh", fiat_value: 200})

        low_fiat_token =
          insert(:token, %{total_supply: 10_000, name: "BridgeTokenLow", fiat_value: 100})

        for token <- [high_fiat_token, low_fiat_token] do
          Explorer.Repo.update_all(
            from(t in Explorer.Chain.Token,
              where: t.contract_address_hash == ^token.contract_address_hash
            ),
            set: [bridged: true]
          )

          {:ok, _bridged_token} =
            Explorer.Repo.insert(%Explorer.Chain.BridgedToken{
              home_token_contract_address_hash: token.contract_address_hash,
              foreign_chain_id: 1,
              foreign_token_contract_address_hash: build(:address).hash,
              type: "omni"
            })
        end

        base_params = %{
          "q" => "BridgeToken",
          "chain_ids" => "1",
          "sort" => "fiat_value"
        }

        request_asc = get(conn, "/api/v2/tokens/bridged", Map.put(base_params, "order", "asc"))
        request_desc = get(conn, "/api/v2/tokens/bridged", Map.put(base_params, "order", "desc"))

        assert %{"items" => [asc_first | _] = asc_items} = json_response(request_asc, 200)
        assert %{"items" => [desc_first | _] = desc_items} = json_response(request_desc, 200)
        assert length(asc_items) == 2
        assert length(desc_items) == 2

        assert asc_first["address_hash"] == Address.checksum(low_fiat_token.contract_address_hash)

        assert desc_first["address_hash"] ==
                 Address.checksum(high_fiat_token.contract_address_hash)
      end
    end
  end

  defp token_instance_success_metadata_expectation(url, metadata) do
    Tesla.Test.expect_tesla_call(
      times: 1,
      returns: fn %{url: ^url}, _opts ->
        {:ok,
         %Tesla.Env{
           status: 200,
           body: Utils.JSON.encode!(metadata)
         }}
      end
    )
  end

  defp token_instance_success_metadata_expectation_with_req_body(expected_body) do
    Tesla.Test.expect_tesla_call(
      times: 1,
      returns: fn %{body: ^expected_body}, _opts ->
        {:ok,
         %Tesla.Env{
           status: 200,
           body:
             Utils.JSON.encode!(%{
               "success" => true,
               "hostname" => Application.get_env(:block_scout_web, BlockScoutWeb.Endpoint)[:url][:host]
             })
         }}
      end
    )
  end

  describe "POST /tokens/batch" do
    test "get token info for a batch of addresses", %{conn: conn} do
      token1 = insert(:token)
      token2 = insert(:token)

      request =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/v2/tokens/batch", %{
          "address_hashes" => [
            to_string(token1.contract_address.hash),
            to_string(token2.contract_address.hash)
          ]
        })

      assert response = json_response(request, 200)
      assert is_list(response)
      assert length(response) == 2

      hashes = Enum.map(response, & &1["address_hash"])
      assert Address.checksum(token1.contract_address.hash) in hashes
      assert Address.checksum(token2.contract_address.hash) in hashes

      Enum.each(response, fn item ->
        token =
          if item["address_hash"] == Address.checksum(token1.contract_address.hash),
            do: token1,
            else: token2

        compare_item(token, item)
      end)
    end

    test "returns empty list for non-existing tokens", %{conn: conn} do
      address = build(:address)

      request =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/v2/tokens/batch", %{
          "address_hashes" => [to_string(address.hash)]
        })

      assert json_response(request, 200) == []
    end

    test "rejects invalid address hashes", %{conn: conn} do
      token = insert(:token)

      request =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/v2/tokens/batch", %{
          "address_hashes" => [
            to_string(token.contract_address.hash),
            "0xinvalid",
            "not_a_hash"
          ]
        })

      assert %{"errors" => [_ | _]} = Phoenix.ConnTest.json_response(request, 422)
    end

    test "returns empty list for empty input", %{conn: conn} do
      request =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/v2/tokens/batch", %{"address_hashes" => []})

      assert json_response(request, 200) == []
    end

    test "deduplicates address hashes", %{conn: conn} do
      token = insert(:token)
      hash = to_string(token.contract_address.hash)

      request =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/v2/tokens/batch", %{
          "address_hashes" => [hash, hash, hash]
        })

      assert response = json_response(request, 200)
      assert length(response) == 1
      compare_item(token, List.first(response))
    end

    test "rejects batch exceeding max size", %{conn: conn} do
      hashes = for i <- 1..51, do: "0x" <> String.pad_leading(Integer.to_string(i), 40, "0")

      request =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/api/v2/tokens/batch", %{"address_hashes" => hashes})

      assert %{"errors" => [%{"detail" => detail}]} = Phoenix.ConnTest.json_response(request, 422)
      assert detail =~ "maxItems"
    end
  end

  describe "/tokens/{address_hash}/instances/{token_id}/media-type" do
    test "get 404 on non existing address", %{conn: conn} do
      token = build(:token)

      request = get(conn, "/api/v2/tokens/#{token.contract_address.hash}/instances/0/media-type")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end

    test "get 422 on invalid address", %{conn: conn} do
      request = get(conn, "/api/v2/tokens/0x/instances/0/media-type")

      assert %{"errors" => _} = json_response(request, 422)
    end

    test "returns already fetched media types without re-fetching", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      insert(:token_instance,
        token_contract_address_hash: token.contract_address_hash,
        token_id: 1,
        metadata: %{"image" => "https://example.com/img.png"},
        image_type: "image/png",
        animation_type: ""
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances/1/media-type")
      response = json_response(request, 200)

      assert response["image_media_type"] == "image"
      assert response["animation_media_type"] == nil
    end

    test "returns 422 when metadata is nil", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      insert(:token_instance,
        token_contract_address_hash: token.contract_address_hash,
        token_id: 1,
        metadata: nil,
        image_type: nil,
        animation_type: nil
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances/1/media-type")

      assert %{"message" => "Metadata is not fetched yet"} =
               Phoenix.ConnTest.json_response(request, 422)
    end

    test "fetches and returns media types for instance with metadata", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      insert(:token_instance,
        token_contract_address_hash: token.contract_address_hash,
        token_id: 1,
        metadata: %{
          "image_url" => "https://example.com/image.png",
          "animation_url" => "https://example.com/anim.mp4"
        },
        image_type: nil,
        animation_type: nil
      )

      request = get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances/1/media-type")
      response = json_response(request, 200)

      assert response["image_media_type"] == "image"
      assert response["animation_media_type"] == "video"
    end

    test "get 404 for non-existing instance", %{conn: conn} do
      token = insert(:token, type: "ERC-721")

      request =
        get(conn, "/api/v2/tokens/#{token.contract_address_hash}/instances/999/media-type")

      assert %{"message" => "Not found"} = json_response(request, 404)
    end
  end
end
