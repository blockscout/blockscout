defmodule BlockScoutWeb.API.MetricsControllerTest do
  use BlockScoutWeb.ConnCase

  @injections [
    "blocks'",
    "blocks' and false union select 1::bigint--",
    "blocks'; select pg_sleep(1);--",
    "blocks;",
    "pg_authid"
  ]

  setup do
    test_pid = self()
    handler_id = "metrics-controller-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:explorer, :repo, :query],
      fn _event, _measurements, metadata, _config -> send(test_pid, {:repo_query, metadata.query}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok
  end

  describe "GET /api/metrics/total/:table_name" do
    test "returns the estimate for an allowed table", %{conn: conn} do
      request = get(conn, "/api/metrics/total/blocks")

      assert %{"total_blocks" => total} = json_response(request, 200)
      assert is_integer(total)

      assert_received {:repo_query, query}
      assert query =~ "relname = $1"
    end

    test "normalizes the case of an allowed table", %{conn: conn} do
      request = get(conn, "/api/metrics/total/Transactions")

      assert %{"total_transactions" => _} = json_response(request, 200)
    end

    test "returns 404 for an unknown table without querying the database", %{conn: conn} do
      request = get(conn, "/api/metrics/total/users")

      assert json_response(request, 404)
      refute_received {:repo_query, _}
    end

    test "returns 404 for injection attempts without querying the database", %{conn: conn} do
      for injection <- @injections do
        request = get(conn, "/api/metrics/total/" <> URI.encode(injection, &URI.char_unreserved?/1))

        assert json_response(request, 404)
        refute_received {:repo_query, _}
      end
    end
  end
end
