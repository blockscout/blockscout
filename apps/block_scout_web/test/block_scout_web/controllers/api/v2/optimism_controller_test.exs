# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.OptimismControllerTest do
  use BlockScoutWeb.ConnCase
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  import Mox

  alias Explorer.Chain.Address, warn: false
  alias Explorer.Chain.Optimism.Deposit, warn: false
  alias Explorer.Chain.Optimism.Withdrawal, warn: false
  alias Explorer.Repo, warn: false

  setup :set_mox_global

  describe "/optimism/deposits" do
    if @chain_type == :optimism do
      test "deposits with next_page_params", %{conn: conn} do
        deposits = insert_list(51, :op_deposit)

        request = get(conn, "/api/v2/optimism/deposits")
        assert response = json_response(request, 200)

        request_2nd_page = get(conn, "/api/v2/optimism/deposits", response["next_page_params"])
        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, deposits)
      end
    end
  end

  describe "/optimism/deposits/count" do
    if @chain_type == :optimism do
      test "returns cached deposits count", %{conn: conn} do
        insert_list(5, :op_deposit)

        Explorer.Chain.Cache.Counters.Optimism.DepositsCount.consolidate()

        request = get(conn, "/api/v2/optimism/deposits/count")
        assert json_response(request, 200) == 5
      end

      test "returns an integer estimate when the cache is cold", %{conn: conn} do
        insert_list(2, :op_deposit)

        request = get(conn, "/api/v2/optimism/deposits/count")
        assert count = json_response(request, 200)
        assert is_integer(count)
      end
    end
  end

  describe "/optimism/withdrawals" do
    if @chain_type == :optimism do
      test "paginates by a message nonce exceeding 34 digits", %{conn: conn} do
        # Version 1 nonces carry the version in the upper two bytes of uint256,
        # so they are 73 digits long.
        base_nonce = Bitwise.bsl(1, 240)

        withdrawals =
          for index <- 0..50 do
            Repo.insert!(%Withdrawal{
              msg_nonce: Decimal.new(base_nonce + index),
              hash: transaction_hash(),
              l2_transaction_hash: transaction_hash(),
              l2_block_number: index
            })
          end

        request = get(conn, "/api/v2/optimism/withdrawals")
        assert response = json_response(request, 200)

        assert Enum.count(response["items"]) == 50
        assert %{"nonce" => nonce} = response["next_page_params"]
        assert String.length(to_string(nonce)) > 34

        request_2nd_page = get(conn, "/api/v2/optimism/withdrawals", response["next_page_params"])
        assert response_2nd_page = json_response(request_2nd_page, 200)

        assert [item] = response_2nd_page["items"]
        assert response_2nd_page["next_page_params"] == nil
        assert item["l2_transaction_hash"] == to_string(List.first(withdrawals).l2_transaction_hash)
      end
    end
  end

  if @chain_type == :optimism do
    defp check_paginated_response(first_page_resp, second_page_resp, items) do
      assert Enum.count(first_page_resp["items"]) == 50
      assert first_page_resp["next_page_params"] != nil
      compare_item(Enum.at(items, 50), Enum.at(first_page_resp["items"], 0))
      compare_item(Enum.at(items, 1), Enum.at(first_page_resp["items"], 49))

      assert Enum.count(second_page_resp["items"]) == 1
      assert second_page_resp["next_page_params"] == nil
      compare_item(Enum.at(items, 0), Enum.at(second_page_resp["items"], 0))
    end

    defp compare_item(%Deposit{} = deposit, json) do
      assert deposit.l1_block_number == json["l1_block_number"]
      assert DateTime.to_iso8601(deposit.l1_block_timestamp) == json["l1_block_timestamp"]
      assert to_string(deposit.l1_transaction_hash) == json["l1_transaction_hash"]
      assert Address.checksum(deposit.l1_transaction_origin) == Address.checksum(json["l1_transaction_origin"])
      assert to_string(deposit.l2_transaction.hash) == json["l2_transaction_hash"]
      assert to_string(deposit.l2_transaction.gas) == json["l2_transaction_gas_limit"]
    end
  end
end
