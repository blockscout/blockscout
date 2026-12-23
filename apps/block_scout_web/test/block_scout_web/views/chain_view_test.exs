# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.ChainViewTest do
  use ExUnit.Case, async: true

  alias BlockScoutWeb.ChainView

  describe "format_currency_value/2" do
    test "returns an empty string for nil" do
      assert ChainView.format_currency_value(nil) == ""
      assert ChainView.format_currency_value(nil, "@") == ""
    end

    test "returns N/A for values that are neither floats nor decimals" do
      assert ChainView.format_currency_value(5) == "N/A"
      assert ChainView.format_currency_value("5.0") == "N/A"
    end

    test "returns zero for negative values" do
      assert ChainView.format_currency_value(-0.5) == "$0.00"
      assert ChainView.format_currency_value(-1_000.0, "@") == "@0.00"
    end

    test "reports values below the smallest displayed amount" do
      assert ChainView.format_currency_value(0.0) == "Less than $0.000001"
      assert ChainView.format_currency_value(0.0000001) == "Less than $0.000001"
      assert ChainView.format_currency_value(0.0000001, "@") == "Less than @0.000001"
    end

    test "formats values below 1 with six fraction digits" do
      assert ChainView.format_currency_value(0.000001) == "$0.000001"
      assert ChainView.format_currency_value(0.5) == "$0.500000"
      assert ChainView.format_currency_value(0.999999) == "$0.999999"
    end

    test "rounds values below 1 half up at the sixth fraction digit" do
      assert ChainView.format_currency_value(0.1234564) == "$0.123456"
      assert ChainView.format_currency_value(0.1234565) == "$0.123457"
    end

    test "formats values from 1 up to 100,000 with two fraction digits and delimiters" do
      assert ChainView.format_currency_value(1.0) == "$1.00"
      assert ChainView.format_currency_value(1_234.5) == "$1,234.50"
      assert ChainView.format_currency_value(99_999.99) == "$99,999.99"
    end

    test "rounds values from 1 up to 100,000 half up at the second fraction digit" do
      assert ChainView.format_currency_value(12.344) == "$12.34"
      assert ChainView.format_currency_value(12.345) == "$12.35"
      assert ChainView.format_currency_value(99_999.995) == "$100,000.00"
    end

    test "formats values from 100,000 up to a million without fraction digits" do
      assert ChainView.format_currency_value(100_000.0) == "$100,000"
      assert ChainView.format_currency_value(100_000.4) == "$100,000"
      assert ChainView.format_currency_value(100_000.5) == "$100,001"
      assert ChainView.format_currency_value(999_999.5) == "$1,000,000"
    end

    test "formats values from one million to 999 million in short form" do
      assert ChainView.format_currency_value(1_000_000.0) == "$1.00M"
      assert ChainView.format_currency_value(2_500_000.0) == "$2.50M"
      assert ChainView.format_currency_value(999_000_000.0) == "$999.00M"
    end

    test "ignores the symbol for values in short form" do
      assert ChainView.format_currency_value(2_500_000.0, "@") == "$2.50M"
    end

    test "formats values above 999 million without fraction digits" do
      assert ChainView.format_currency_value(999_000_000.5) == "$999,000,001"
      assert ChainView.format_currency_value(1_234_567_890_000.0) == "$1,234,567,890,000"
    end

    test "uses the given symbol as a prefix" do
      assert ChainView.format_currency_value(0.5, "@") == "@0.500000"
      assert ChainView.format_currency_value(1_234.5, "@") == "@1,234.50"
      assert ChainView.format_currency_value(100_000.5, "@") == "@100,001"
    end

    test "formats decimals the same way as floats" do
      assert ChainView.format_currency_value(Decimal.new("0.5")) == "$0.500000"
      assert ChainView.format_currency_value(Decimal.new("1234.567")) == "$1,234.57"
      assert ChainView.format_currency_value(Decimal.new("2500000"), "@") == "$2.50M"
      assert ChainView.format_currency_value(Decimal.new("-3")) == "$0.00"
    end
  end

  describe "format_usd_value/1" do
    test "returns an empty string for nil" do
      assert ChainView.format_usd_value(nil) == ""
    end

    test "appends the USD suffix to formatted floats and decimals" do
      assert ChainView.format_usd_value(42.5) == "$42.50 USD"
      assert ChainView.format_usd_value(Decimal.new("42.5")) == "$42.50 USD"
    end
  end
end
