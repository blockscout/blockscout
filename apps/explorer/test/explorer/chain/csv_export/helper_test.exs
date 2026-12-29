# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.CsvExport.HelperTest do
  use Explorer.DataCase, async: true

  alias Explorer.Chain.CsvExport.Helper

  setup do
    original_config = Application.get_env(:explorer, Explorer.Chain.CsvExport)

    Application.put_env(:explorer, Explorer.Chain.CsvExport, [
      {:async?, false}
      | (original_config || []) |> Keyword.drop([:async?])
    ])

    on_exit(fn ->
      if original_config do
        Application.put_env(:explorer, Explorer.Chain.CsvExport, original_config)
      else
        Application.delete_env(:explorer, Explorer.Chain.CsvExport)
      end
    end)

    :ok
  end

  describe "block_from_period/2" do
    test "returns nil bounds when periods are missing or empty" do
      assert Helper.block_from_period(nil, nil) == {nil, nil}
      assert Helper.block_from_period("", "") == {nil, nil}
      assert Helper.block_from_period(nil, "") == {nil, nil}
    end

    test "resolves only the provided bound and leaves the other unbounded" do
      insert(:block, number: 100, timestamp: ~U[2023-01-02 12:00:00Z])

      assert {100, nil} = Helper.block_from_period("2023-01-01", nil)
      assert {nil, 100} = Helper.block_from_period("", "2023-01-03")
    end
  end

  describe "valid_filter?/3" do
    test "returns true for valid address filter to" do
      assert Helper.valid_filter?("address", "to", "transactions") == true
      assert Helper.valid_filter?("address", "to", "token-transfers") == true
      assert Helper.valid_filter?("address", "to", "internal-transactions") == true
    end

    test "returns true for valid address filter from" do
      assert Helper.valid_filter?("address", "from", "transactions") == true
    end

    test "returns false for invalid filter type" do
      assert Helper.valid_filter?("invalid", "to", "transactions") == false
    end

    test "returns false for invalid filter value for address" do
      assert Helper.valid_filter?("address", "invalid", "transactions") == false
    end

    test "returns false for nil or empty filter value" do
      refute Helper.valid_filter?("address", nil, "transactions")
      refute Helper.valid_filter?("address", "", "transactions")
    end
  end

  describe "supported_filters/1" do
    test "returns correct filters for each type" do
      assert Helper.supported_filters("internal-transactions") == ["address"]
      assert Helper.supported_filters("transactions") == ["address"]
      assert Helper.supported_filters("token-transfers") == ["address"]
      assert Helper.supported_filters("logs") == ["topic"]
      assert Helper.supported_filters("unknown") == []
    end
  end

  describe "async_enabled?/0" do
    test "returns config value" do
      Application.put_env(:explorer, Explorer.Chain.CsvExport, [async?: false] ++ [])
      assert Helper.async_enabled?() == false

      Application.put_env(:explorer, Explorer.Chain.CsvExport, [async?: true] ++ [])
      assert Helper.async_enabled?() == true
    end
  end

  describe "advanced_filters_async_enabled?/0" do
    test "returns config value, independently of async?" do
      config = Application.get_env(:explorer, Explorer.Chain.CsvExport)

      Application.put_env(
        :explorer,
        Explorer.Chain.CsvExport,
        Keyword.merge(config, async?: false, advanced_filters_async?: true)
      )

      assert Helper.advanced_filters_async_enabled?() == true

      Application.put_env(
        :explorer,
        Explorer.Chain.CsvExport,
        Keyword.merge(config, async?: true, advanced_filters_async?: false)
      )

      assert Helper.advanced_filters_async_enabled?() == false
    end

    test "returns false when not configured" do
      config = Application.get_env(:explorer, Explorer.Chain.CsvExport)
      Application.put_env(:explorer, Explorer.Chain.CsvExport, Keyword.delete(config, :advanced_filters_async?))

      assert Helper.advanced_filters_async_enabled?() == false
    end
  end

  describe "dump_to_stream/1" do
    test "produces CSV-formatted stream" do
      rows = [["a", "b", "c"], ["1", "2", "3"]]
      stream = Helper.dump_to_stream(rows)

      result = stream |> Enum.to_list() |> Enum.join("")
      assert result =~ "a,b,c"
      assert result =~ "1,2,3"
    end

    test "neutralizes the cells a spreadsheet would evaluate as formulas" do
      rows = [["=1+1", "+SUM(A1:A2)", "-2+3", "@cmd", ~s|=HYPERLINK("https://example.com","x")|]]

      assert dump(rows) == ~s|'=1+1,'+SUM(A1:A2),'-2+3,'@cmd,"'=HYPERLINK(""https://example.com"",""x"")"\r\n|
    end

    test "neutralizes a formula hidden behind whitespace" do
      rows = [[" =1+1", "\t=1+1", "\n=1+1", "\r=1+1"]]

      assert dump(rows) == ~s|' =1+1,'\t=1+1,"\n'=1+1","\r'=1+1"\r\n|
    end

    test "quotes a lone carriage return, so that it cannot start a new row with a formula" do
      assert dump([["0xaa", "USD\r=1+1", 18]]) == ~s|0xaa,"USD\r'=1+1",18\r\n|
    end

    test "neutralizes a formula after a semicolon or a line break inside a cell" do
      assert dump([["x;=1+1;y", "x\n@cmd", "x; +1+1"]]) == ~s|x;'=1+1;y,"x\n'@cmd",x;' +1+1\r\n|
    end

    test "neutralizes the cells that are not strings" do
      assert dump([[:"=1+1", ~c"@cmd"]]) == "'=1+1,'@cmd\r\n"
    end

    test "keeps numbers and regular text unchanged" do
      rows = [
        [
          -5,
          -1.5,
          Decimal.new("-1.5"),
          "-42",
          "-0.001",
          "+7",
          "-1.5E+3",
          "100",
          "USDT",
          "a=b",
          "USD-C",
          "2026-01-01 00:00:00Z",
          nil,
          :ok,
          ""
        ]
      ]

      assert dump(rows) == "-5,-1.5,-1.5,-42,-0.001,+7,-1.5E+3,100,USDT,a=b,USD-C,2026-01-01 00:00:00Z,,ok,\r\n"
    end
  end

  doctest Helper, only: [sanitize_cell: 1]

  defp dump(rows) do
    rows |> Helper.dump_to_stream() |> Enum.join("")
  end
end
