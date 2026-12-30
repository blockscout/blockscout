# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Token.MetadataRetrieverMetricsTest do
  use ExUnit.Case, async: false

  alias Explorer.Token.MetadataRetriever
  alias Plug.Conn

  @cid "QmYwAPJzv5CZsnA625s3Xf2nemtYgPpHdWEz79ojWnPbdG"
  @swarm_hash String.duplicate("b2", 32)
  @metadata ~s({"name":"NFT"})

  setup do
    bypass = Bypass.open()

    restore_env_on_exit(:tesla, :adapter)
    restore_env_on_exit(:indexer, :ipfs)
    restore_env_on_exit(:indexer, :swarm)
    restore_env_on_exit(:indexer, Indexer.Fetcher.TokenInstance.Helper)

    Application.put_env(:tesla, :adapter, Tesla.Adapter.Mint)
    put_fetcher_config(host_filtering_enabled?: false)

    {:ok, bypass: bypass, base_url: "http://localhost:#{bypass.port}"}
  end

  describe "nft_metadata_requests_count metric" do
    test "counts a successful request to a regular URL", %{bypass: bypass, base_url: base_url} do
      respond(bypass, "/1.json", 200, @metadata)

      before = counter_snapshot()

      assert {:ok_store_uri, %{metadata: %{"name" => "NFT"}}, _url} = fetch("#{base_url}/1.json")

      assert counter_diff(before) == %{{"regular", "ok"} => 1}
    end

    test "counts an error response with the status code", %{bypass: bypass, base_url: base_url} do
      respond(bypass, "/1.json", 404, "Not Found")

      before = counter_snapshot()

      assert {:error_code, 404} = fetch("#{base_url}/1.json")

      assert counter_diff(before) == %{{"regular", "404"} => 1}
    end

    test "counts a success status other than 200 as unexpected", %{bypass: bypass, base_url: base_url} do
      respond(bypass, "/1.json", 202, "")

      before = counter_snapshot()

      assert {:error_code, 202} = fetch("#{base_url}/1.json")

      assert counter_diff(before) == %{{"regular", "unexpected_status"} => 1}
    end

    test "counts a transport error", %{bypass: bypass, base_url: base_url} do
      Bypass.down(bypass)

      before = counter_snapshot()

      assert {:error, _reason} = fetch("#{base_url}/1.json")

      assert counter_diff(before) == %{{"regular", "transport_error"} => 1}
    end

    test "counts a response with a too large body", %{bypass: bypass, base_url: base_url} do
      put_fetcher_config(max_metadata_size: 1_024)
      respond(bypass, "/1.json", 200, String.duplicate("a", 4_096))

      before = counter_snapshot()

      assert {:error, "metadata too large"} = fetch("#{base_url}/1.json")

      assert counter_diff(before) == %{{"regular", "body_too_large"} => 1}
    end

    test "counts every hop of a redirect", %{bypass: bypass, base_url: base_url} do
      Bypass.expect_once(bypass, "GET", "/old.json", fn conn ->
        conn |> Conn.put_resp_header("location", "/new.json") |> Conn.resp(302, "")
      end)

      respond(bypass, "/new.json", 200, @metadata)

      before = counter_snapshot()

      assert {:ok_store_uri, %{metadata: %{"name" => "NFT"}}, _url} = fetch("#{base_url}/old.json")

      assert counter_diff(before) == %{{"regular", "302"} => 1, {"regular", "ok"} => 1}
    end

    test "counts a request to the IPFS gateway", %{bypass: bypass, base_url: base_url} do
      merge_indexer_env(:ipfs, gateway_url: "#{base_url}/ipfs", gateway_url_param_location: nil)
      respond(bypass, "/ipfs/#{@cid}", 200, @metadata)

      before = counter_snapshot()

      assert {:ok, %{metadata: %{"name" => "NFT"}}} = fetch("ipfs://#{@cid}")

      assert counter_diff(before) == %{{"ipfs", "ok"} => 1}
    end

    test "counts a request to the Swarm gateway", %{bypass: bypass, base_url: base_url} do
      merge_indexer_env(:swarm, gateway_url: base_url)
      respond(bypass, "/bzz/#{@swarm_hash}/", 200, @metadata)

      before = counter_snapshot()

      assert {:ok, %{metadata: %{"name" => "NFT"}}} = fetch("bzz://#{@swarm_hash}")

      assert counter_diff(before) == %{{"swarm", "ok"} => 1}
    end

    test "counts a request to the Arweave gateway" do
      Application.put_env(:tesla, :adapter, Explorer.Mock.TeslaAdapter)

      Tesla.Test.expect_tesla_call(
        times: 1,
        returns: fn %{url: "https://arweave.net/abc123"}, _opts ->
          {:ok, %Tesla.Env{status: 200, body: @metadata}}
        end
      )

      before = counter_snapshot()

      assert {:ok, %{metadata: %{"name" => "NFT"}}} = fetch("ar://abc123")

      assert counter_diff(before) == %{{"arweave", "ok"} => 1}
    end

    test "does not count metadata obtained without a request" do
      put_fetcher_config(host_filtering_enabled?: true)

      before = counter_snapshot()

      assert {:ok, %{metadata: %{"name" => "NFT"}}} = fetch("data:application/json,#{@metadata}")
      assert {:error, "invalid ipfs path"} = fetch("ipfs://not-a-cid")
      assert {:error, "blacklist"} = fetch("http://169.254.169.254/latest/meta")

      assert counter_diff(before) == %{}
    end
  end

  defp fetch(token_uri), do: MetadataRetriever.fetch_json({:ok, [token_uri]})

  defp respond(bypass, path, status, body) do
    Bypass.expect_once(bypass, "GET", path, fn conn -> Conn.resp(conn, status, body) end)
  end

  defp put_fetcher_config(config) do
    merge_indexer_env(Indexer.Fetcher.TokenInstance.Helper, config)
    :persistent_term.erase(:parsed_cidr_list)
  end

  defp merge_indexer_env(key, config) do
    initial = Application.get_env(:indexer, key) || []
    Application.put_env(:indexer, key, Keyword.merge(initial, config))
  end

  defp restore_env_on_exit(app, key) do
    initial = Application.fetch_env(app, key)

    on_exit(fn ->
      case initial do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end

      :persistent_term.erase(:parsed_cidr_list)
    end)
  end

  # Reads the current values of every series of the counter, so that a series with unexpected
  # labels is noticed as well.
  defp counter_snapshot do
    # the counter is declared when the instrumenter module is loaded
    Code.ensure_loaded!(Explorer.Prometheus.Instrumenter)

    for {labels, value} <- :prometheus_counter.values(:default, :nft_metadata_requests_count), into: %{} do
      {labels |> Keyword.values() |> List.to_tuple(), value}
    end
  end

  # Returns the series changed since the `before` snapshot along with their increments.
  defp counter_diff(before) do
    counter_snapshot()
    |> Enum.map(fn {labels, value} -> {labels, value - Map.get(before, labels, 0)} end)
    |> Enum.reject(fn {_labels, diff} -> diff == 0 end)
    |> Map.new()
  end
end
