# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.WithdrawalControllerTest do
  use BlockScoutWeb.ConnCase
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  import BlockScoutWeb.Routers.WebRouter.Helpers, only: [withdrawal_path: 2, withdrawal_path: 3]

  alias Explorer.Chain.Withdrawal

  describe "GET index/2" do
    test "returns all withdrawals", %{conn: conn} do
      insert_list(4, :withdrawal)

      conn = get(conn, withdrawal_path(conn, :index), %{"type" => "JSON"})

      items = Map.get(json_response(conn, 200), "items")

      assert length(items) == 4
    end

    test "returns next page of results based on last withdrawal", %{conn: conn} do
      insert_list(50, :withdrawal)

      withdrawal = insert(:withdrawal)

      conn =
        get(conn, withdrawal_path(conn, :index), Map.put(paging_params(withdrawal), "type", "JSON"))

      items = Map.get(json_response(conn, 200), "items")

      assert length(items) == 50
    end

    test "next_page_path exist if not on last page", %{conn: conn} do
      withdrawal =
        60
        |> insert_list(:withdrawal)
        |> Enum.fetch!(10)

      conn = get(conn, withdrawal_path(conn, :index), %{"type" => "JSON"})

      %URI{path: path, query: query} = conn |> json_response(200) |> Map.get("next_page_path") |> URI.parse()

      assert path == withdrawal_path(conn, :index)
      assert URI.decode_query(query) == paging_params(withdrawal)
    end

    test "returns the next page for a cursor without the block number", %{conn: conn} do
      insert_list(50, :withdrawal)

      withdrawal = insert(:withdrawal)

      conn =
        get(conn, withdrawal_path(conn, :index), %{
          "type" => "JSON",
          "index" => to_string(withdrawal.index)
        })

      items = Map.get(json_response(conn, 200), "items")

      assert length(items) == 50
    end

    test "next_page_path is empty if on last page", %{conn: conn} do
      insert(:withdrawal)

      conn = get(conn, withdrawal_path(conn, :index), %{"type" => "JSON"})

      refute conn |> json_response(200) |> Map.get("next_page_path")
    end
  end

  # The cursor the app builds for the next page
  if @chain_type == :bera do
    defp paging_params(%Withdrawal{} = withdrawal) do
      %{"index" => to_string(withdrawal.index), "block_number" => to_string(withdrawal.block_number)}
    end
  else
    defp paging_params(%Withdrawal{} = withdrawal), do: %{"index" => to_string(withdrawal.index)}
  end
end
