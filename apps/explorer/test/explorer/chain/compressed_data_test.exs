# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.CompressedDataTest do
  use ExUnit.Case, async: true

  alias Explorer.Chain.{CompressedData, Data}

  # Values already stored in the database must stay readable, and newly stored values must not change their
  # encoding, whichever NimbleLZ4 version or scheduler variant does the work.
  describe "dump/1" do
    test "produces the stored format for small values" do
      assert {:ok, <<0, 0, 0, 0, 0>>} = CompressedData.dump(%Data{bytes: <<>>})
      assert {:ok, <<0, 0, 0, 3, 48, 1, 2, 3>>} = CompressedData.dump(%Data{bytes: <<1, 2, 3>>})

      assert {:ok, <<0, 0, 0, 48, 31, 171, 1, 0, 20, 128, 1, 2, 3, 4, 5, 6, 7, 8>>} =
               CompressedData.dump(%Data{bytes: :binary.copy(<<0xAB>>, 40) <> <<1, 2, 3, 4, 5, 6, 7, 8>>})
    end

    test "produces the stored format for large values" do
      assert_dump_digest(
        :binary.copy(<<0, 1, 2, 3, 4, 5, 6, 7>>, 2_048),
        "09ce55c1e6be14646769e17c5ccd82a4ed817bdbef0b368481ded9183fe5a0c0"
      )

      assert_dump_digest(
        :binary.copy(<<1, 2, 3>>, 30_000),
        "610805912013b5cbdbeeb44d708f165bf1456e73c04c9050ba30199b2f0df7fa"
      )
    end
  end

  describe "load/1" do
    test "loads a dumped value" do
      bytes = :binary.copy(<<1, 2, 3>>, 100)

      assert {:ok, dumped} = CompressedData.dump(%Data{bytes: bytes})
      assert {:ok, %Data{bytes: ^bytes}} = CompressedData.load(dumped)
    end

    test "round-trips values of various sizes" do
      for size <- [0, 1, 300, 16_383, 16_384, 16_385, 100_000] do
        bytes = :crypto.strong_rand_bytes(div(size, 2)) <> :binary.copy(<<0>>, size - div(size, 2))

        assert {:ok, dumped} = CompressedData.dump(%Data{bytes: bytes})
        assert {:ok, %Data{bytes: ^bytes}} = CompressedData.load(dumped)
      end
    end

    test "returns :error for a value whose compressed data does not match its size prefix" do
      assert :error = CompressedData.load(<<0, 0, 0, 10, 1, 2, 3>>)
    end

    test "returns :error for a value shorter than its 4-byte size prefix" do
      for value <- [<<>>, <<1>>, <<1, 2>>, <<1, 2, 3>>] do
        assert :error = CompressedData.load(value)
      end
    end

    test "returns :error for nil" do
      assert :error = CompressedData.load(nil)
    end
  end

  defp assert_dump_digest(bytes, expected_sha256) do
    assert {:ok, dumped} = CompressedData.dump(%Data{bytes: bytes})
    assert Base.encode16(:crypto.hash(:sha256, dumped), case: :lower) == expected_sha256
  end
end
