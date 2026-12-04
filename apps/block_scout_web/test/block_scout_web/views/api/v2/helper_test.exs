# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.HelperTest do
  use BlockScoutWeb.ConnCase, async: true

  alias BlockScoutWeb.API.V2.Helper
  alias Explorer.Market.MarketHistory

  describe "historic_exchange_rates/1" do
    test "loads the rates of the past dates only" do
      today = Date.utc_today()
      yesterday = Date.add(today, -1)
      insert(:market_history, date: yesterday, closing_price: Decimal.new("1.25"))
      insert(:market_history, date: today, closing_price: Decimal.new("2.50"))

      rates =
        Helper.historic_exchange_rates([
          DateTime.new!(yesterday, ~T[23:59:59]),
          DateTime.new!(today, ~T[00:00:00]),
          nil
        ])

      assert Map.keys(rates) == [yesterday]
      assert rates[yesterday].fiat_value == Decimal.new("1.25")
    end
  end

  describe "historic_exchange_rate/2" do
    test "returns the preloaded rate of the date for a timestamp of yesterday" do
      # the last second of yesterday is less than 24 hours ago
      timestamp = DateTime.new!(Date.add(Date.utc_today(), -1), ~T[23:59:59])

      assert Helper.historic_exchange_rate(timestamp, preloaded_rates(timestamp)) == Decimal.new("1.25")
    end

    test "returns nil for a timestamp of today even if the rate of its date is preloaded" do
      timestamp = DateTime.new!(Date.utc_today(), ~T[00:00:00])

      assert Helper.historic_exchange_rate(timestamp, preloaded_rates(timestamp)) == nil
    end

    test "returns nil if the rate of the date is not preloaded" do
      timestamp = DateTime.new!(Date.add(Date.utc_today(), -1), ~T[12:00:00])

      assert Helper.historic_exchange_rate(timestamp, %{}) == nil
    end
  end

  defp preloaded_rates(timestamp) do
    date = DateTime.to_date(timestamp)

    %{date => MarketHistory.to_token(%MarketHistory{date: date, closing_price: Decimal.new("1.25")})}
  end
end
