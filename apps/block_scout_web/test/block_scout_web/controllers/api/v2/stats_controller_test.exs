# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.StatsControllerTest do
  use BlockScoutWeb.ConnCase

  alias Explorer.Chain.Address
  alias Explorer.Chain.Cache.Counters.AverageBlockTime
  alias Explorer.Chain.Supply.RSK
  alias Explorer.Market.Fetcher.Coin
  alias Explorer.Market.{MarketHistory, MarketHistoryCache, Source, Token}

  describe "/stats" do
    setup do
      start_supervised!(AverageBlockTime)

      Application.put_env(:explorer, AverageBlockTime, enabled: true, cache_period: 1_800_000)

      on_exit(fn ->
        Application.put_env(:explorer, AverageBlockTime, enabled: false, cache_period: 1_800_000)
      end)

      :ok
    end

    test "get all fields", %{conn: conn} do
      request = get(conn, "/api/v2/stats")
      assert response = json_response(request, 200)

      assert Map.has_key?(response, "total_blocks")
      assert Map.has_key?(response, "total_addresses")
      assert Map.has_key?(response, "total_transactions")
      assert Map.has_key?(response, "average_block_time")
      assert Map.has_key?(response, "coin_price")
      assert Map.has_key?(response, "transactions_today")
      assert Map.has_key?(response, "gas_used_today")
      assert Map.has_key?(response, "gas_prices")
      assert Map.has_key?(response, "static_gas_price")
      assert Map.has_key?(response, "market_cap")
      assert Map.has_key?(response, "network_utilization_percentage")
    end
  end

  describe "market cap coin" do
    setup do
      start_supervised!(AverageBlockTime)

      table_name = :stats_controller_test_rates
      :ets.new(table_name, [:set, :named_table, :public])

      put_test_env(:explorer, AverageBlockTime, enabled: true, cache_period: 1_800_000)
      put_test_env(:explorer, Coin, enabled: true, store: :ets, table_name: table_name)
      put_test_env(:explorer, MarketHistoryCache, cache_period: 0)

      history_fetcher_enabled? = :persistent_term.get(:market_history_fetcher_enabled, false)
      :persistent_term.put(:market_history_fetcher_enabled, true)

      clear_market_history_cache()

      on_exit(fn ->
        :persistent_term.put(:market_history_fetcher_enabled, history_fetcher_enabled?)
        clear_market_history_cache()
      end)

      put_rate(false, fiat_value: Decimal.new(100), available_supply: Decimal.new(10), market_cap: Decimal.new(1000))
      put_rate(true, fiat_value: Decimal.new(4), available_supply: Decimal.new(5), market_cap: Decimal.new(20))

      :ok
    end

    test "/stats returns native coin market cap by default", %{conn: conn} do
      assert conn |> get("/api/v2/stats") |> json_response(200) |> Map.get("market_cap") == "1000"
    end

    test "/stats returns secondary coin market cap if configured", %{conn: conn} do
      use_secondary_coin_market_cap()

      response = conn |> get("/api/v2/stats") |> json_response(200)

      assert response["market_cap"] == "20"
      assert response["coin_price"] == "100"
      assert response["secondary_coin_price"] == "4"
    end

    test "/stats does not apply the RSK supply to the secondary coin", %{conn: conn} do
      put_test_env(:explorer, :supply, RSK)
      use_secondary_coin_market_cap()

      assert conn |> get("/api/v2/stats") |> json_response(200) |> Map.get("market_cap") == "20"
    end

    test "/stats does not fall back to native coin market cap", %{conn: conn} do
      :ets.delete(:stats_controller_test_rates, true)
      use_secondary_coin_market_cap()

      assert conn |> get("/api/v2/stats") |> json_response(200) |> Map.get("market_cap") == "0"
    end

    test "/stats/charts/market returns native coin market cap by default", %{conn: conn} do
      insert_native_history()
      insert_secondary_history()

      assert ["1001", "1002", "1003"] == conn |> market_chart() |> Enum.map(& &1["market_cap"])
    end

    test "/stats/charts/market handles a day without price and market cap", %{conn: conn} do
      today = Date.utc_today()
      insert(:market_history, date: today)
      insert(:market_history, date: Date.add(today, -1), opening_price: nil, closing_price: nil, tvl: Decimal.new(7))

      assert [_today, %{"closing_price" => nil, "market_cap" => nil, "tvl" => "7"}] = market_chart(conn)
    end

    test "/stats/charts/market replaces only market cap if configured", %{conn: conn} do
      insert_native_history()
      insert_secondary_history()
      use_secondary_coin_market_cap()

      # stored value, value derived from the secondary coin price and supply, no secondary coin data
      assert [
               %{"closing_price" => "100", "tvl" => "7", "market_cap" => "21"},
               %{"closing_price" => "90", "tvl" => "7", "market_cap" => "15"},
               %{"closing_price" => "90", "tvl" => "7", "market_cap" => nil}
             ] = market_chart(conn)
    end

    test "/stats/charts/market returns secondary coin market cap without native history", %{conn: conn} do
      insert_secondary_history()
      use_secondary_coin_market_cap()

      assert [
               %{"closing_price" => nil, "tvl" => nil, "market_cap" => "21"},
               %{"closing_price" => nil, "tvl" => nil, "market_cap" => "15"}
             ] = market_chart(conn)
    end

    defp market_chart(conn) do
      conn |> get("/api/v2/stats/charts/market") |> json_response(200) |> Map.fetch!("chart_data")
    end

    defp insert_native_history do
      today = Date.utc_today()

      MarketHistory.bulk_insert(
        for i <- 0..2 do
          %{
            date: Date.add(today, -i),
            opening_price: Decimal.new(90),
            closing_price: Decimal.new(90),
            market_cap: Decimal.new(1001 + i),
            tvl: Decimal.new(7),
            secondary_coin: false
          }
        end
      )
    end

    defp insert_secondary_history do
      today = Date.utc_today()
      price = %{opening_price: Decimal.new(3), closing_price: Decimal.new(3), secondary_coin: true}

      MarketHistory.bulk_insert([
        Map.merge(price, %{date: today, market_cap: Decimal.new(21)}),
        Map.merge(price, %{date: Date.add(today, -1), market_cap: nil})
      ])
    end

    defp put_rate(secondary_coin?, fields) do
      :ets.insert(:stats_controller_test_rates, {secondary_coin?, struct!(Token.null(), fields)})
    end

    defp use_secondary_coin_market_cap do
      config = Application.get_env(:explorer, Source) || []
      put_test_env(:explorer, Source, Keyword.put(config, :market_cap_use_secondary_coin?, true))
    end

    defp put_test_env(app, key, value) do
      previous = Application.fetch_env(app, key)
      Application.put_env(app, key, value)

      on_exit(fn ->
        case previous do
          {:ok, previous_value} -> Application.put_env(app, key, previous_value)
          :error -> Application.delete_env(app, key)
        end
      end)
    end

    defp clear_market_history_cache do
      ConCache.delete(MarketHistoryCache.cache_name(), MarketHistoryCache.updated_at_key())
      ConCache.delete(MarketHistoryCache.cache_name(), MarketHistoryCache.data_key())
    end
  end

  describe "/stats/charts/market" do
    setup do
      configuration = Application.get_env(:explorer, Explorer.Market.MarketHistoryCache)
      Application.put_env(:explorer, Explorer.Market.MarketHistoryCache, cache_period: 0)

      :ok

      on_exit(fn ->
        Application.put_env(:explorer, Explorer.Market.MarketHistoryCache, configuration)
      end)
    end

    test "get empty data", %{conn: conn} do
      request = get(conn, "/api/v2/stats/charts/market")
      assert response = json_response(request, 200)

      assert response["chart_data"] == []
    end
  end

  describe "/stats/charts/transactions" do
    test "get empty data", %{conn: conn} do
      request = get(conn, "/api/v2/stats/charts/transactions")
      assert response = json_response(request, 200)

      assert response["chart_data"] == []
    end
  end

  describe "/stats/hot-smart-contracts" do
    import Explorer.Factory
    alias Explorer.Repo
    alias Explorer.Stats.{HotSmartContracts, HotSmartContractsCache}

    @hot_smart_contracts_fetcher_supervisor Indexer.Fetcher.Stats.HotSmartContracts.Supervisor

    setup do
      init_value = Application.get_env(:block_scout_web, :hide_scam_addresses)
      hot_smart_contracts_cache_config = Application.get_env(:explorer, HotSmartContractsCache)
      hot_smart_contracts_fetcher_config = Application.get_env(:indexer, @hot_smart_contracts_fetcher_supervisor)
      clear_hot_smart_contracts_cache()

      Application.put_env(:indexer, @hot_smart_contracts_fetcher_supervisor, disabled?: false, enabled: true)

      on_exit(fn ->
        Application.put_env(:block_scout_web, :hide_scam_addresses, init_value)
        Application.put_env(:explorer, HotSmartContractsCache, hot_smart_contracts_cache_config)
        Application.put_env(:indexer, @hot_smart_contracts_fetcher_supervisor, hot_smart_contracts_fetcher_config)
        clear_hot_smart_contracts_cache()
      end)

      :ok
    end

    defp insert_hot_smart_contracts_daily(count, date \\ Date.utc_today(), scam \\ 0) do
      addresses = Enum.map(1..count, fn _ -> insert(:address) end)

      Enum.each(addresses, fn addr ->
        %HotSmartContracts{
          date: date,
          contract_address_hash: addr.hash,
          transactions_count: 1,
          total_gas_used: Decimal.new(21_000)
        }
        |> HotSmartContracts.changeset(%{})
        |> Repo.insert!()
      end)

      addresses
      |> Enum.take(-scam)
      |> Enum.each(fn addr -> insert(:scam_badge_to_address, address_hash: addr.hash) end)

      addresses
    end

    defp insert_transactions_in_last_seconds(count, seconds_ago, scam \\ 0) do
      now = DateTime.utc_now()
      from_ts = DateTime.add(now, -seconds_ago, :second)

      # Ensure strict boundary blocks exist
      some_block_in_beginning = insert(:block, timestamp: DateTime.add(from_ts, -1, :second))
      _from_block = insert(:block, timestamp: DateTime.add(from_ts, 1, :second))
      to_block = insert(:block, timestamp: DateTime.add(now, -1, :second))
      addresses = Enum.map(1..count, fn _ -> insert(:contract_address) end)

      Enum.each(addresses, fn addr ->
        insert(:transaction, to_address: addr)
        |> with_block(to_block, gas_used: 21_000)
      end)

      insert(:transaction, to_address: insert(:contract_address))
      |> with_block(some_block_in_beginning, gas_used: 21_000)

      addresses
      |> Enum.take(-scam)
      |> Enum.each(fn addr -> insert(:scam_badge_to_address, address_hash: addr.hash) end)

      addresses
    end

    defp clear_hot_smart_contracts_cache do
      Supervisor.terminate_child(Explorer.Supervisor, {ConCache, HotSmartContractsCache.cache_name()})
      Supervisor.restart_child(Explorer.Supervisor, {ConCache, HotSmartContractsCache.cache_name()})
    end

    test "returns 404 and runs no SQL queries for every scale when the functionality is disabled", %{conn: conn} do
      Application.put_env(:indexer, @hot_smart_contracts_fetcher_supervisor, disabled?: true, enabled: false)

      insert_hot_smart_contracts_daily(3, Date.add(Date.utc_today(), -1))
      insert_transactions_in_last_seconds(3, 300)

      test_pid = self()
      handler_id = "hot-smart-contracts-disabled-#{inspect(test_pid)}"

      # Requests are dispatched in the test process, so queries issued by
      # unrelated background processes are ignored.
      :telemetry.attach_many(
        handler_id,
        [[:explorer, :repo, :query], [:explorer, :repo, :replica1, :query]],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {:sql_query, metadata[:query]})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      for scale <- ~w(5m 1h 3h 1d 7d 30d) do
        request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: scale})

        assert %{"message" => "Hot smart-contracts functionality is disabled"} = json_response(request, 404)
      end

      # The gate runs before params validation, so invalid params get the same response.
      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "invalid"})
      assert %{"message" => "Hot smart-contracts functionality is disabled"} = json_response(request, 404)

      refute_received {:sql_query, _}
    end

    test "empty stats works for short scale", %{conn: conn} do
      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 0
    end

    test "empty stats works for long scale", %{conn: conn} do
      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "7d"})
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 0
    end

    # Daily scales pagination
    test "1d pagination", %{conn: conn} do
      insert_hot_smart_contracts_daily(55)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "1d"})
      assert %{"items" => items, "next_page_params" => next_page_params} = json_response(request, 200)

      assert length(items) == 50
      assert is_map(next_page_params)
      assert Map.has_key?(next_page_params, "contract_address_hash")
      assert Map.has_key?(next_page_params, "transactions_count")
      assert Map.has_key?(next_page_params, "total_gas_used")

      request = get(conn, "/api/v2/stats/hot-smart-contracts", Map.merge(next_page_params, %{scale: "1d"}))
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 5
    end

    test "7d pagination", %{conn: conn} do
      insert_hot_smart_contracts_daily(55)

      insert_hot_smart_contracts_daily(55, Date.add(Date.utc_today(), -8))

      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "7d"})
      assert %{"items" => items, "next_page_params" => next_page_params} = json_response(request, 200)

      assert length(items) == 50
      assert is_map(next_page_params)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", Map.merge(next_page_params, %{scale: "7d"}))
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 5
    end

    test "30d pagination", %{conn: conn} do
      insert_hot_smart_contracts_daily(55)

      insert_hot_smart_contracts_daily(55, Date.add(Date.utc_today(), -31))

      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "30d"})
      assert %{"items" => items, "next_page_params" => next_page_params} = json_response(request, 200)

      assert length(items) == 50
      assert is_map(next_page_params)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", Map.merge(next_page_params, %{scale: "30d"}))
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 5
    end

    # Daily scales scam toggle
    test "1d scam toggle respects cookie and hide config", %{conn: conn} do
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)

      [normal | [scam | _]] = insert_hot_smart_contracts_daily(2, Date.utc_today(), 1)

      # Without cookie -> hide scam
      request1 = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "1d"})
      resp1 = json_response(request1, 200)
      hashes1 = Enum.map(resp1["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes1
      refute Address.checksum(scam.hash) in hashes1

      # With cookie -> show scam
      request2 =
        conn
        |> put_req_cookie("show_scam_tokens", "true")
        |> get("/api/v2/stats/hot-smart-contracts", %{scale: "1d"})

      resp2 = json_response(request2, 200)
      hashes2 = Enum.map(resp2["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes2
      assert Address.checksum(scam.hash) in hashes2
    end

    # Seconds scales pagination (seed once covers all three)
    test "5m pagination", %{conn: conn} do
      insert_transactions_in_last_seconds(55, 300)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      assert %{"items" => items, "next_page_params" => next_page_params} = json_response(request, 200)
      assert length(items) == 50
      assert is_map(next_page_params)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", Map.merge(next_page_params, %{scale: "5m"}))
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 5
    end

    test "1h pagination", %{conn: conn} do
      insert_transactions_in_last_seconds(55, 3600)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "1h"})
      assert %{"items" => items, "next_page_params" => next_page_params} = json_response(request, 200)
      assert length(items) == 50
      assert is_map(next_page_params)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", Map.merge(next_page_params, %{scale: "1h"}))
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 5
    end

    test "3h pagination", %{conn: conn} do
      addresses = insert_transactions_in_last_seconds(55, 10800)

      Enum.map(addresses, fn addr -> to_string(addr.hash) end)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "3h"})
      assert %{"items" => items, "next_page_params" => next_page_params} = json_response(request, 200)
      assert length(items) == 50
      assert is_map(next_page_params)

      request = get(conn, "/api/v2/stats/hot-smart-contracts", Map.merge(next_page_params, %{scale: "3h"}))
      assert %{"items" => items, "next_page_params" => nil} = json_response(request, 200)
      assert length(items) == 5
    end

    # Seconds scales scam toggle
    test "5m scam toggle respects cookie and hide config", %{conn: conn} do
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)

      [normal | [scam | _]] = insert_transactions_in_last_seconds(2, 300, 1)

      request1 = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      resp1 = json_response(request1, 200)
      hashes1 = Enum.map(resp1["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes1
      refute Address.checksum(scam.hash) in hashes1

      request2 =
        conn
        |> put_req_cookie("show_scam_tokens", "true")
        |> get("/api/v2/stats/hot-smart-contracts", %{scale: "5m"})

      resp2 = json_response(request2, 200)
      hashes2 = Enum.map(resp2["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes2
      assert Address.checksum(scam.hash) in hashes2
    end

    test "1h scam toggle respects cookie and hide config", %{conn: conn} do
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)

      [normal | [scam | _]] = insert_transactions_in_last_seconds(2, 300, 1)

      request1 = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "1h"})
      resp1 = json_response(request1, 200)
      hashes1 = Enum.map(resp1["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes1
      refute Address.checksum(scam.hash) in hashes1

      request2 =
        conn
        |> put_req_cookie("show_scam_tokens", "true")
        |> get("/api/v2/stats/hot-smart-contracts", %{scale: "1h"})

      resp2 = json_response(request2, 200)
      hashes2 = Enum.map(resp2["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes2
      assert Address.checksum(scam.hash) in hashes2
    end

    test "3h scam toggle respects cookie and hide config", %{conn: conn} do
      Application.put_env(:block_scout_web, :hide_scam_addresses, true)

      [normal | [scam | _]] = insert_transactions_in_last_seconds(2, 300, 1)

      request1 = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "3h"})
      resp1 = json_response(request1, 200)
      hashes1 = Enum.map(resp1["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes1
      refute Address.checksum(scam.hash) in hashes1

      request2 =
        conn
        |> put_req_cookie("show_scam_tokens", "true")
        |> get("/api/v2/stats/hot-smart-contracts", %{scale: "3h"})

      resp2 = json_response(request2, 200)
      hashes2 = Enum.map(resp2["items"], fn %{"contract_address" => %{"hash" => h}} -> h end)
      assert Address.checksum(normal.hash) in hashes2
      assert Address.checksum(scam.hash) in hashes2
    end

    test "seconds scales are cached independently by scale", %{conn: conn} do
      insert_transactions_in_last_seconds(1, 300)

      first_5m_request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      assert %{"items" => first_5m_items} = json_response(first_5m_request, 200)
      assert length(first_5m_items) == 1

      insert_transactions_in_last_seconds(1, 300)

      second_5m_request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      assert %{"items" => second_5m_items} = json_response(second_5m_request, 200)
      assert length(second_5m_items) == 1

      first_1h_request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "1h"})
      assert %{"items" => first_1h_items} = json_response(first_1h_request, 200)

      # each insert_transactions_in_last_seconds(1, 300) inserts 1 more transaction which is older than 5 minutes, but not older than 1 hour
      assert length(first_1h_items) == 4
    end

    test "seconds scale cache expires according to ttl", %{conn: conn} do
      Application.put_env(:explorer, HotSmartContractsCache, %{
        "5m" => 100,
        "1h" => :timer.minutes(6),
        "3h" => :timer.minutes(18)
      })

      insert_transactions_in_last_seconds(1, 300)

      first_request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      assert %{"items" => first_items} = json_response(first_request, 200)
      assert length(first_items) == 1

      insert_transactions_in_last_seconds(1, 300)

      cached_request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      assert %{"items" => cached_items} = json_response(cached_request, 200)
      assert length(cached_items) == 1

      Process.sleep(2000)

      expired_cache_request = get(conn, "/api/v2/stats/hot-smart-contracts", %{scale: "5m"})
      assert %{"items" => expired_cache_items} = json_response(expired_cache_request, 200)
      # hot contracts are extracted by block range, so even block older than 5 minutes is included
      assert length(expired_cache_items) == 3
    end
  end
end
