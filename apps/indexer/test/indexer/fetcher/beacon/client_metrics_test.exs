# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Beacon.ClientMetricsTest do
  use ExUnit.Case, async: false

  use Prometheus.Metric

  alias Indexer.Fetcher.Beacon.Client
  alias Plug.Conn

  @slot 11_296_783
  @kzg_commitment "0x" <> String.duplicate("ab", 48)
  @blob "0x" <> String.duplicate("01", 64)

  @counters [
    :beacon_requests_count,
    :beacon_requests_errors_count,
    :l1_beacon_requests_count,
    :l1_beacon_requests_errors_count
  ]
  @endpoints ["blobs", "blob_sidecars", "blocks", "headers", "config_spec", "pending_deposits"]

  setup do
    bypass = Bypass.open()

    initial_env = Application.get_env(:indexer, Indexer.Fetcher.Beacon)
    Application.put_env(:indexer, Indexer.Fetcher.Beacon, beacon_rpc: "http://localhost:#{bypass.port}")

    initial_tesla_adapter = Application.fetch_env(:tesla, :adapter)
    Application.put_env(:tesla, :adapter, Tesla.Adapter.Mint)

    on_exit(fn ->
      Application.put_env(:indexer, Indexer.Fetcher.Beacon, initial_env)

      case initial_tesla_adapter do
        {:ok, adapter} -> Application.put_env(:tesla, :adapter, adapter)
        :error -> Application.delete_env(:tesla, :adapter)
      end
    end)

    {:ok, bypass: bypass}
  end

  describe "beacon requests metrics" do
    test "counts a successful request with the endpoint label", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/eth/v1/config/spec", fn conn ->
        Conn.resp(conn, 200, ~s({"data": {"SECONDS_PER_SLOT": "12"}}))
      end)

      before = counters_snapshot()

      assert {:ok, %{"data" => %{"SECONDS_PER_SLOT" => "12"}}} = Client.get_spec()

      assert counters_diff(before) == %{{:beacon_requests_count, "config_spec"} => 1}
    end

    test "counts requests to the same endpoint with different slots in one series", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/eth/v1/beacon/headers/1", fn conn -> Conn.resp(conn, 200, ~s({})) end)
      Bypass.expect(bypass, "GET", "/eth/v1/beacon/headers/2", fn conn -> Conn.resp(conn, 200, ~s({})) end)

      before = counters_snapshot()

      assert {:ok, _} = Client.get_header(1)
      assert {:ok, _} = Client.get_header(2)

      assert counters_diff(before) == %{{:beacon_requests_count, "headers"} => 2}
    end

    test "counts an error response", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/eth/v1/beacon/states/head/pending_deposits", fn conn ->
        Conn.resp(conn, 404, ~s({"code":404,"message":"Not Found"}))
      end)

      before = counters_snapshot()

      assert {:error, {404, _body}} = Client.get_pending_deposits("head")

      assert counters_diff(before) == %{
               {:beacon_requests_count, "pending_deposits"} => 1,
               {:beacon_requests_errors_count, "pending_deposits"} => 1
             }
    end

    test "counts a transport error", %{bypass: bypass} do
      Bypass.down(bypass)

      before = counters_snapshot()

      assert {:error, _reason} = Client.get_header(@slot)

      assert counters_diff(before) == %{
               {:beacon_requests_count, "headers"} => 1,
               {:beacon_requests_errors_count, "headers"} => 1
             }
    end

    test "counts the blobs and blocks requests of a slot", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/eth/v1/beacon/blobs/#{@slot}", fn conn ->
        Conn.resp(conn, 200, JSON.encode!(%{"data" => [@blob]}))
      end)

      Bypass.expect_once(bypass, "GET", "/eth/v2/beacon/blocks/#{@slot}", fn conn ->
        Conn.resp(
          conn,
          200,
          JSON.encode!(%{"data" => %{"message" => %{"body" => %{"blob_kzg_commitments" => [@kzg_commitment]}}}})
        )
      end)

      before = counters_snapshot()

      assert {:ok, [%{blob: @blob, kzg_commitment: @kzg_commitment, kzg_proof: nil}]} = Client.get_blobs(@slot)

      assert counters_diff(before) == %{
               {:beacon_requests_count, "blobs"} => 1,
               {:beacon_requests_count, "blocks"} => 1
             }
    end

    test "counts the failed blobs request and the blob_sidecars fallback", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/eth/v1/beacon/blobs/#{@slot}", fn conn ->
        Conn.resp(conn, 404, ~s({"code":404,"message":"Not Found"}))
      end)

      Bypass.expect_once(bypass, "GET", "/eth/v1/beacon/blob_sidecars/#{@slot}", fn conn ->
        Conn.resp(
          conn,
          200,
          JSON.encode!(%{
            "data" => [%{"index" => "0", "blob" => @blob, "kzg_commitment" => @kzg_commitment, "kzg_proof" => "0x"}]
          })
        )
      end)

      before = counters_snapshot()

      assert {:ok, [%{blob: @blob, kzg_commitment: @kzg_commitment, kzg_proof: "0x"}]} = Client.get_blobs(@slot)

      assert counters_diff(before) == %{
               {:beacon_requests_count, "blobs"} => 1,
               {:beacon_requests_errors_count, "blobs"} => 1,
               {:beacon_requests_count, "blob_sidecars"} => 1
             }
    end
  end

  # Reads the current values of all beacon counters for all endpoint types.
  defp counters_snapshot do
    # the counters are declared when the instrumenter module is loaded; until then `Counter.value/1` raises
    Code.ensure_loaded!(EthereumJSONRPC.Prometheus.Instrumenter)

    for name <- @counters, endpoint <- @endpoints, into: %{} do
      value =
        case Counter.value(name: name, labels: [endpoint]) do
          :undefined -> 0
          value -> value
        end

      {{name, endpoint}, value}
    end
  end

  # Returns the counters changed since the `before` snapshot along with their increments.
  defp counters_diff(before) do
    counters_snapshot()
    |> Enum.map(fn {key, value} -> {key, value - Map.fetch!(before, key)} end)
    |> Enum.reject(fn {_key, diff} -> diff == 0 end)
    |> Map.new()
  end
end
