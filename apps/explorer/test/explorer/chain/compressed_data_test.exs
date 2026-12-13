# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.CompressedDataTest do
  use ExUnit.Case, async: true

  alias Explorer.Chain.{CompressedData, Data}

  describe "load/1" do
    test "loads a dumped value" do
      bytes = :binary.copy(<<1, 2, 3>>, 100)

      assert {:ok, dumped} = CompressedData.dump(%Data{bytes: bytes})
      assert {:ok, %Data{bytes: ^bytes}} = CompressedData.load(dumped)
    end

    test "returns :error for a value whose compressed data does not match its size prefix" do
      assert :error = CompressedData.load(<<0, 0, 0, 10, 1, 2, 3>>)
    end

    test "returns :error for a value shorter than its 4-byte size prefix" do
      for value <- [<<>>, <<1>>, <<1, 2>>, <<1, 2, 3>>] do
        assert :error = CompressedData.load(value)
      end
    end
  end
end
