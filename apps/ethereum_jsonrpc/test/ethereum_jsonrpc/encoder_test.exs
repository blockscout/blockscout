# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.EncoderTest do
  use ExUnit.Case, async: true

  doctest EthereumJSONRPC.Encoder

  alias EthereumJSONRPC.{Bytes, Encoder}

  describe "encode_function_call/2" do
    test "generates the correct encoding with no arguments" do
      function_selector = %ABI.FunctionSelector{
        function: "get",
        returns: {:uint, 256},
        types: []
      }

      assert Encoder.encode_function_call(function_selector, []) == "0x6d4ce63c"
    end

    test "generates the correct encoding with arguments" do
      function_selector = %ABI.FunctionSelector{
        function: "get",
        returns: {:uint, 256},
        types: [{:uint, 256}]
      }

      assert Encoder.encode_function_call(function_selector, [10]) ==
               "0x9507d39a000000000000000000000000000000000000000000000000000000000000000a"
    end

    test "generates the correct encoding with string argument" do
      function_selector = %ABI.FunctionSelector{
        function: "isNewsletterCoverFullyClaimed",
        input_names: ["newsletterId"],
        inputs_indexed: nil,
        return_names: [""],
        returns: [:bool],
        state_mutability: :view,
        type: :function,
        types: [:string]
      }

      assert Encoder.encode_function_call(function_selector, ["6564f5623e2a9f0001cb7fee"]) ==
               "0xa07a712d000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000183635363466353632336532613966303030316362376665650000000000000000"
    end

    test "generates the correct encoding with string started with 0x" do
      function_selector = %ABI.FunctionSelector{
        function: "isNewsletterCoverFullyClaimed",
        input_names: ["newsletterId"],
        inputs_indexed: nil,
        return_names: [""],
        returns: [:bool],
        state_mutability: :view,
        type: :function,
        types: [:string]
      }

      assert Encoder.encode_function_call(function_selector, ["0x123"]) ==
               "0xa07a712d000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000053078313233000000000000000000000000000000000000000000000000000000"
    end

    test "generates the correct encoding with addresses arguments" do
      function_selector = %ABI.FunctionSelector{
        function: "tokens",
        returns: {:uint, 256},
        types: [:address, :address]
      }

      args = ["0xdab1c67232f92b7707f49c08047b96a4db7a9fc6", "0x6937cb25eb54bc013b9c13c47ab38eb63edd1493"]

      assert Encoder.encode_function_call(function_selector, args) ==
               "0x508493bc000000000000000000000000dab1c67232f92b7707f49c08047b96a4db7a9fc60000000000000000000000006937cb25eb54bc013b9c13c47ab38eb63edd1493"
    end
  end

  describe "decode_result/2" do
    test "correctly decodes the blockchain result" do
      result = %{
        id: "sum",
        jsonrpc: "2.0",
        result: "0x000000000000000000000000000000000000000000000000000000000000002a"
      }

      selector = %ABI.FunctionSelector{
        function: "get",
        returns: {:uint, 256},
        types: [{:uint, 256}]
      }

      assert Encoder.decode_result(result, selector) == {"sum", {:ok, [42]}}
    end

    test "correctly handles the blockchain error response" do
      result = %{
        error: %{
          code: -32602,
          message: "Invalid params: Invalid hex: Invalid character 'x' at position 134."
        },
        id: "sum",
        jsonrpc: "2.0"
      }

      selector = %ABI.FunctionSelector{
        function: "get",
        returns: {:uint, 256},
        types: [{:uint, 256}]
      }

      assert Encoder.decode_result(result, selector) ==
               {"sum", {:error, "(-32602) Invalid params: Invalid hex: Invalid character 'x' at position 134."}}
    end

    test "correctly handles the blockchain error response with returning error as map without data" do
      result = %{
        error: %{
          code: -32602,
          message: "Invalid params: Invalid hex: Invalid character 'x' at position 134."
        },
        id: "sum",
        jsonrpc: "2.0"
      }

      selector = %ABI.FunctionSelector{
        function: "get",
        returns: {:uint, 256},
        types: [{:uint, 256}]
      }

      assert Encoder.decode_result(result, selector, true) ==
               {"sum",
                {:error,
                 %{code: -32602, message: "Invalid params: Invalid hex: Invalid character 'x' at position 134."}}}
    end

    test "correctly handles the blockchain error response with returning error as map with data" do
      result = %{
        error: %{
          code: -32602,
          message: "Invalid params: Invalid hex: Invalid character 'x' at position 134.",
          data: "0x01"
        },
        id: "sum",
        jsonrpc: "2.0"
      }

      selector = %ABI.FunctionSelector{
        function: "get",
        returns: {:uint, 256},
        types: [{:uint, 256}]
      }

      assert Encoder.decode_result(result, selector, true) ==
               {"sum",
                {:error,
                 %{
                   code: -32602,
                   message: "Invalid params: Invalid hex: Invalid character 'x' at position 134.",
                   data: "0x01"
                 }}}
    end

    test "correctly decodes string types" do
      result =
        "0x0000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000000000000000000000000000000441494f4e00000000000000000000000000000000000000000000000000000000"

      selector = %ABI.FunctionSelector{function: "name", types: [], returns: [:string]}

      assert Encoder.decode_result(%{id: "storedName", result: result}, selector) == {"storedName", {:ok, ["AION"]}}
    end

    test "wraps bytes into Bytes struct" do
      assert decode([<<1, 2, 3>>], [:bytes]) == [%Bytes{bytes: <<1, 2, 3>>}]
      assert decode([<<>>], [:bytes]) == [%Bytes{bytes: <<>>}]
      assert decode([<<7::256>>], [{:bytes, 32}]) == [%Bytes{bytes: <<7::256>>}]
    end

    test "keeps bytes that look like a 0x-prefixed string distinguishable from a hex string" do
      result = %{id: "getData", result: "0x3078313233343536373839404142434400000000000000000000000000000000"}
      selector = %ABI.FunctionSelector{function: "getData", types: [], returns: [{:bytes, 16}]}

      assert {"getData", {:ok, [%Bytes{bytes: "0x123456789@ABCD"} = data]}} = Encoder.decode_result(result, selector)
      assert to_string(data) == "0x30783132333435363738394041424344"
    end

    test "wraps bytes nested in arrays and tuples" do
      a = <<1::256>>
      b = <<2::256>>

      assert decode([[a, b]], [{:array, {:bytes, 32}}]) == [[%Bytes{bytes: a}, %Bytes{bytes: b}]]
      assert decode([[a, b]], [{:array, {:bytes, 32}, 2}]) == [[%Bytes{bytes: a}, %Bytes{bytes: b}]]
      assert decode([[[a], [b]]], [{:array, {:array, {:bytes, 32}}}]) == [[[%Bytes{bytes: a}], [%Bytes{bytes: b}]]]

      assert decode([[{5, <<9>>, [a]}]], [{:array, {:tuple, [{:uint, 256}, :bytes, {:array, {:bytes, 32}}]}}]) ==
               [[{5, %Bytes{bytes: <<9>>}, [%Bytes{bytes: a}]}]]
    end

    test "doesn't wrap values of other types" do
      address = <<1::160>>

      assert decode([address, "text", true, [address], {address, "text"}], [
               :address,
               :string,
               :bool,
               {:array, :address},
               {:tuple, [:address, :string]}
             ]) == ["0x0000000000000000000000000000000000000001", "text", true, [address], {address, "text"}]
    end

    test "prefers the first selector that decodes the result" do
      string_selector = %ABI.FunctionSelector{function: "name", types: [], returns: [:string]}
      bytes_selector = %ABI.FunctionSelector{function: "name", types: [], returns: [{:bytes, 32}]}
      selectors = [string_selector, bytes_selector]

      string_result = %{id: 0, result: encode(["Maker"], [:string])}
      assert Encoder.decode_result(string_result, selectors) == {0, {:ok, ["Maker"]}}

      bytes = String.pad_trailing("Maker", 32, <<0>>)
      bytes_result = %{id: 0, result: encode([bytes], [{:bytes, 32}])}
      assert Encoder.decode_result(bytes_result, selectors) == {0, {:ok, [%Bytes{bytes: bytes}]}}
    end
  end

  defp decode(values, types) do
    selector = %ABI.FunctionSelector{function: "get", types: [], returns: types}

    {0, {:ok, decoded}} = Encoder.decode_result(%{id: 0, result: encode(values, types)}, selector)

    decoded
  end

  defp encode(values, types) do
    "0x" <> (values |> ABI.TypeEncoder.encode_raw(types, :standard) |> Base.encode16(case: :lower))
  end
end
