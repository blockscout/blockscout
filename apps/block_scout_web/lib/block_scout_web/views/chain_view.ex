# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.ChainView do
  use BlockScoutWeb, :view

  require Decimal
  import BlockScoutWeb.API.V2.Helper, only: [market_cap: 2]

  alias BlockScoutWeb.Cldr.Number, as: CldrNumber
  alias BlockScoutWeb.LayoutView
  alias Explorer.Chain.Cache.GasPriceOracle

  def format_usd_value(nil), do: ""

  def format_usd_value(value) do
    if Decimal.is_decimal(value) do
      "#{format_currency_value(Decimal.to_float(value))} USD"
    else
      "#{format_currency_value(value)} USD"
    end
  end

  def format_currency_value(value, symbol \\ "$")

  def format_currency_value(nil, _symbol), do: ""

  def format_currency_value(%Decimal{} = value, symbol) do
    value
    |> Decimal.to_float()
    |> format_currency_value(symbol)
  end

  def format_currency_value(value, _symbol) when not is_float(value) do
    "N/A"
  end

  def format_currency_value(value, symbol) when is_float(value) and value < 0 do
    "#{symbol}0.00"
  end

  def format_currency_value(value, symbol) when is_float(value) and value < 0.000001 do
    "Less than #{symbol}0.000001"
  end

  def format_currency_value(value, symbol) when is_float(value) and value < 1 do
    delimited_currency(value, symbol, "#,##0.000000")
  end

  def format_currency_value(value, symbol) when is_float(value) and value < 100_000 do
    delimited_currency(value, symbol, "#,##0.00")
  end

  def format_currency_value(value, _symbol) when value >= 1_000_000 and value <= 999_000_000 do
    {:ok, value} = Cldr.Number.to_string(value, format: :short, currency: :USD, fractional_digits: 2)
    value
  end

  def format_currency_value(value, symbol) when is_float(value) do
    delimited_currency(round(value), symbol, "#,##0")
  end

  # Formats a non-negative number with thousands delimiters and a fixed number of
  # fraction digits, prefixed with an arbitrary (not necessarily ISO) symbol.
  @spec delimited_currency(number(), String.t(), String.t()) :: String.t()
  defp delimited_currency(value, symbol, format) do
    symbol <> CldrNumber.to_string!(value, format: format, rounding_mode: :half_up)
  end

  defp gas_prices do
    case GasPriceOracle.get_gas_prices() do
      {:ok, gas_prices} ->
        %{slow: gas_prices[:slow][:price], average: gas_prices[:average][:price], fast: gas_prices[:fast][:price]}

      _ ->
        nil
    end
  end
end
