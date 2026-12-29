# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.Schema.Query.TokenTest do
  use BlockScoutWeb.ConnCase

  @query """
  query ($hash: AddressHash!) {
    token(contract_address_hash: $hash) {
      name
      symbol
      type
      contract_address_hash
      circulating_supply
      transfer_count
      is_verified_via_admin_panel
    }
  }
  """

  test "returns all expected fields", %{conn: conn} do
    token = insert(:token, circulating_supply: 500, transfer_count: 7)

    conn =
      post(conn, "/api/v1/graphql", query: @query, variables: %{"hash" => to_string(token.contract_address_hash)})

    assert json_response(conn, 200) == %{
             "data" => %{
               "token" => %{
                 "name" => token.name,
                 "symbol" => token.symbol,
                 "type" => token.type,
                 "contract_address_hash" => to_string(token.contract_address_hash),
                 "circulating_supply" => "500",
                 "transfer_count" => 7,
                 "is_verified_via_admin_panel" => false
               }
             }
           }
  end

  test "returns an error for a non-existent token", %{conn: conn} do
    conn = post(conn, "/api/v1/graphql", query: @query, variables: %{"hash" => to_string(insert(:address).hash)})

    assert %{"errors" => [%{"message" => "Token not found."}]} = json_response(conn, 200)
  end
end
