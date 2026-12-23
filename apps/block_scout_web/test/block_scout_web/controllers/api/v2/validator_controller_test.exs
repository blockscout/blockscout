# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.ValidatorControllerTest do
  use BlockScoutWeb.ConnCase
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  if @chain_type == :stability do
    alias Explorer.Chain.Address
    alias Explorer.Chain.Cache.Counters.Stability.ValidatorsCount
    alias Explorer.Chain.Stability.Validator, as: ValidatorStability
    alias Explorer.Helper

    defp check_paginated_response(first_page_resp, second_page_resp, list) do
      assert Enum.count(first_page_resp["items"]) == 50
      assert first_page_resp["next_page_params"] != nil
      compare_item(Enum.at(list, 50), Enum.at(first_page_resp["items"], 0))
      compare_item(Enum.at(list, 1), Enum.at(first_page_resp["items"], 49))

      assert Enum.count(second_page_resp["items"]) == 1
      assert second_page_resp["next_page_params"] == nil
      compare_item(Enum.at(list, 0), Enum.at(second_page_resp["items"], 0))
    end

    defp compare_default_sorting_for_asc({validator_1, blocks_count_1}, {validator_2, blocks_count_2}) do
      case {
        Helper.compare(blocks_count_1, blocks_count_2),
        Helper.compare(
          Keyword.fetch!(ValidatorStability.state_enum(), validator_1.state),
          Keyword.fetch!(ValidatorStability.state_enum(), validator_2.state)
        ),
        Helper.compare(validator_1.address_hash.bytes, validator_2.address_hash.bytes)
      } do
        {:lt, _, _} -> false
        {:eq, :lt, _} -> false
        {:eq, :eq, :lt} -> false
        _ -> true
      end
    end

    defp compare_default_sorting_for_desc({validator_1, blocks_count_1}, {validator_2, blocks_count_2}) do
      case {
        Helper.compare(blocks_count_1, blocks_count_2),
        Helper.compare(
          Keyword.fetch!(ValidatorStability.state_enum(), validator_1.state),
          Keyword.fetch!(ValidatorStability.state_enum(), validator_2.state)
        ),
        Helper.compare(validator_1.address_hash.bytes, validator_2.address_hash.bytes)
      } do
        {:gt, _, _} -> false
        {:eq, :lt, _} -> false
        {:eq, :eq, :lt} -> false
        _ -> true
      end
    end

    defp compare_item(%ValidatorStability{} = validator, json) do
      assert Address.checksum(validator.address_hash) == json["address"]["hash"]
      assert to_string(validator.state) == json["state"]
    end

    defp compare_item({%ValidatorStability{} = validator, count}, json) do
      assert compare_item(validator, json)
      assert json["blocks_validated_count"] == count
    end

    describe "/validators/stability" do
      test "get paginated list of the validators", %{conn: conn} do
        validators =
          51
          |> insert_list(:validator_stability)
          |> Enum.sort_by(
            fn validator ->
              {Keyword.fetch!(ValidatorStability.state_enum(), validator.state), validator.address_hash.bytes}
            end,
            :desc
          )

        request = get(conn, "/api/v2/validators/stability")
        assert response = json_response(request, 200)

        request_2nd_page = get(conn, "/api/v2/validators/stability", response["next_page_params"])
        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, validators)
      end

      test "sort by blocks_validated asc", %{conn: conn} do
        validators =
          for _ <- 0..50 do
            blocks_count = Enum.random(0..50)
            validator = insert(:validator_stability, blocks_validated: blocks_count)

            {validator, blocks_count}
          end
          |> Enum.sort(&compare_default_sorting_for_asc/2)

        init_params = %{"sort" => "blocks_validated", "order" => "asc"}
        request = get(conn, "/api/v2/validators/stability", init_params)
        assert response = json_response(request, 200)

        request_2nd_page =
          get(conn, "/api/v2/validators/stability", Map.merge(init_params, response["next_page_params"]))

        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, validators)
      end

      test "sort by blocks_validated desc", %{conn: conn} do
        validators =
          for _ <- 0..50 do
            blocks_count = Enum.random(0..50)
            validator = insert(:validator_stability, blocks_validated: blocks_count)

            {validator, blocks_count}
          end
          |> Enum.sort(&compare_default_sorting_for_desc/2)

        init_params = %{"sort" => "blocks_validated", "order" => "desc"}
        request = get(conn, "/api/v2/validators/stability", init_params)
        assert response = json_response(request, 200)

        request_2nd_page =
          get(conn, "/api/v2/validators/stability", Map.merge(init_params, response["next_page_params"]))

        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, validators)
      end

      test "state_filter=probation", %{conn: conn} do
        insert_list(51, :validator_stability, state: Enum.random([:active, :inactive]))

        validators =
          insert_list(51, :validator_stability, state: :probation)
          |> Enum.sort_by(
            fn validator ->
              {Keyword.fetch!(ValidatorStability.state_enum(), validator.state), validator.address_hash.bytes}
            end,
            :desc
          )

        init_params = %{"state_filter" => "probation"}

        request = get(conn, "/api/v2/validators/stability", init_params)
        assert response = json_response(request, 200)

        request_2nd_page =
          get(conn, "/api/v2/validators/stability", Map.merge(init_params, response["next_page_params"]))

        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, validators)
      end

      test "returns 422 for an invalid query parameter", %{conn: conn} do
        request = get(conn, "/api/v2/validators/stability", %{"order" => "bogus"})
        assert json_response(request, 422)
      end
    end

    describe "/validators/stability/counters" do
      test "get counters", %{conn: conn} do
        _validator_active1 =
          insert(:validator_stability, state: :active, inserted_at: DateTime.add(DateTime.utc_now(), -2, :day))

        _validator_active2 = insert(:validator_stability, state: :active)
        _validator_active3 = insert(:validator_stability, state: :active)

        _validator_inactive1 =
          insert(:validator_stability, state: :inactive, inserted_at: DateTime.add(DateTime.utc_now(), -2, :day))

        _validator_inactive2 = insert(:validator_stability, state: :inactive)
        _validator_inactive3 = insert(:validator_stability, state: :inactive)

        _validator_probation1 =
          insert(:validator_stability, state: :probation, inserted_at: DateTime.add(DateTime.utc_now(), -2, :day))

        _validator_probation2 = insert(:validator_stability, state: :probation)
        _validator_probation3 = insert(:validator_stability, state: :probation)

        ValidatorsCount.consolidate()
        :timer.sleep(500)

        percentage = (3 / 9 * 100) |> Float.floor(2)
        request = get(conn, "/api/v2/validators/stability/counters")

        assert %{
                 "active_validators_count" => "3",
                 "active_validators_percentage" => ^percentage,
                 "new_validators_count_24h" => "6",
                 "validators_count" => "9"
               } = json_response(request, 200)
      end

      test "returns null percentage when there are no validators", %{conn: conn} do
        ValidatorsCount.consolidate()
        :timer.sleep(500)

        request = get(conn, "/api/v2/validators/stability/counters")

        assert %{
                 "active_validators_count" => "0",
                 "active_validators_percentage" => nil,
                 "new_validators_count_24h" => "0",
                 "validators_count" => "0"
               } = json_response(request, 200)
      end

      test "returns 422 for an unexpected query parameter", %{conn: conn} do
        request = get(conn, "/api/v2/validators/stability/counters", %{"bogus" => "1"})
        assert json_response(request, 422)
      end
    end
  end

  if @chain_type == :blackfort do
    alias Explorer.Chain.Address
    alias Explorer.Chain.Blackfort.Validator, as: ValidatorBlackfort
    alias Explorer.Chain.Cache.Counters.Blackfort.ValidatorsCount

    defp compare_item(%ValidatorBlackfort{} = validator, json) do
      assert Address.checksum(validator.address_hash) == json["address"]["hash"]
      assert validator.name == json["name"]
      assert validator.commission == json["commission"]
      assert to_string(validator.self_bonded_amount) == json["self_bonded_amount"]
      assert to_string(validator.delegated_amount) == json["delegated_amount"]

      assert json["slashing_status"] == %{
               "slashed" => validator.slashing_status_is_slashed,
               "block_number" => validator.slashing_status_by_block,
               "multiplier" => validator.slashing_status_multiplier
             }
    end

    defp check_paginated_response(first_page_resp, second_page_resp, list) do
      assert Enum.count(first_page_resp["items"]) == 50
      assert first_page_resp["next_page_params"] != nil
      compare_item(Enum.at(list, 0), Enum.at(first_page_resp["items"], 0))
      compare_item(Enum.at(list, 49), Enum.at(first_page_resp["items"], 49))

      assert Enum.count(second_page_resp["items"]) == 1
      assert second_page_resp["next_page_params"] == nil
      compare_item(Enum.at(list, 50), Enum.at(second_page_resp["items"], 0))
    end

    describe "/validators/blackfort" do
      test "get paginated list of the validators", %{conn: conn} do
        validators =
          51
          |> insert_list(:validator_blackfort)
          |> Enum.sort_by(& &1.address_hash.bytes)

        request = get(conn, "/api/v2/validators/blackfort")
        assert response = json_response(request, 200)

        request_2nd_page = get(conn, "/api/v2/validators/blackfort", response["next_page_params"])
        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, validators)
      end

      test "third page is reachable and the cursor is not duplicated", %{conn: conn} do
        validators =
          101
          |> insert_list(:validator_blackfort)
          |> Enum.sort_by(& &1.address_hash.bytes)

        request = get(conn, "/api/v2/validators/blackfort")
        assert %{"next_page_params" => first_cursor} = json_response(request, 200)

        request_2nd_page = get(conn, "/api/v2/validators/blackfort", first_cursor)
        assert %{"next_page_params" => second_cursor} = json_response(request_2nd_page, 200)

        assert second_cursor["address_hash"] == to_string(Enum.at(validators, 99).address_hash)

        # The cursor of the request must not be echoed next to the new one.
        refute String.contains?(
                 String.downcase(request_2nd_page.resp_body),
                 String.downcase(first_cursor["address_hash"])
               )

        request_3rd_page = get(conn, "/api/v2/validators/blackfort", second_cursor)
        assert %{"items" => [item], "next_page_params" => nil} = json_response(request_3rd_page, 200)

        compare_item(Enum.at(validators, 100), item)
      end

      test "sort by address_hash desc", %{conn: conn} do
        validators =
          51
          |> insert_list(:validator_blackfort)
          |> Enum.sort_by(& &1.address_hash.bytes, :desc)

        init_params = %{"sort" => "address_hash", "order" => "desc"}
        request = get(conn, "/api/v2/validators/blackfort", init_params)
        assert response = json_response(request, 200)

        request_2nd_page =
          get(conn, "/api/v2/validators/blackfort", Map.merge(init_params, response["next_page_params"]))

        assert response_2nd_page = json_response(request_2nd_page, 200)

        check_paginated_response(response, response_2nd_page, validators)
      end

      test "get validator with empty details and slashing info", %{conn: conn} do
        validator =
          insert(:validator_blackfort,
            name: nil,
            commission: nil,
            self_bonded_amount: nil,
            delegated_amount: nil,
            slashing_status_is_slashed: true,
            slashing_status_by_block: 100,
            slashing_status_multiplier: 2
          )

        request = get(conn, "/api/v2/validators/blackfort")
        assert %{"items" => [item], "next_page_params" => nil} = json_response(request, 200)

        assert Address.checksum(validator.address_hash) == item["address"]["hash"]
        assert is_nil(item["name"])
        assert is_nil(item["commission"])
        assert is_nil(item["self_bonded_amount"])
        assert is_nil(item["delegated_amount"])
        assert item["slashing_status"] == %{"slashed" => true, "block_number" => 100, "multiplier" => 2}
      end

      test "returns 422 for an invalid query parameter", %{conn: conn} do
        request = get(conn, "/api/v2/validators/blackfort", %{"order" => "bogus"})
        assert json_response(request, 422)
      end
    end

    describe "/validators/blackfort/counters" do
      test "get counters", %{conn: conn} do
        insert(:validator_blackfort, inserted_at: DateTime.add(DateTime.utc_now(), -2, :day))
        insert(:validator_blackfort)
        insert(:validator_blackfort)

        ValidatorsCount.consolidate()
        :timer.sleep(500)

        request = get(conn, "/api/v2/validators/blackfort/counters")

        assert %{
                 "new_validators_count_24h" => "2",
                 "validators_count" => "3"
               } = json_response(request, 200)
      end

      test "returns 422 for an unexpected query parameter", %{conn: conn} do
        request = get(conn, "/api/v2/validators/blackfort/counters", %{"bogus" => "1"})
        assert json_response(request, 422)
      end
    end
  end
end
