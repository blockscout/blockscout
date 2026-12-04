# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.HelperTest do
  use ExUnit.Case
  alias Explorer.Helper
  alias Explorer.Chain.Data

  describe "parse_decimal/1" do
    test "parses values longer than the default Decimal limit of 34 digits" do
      max_uint256 = Bitwise.bsl(1, 256) - 1

      assert {decimal, ""} = Helper.parse_decimal(Integer.to_string(max_uint256))
      assert Decimal.to_integer(decimal) == max_uint256
    end

    test "returns the unparsed remainder" do
      assert {decimal, "abc"} = Helper.parse_decimal("1.5abc")
      assert Decimal.equal?(decimal, Decimal.new("1.5"))
    end

    test "returns an error for a non-numeric string" do
      assert Helper.parse_decimal("abc") == :error
    end

    test "returns an error for values longer than 78 digits" do
      assert Helper.parse_decimal(String.duplicate("9", 79)) == :error
    end
  end

  describe "string_to_decimal!/1" do
    test "converts values longer than the default Decimal limit of 34 digits" do
      max_uint128 = Bitwise.bsl(1, 128) - 1

      assert max_uint128 |> Integer.to_string() |> Helper.string_to_decimal!() |> Decimal.to_integer() == max_uint128
    end

    test "raises for values longer than 78 digits" do
      assert_raise Decimal.Error, fn -> Helper.string_to_decimal!(String.duplicate("9", 79)) end
    end

    test "raises for a non-numeric string" do
      assert_raise Decimal.Error, fn -> Helper.string_to_decimal!("abc") end
    end
  end

  describe "decode_data/2" do
    test "decodes 0x starting bytes" do
      data = "0x3078f11400000000000000000000000000000000000000000000000000000000"
      types = [{:uint, 32}]

      assert [
               21_924_702_239_838_702_630_355_123_058_721_243_447_914_074_382_437_861_546_344_133_536_048_966_795_264
             ] ==
               Helper.decode_data(data, types)
    end

    test "decodes 0x starting bytes with %Data{} struct" do
      data = %Data{
        bytes: <<48, 120, 241, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0>>
      }

      types = [{:uint, 32}]

      assert [
               21_924_702_239_838_702_630_355_123_058_721_243_447_914_074_382_437_861_546_344_133_536_048_966_795_264
             ] ==
               Helper.decode_data(data, types)
    end
  end

  describe "chain_type_field/3" do
    test "returns the field value when the struct has the field" do
      assert Helper.chain_type_field(%Data{bytes: <<1>>}, :bytes) == <<1>>
    end

    test "returns nil when the field is missing" do
      assert Helper.chain_type_field(%Data{bytes: <<1>>}, :missing_field) == nil
    end

    test "returns the default when the field is missing" do
      assert Helper.chain_type_field(%Data{bytes: <<1>>}, :missing_field, []) == []
    end
  end
end
