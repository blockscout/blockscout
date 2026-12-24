# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.Encoder do
  @moduledoc """
  Deals with encoding and decoding data to be sent to, or that is
  received from, the blockchain.
  """

  alias ABI.TypeDecoder
  alias EthereumJSONRPC.Bytes

  @doc """
  Given a function selector and a list of arguments, returns their encoded versions.

  This is what is expected on the Json RPC data parameter.
  """
  @spec encode_function_call(ABI.FunctionSelector.t(), [term()]) :: String.t()
  def encode_function_call(function_selector, args) when is_list(args) do
    parsed_args = parse_args(args, function_selector.types)

    encoded_args =
      function_selector
      |> ABI.encode(parsed_args)
      |> Base.encode16(case: :lower)

    "0x" <> encoded_args
  end

  def encode_function_call(function_selector, args), do: encode_function_call(function_selector, [args])

  defp parse_args(args, {:array, type}) when is_list(args) do
    Enum.map(args, fn arg -> parse_args(arg, type) end)
  end

  defp parse_args(args, types) when is_list(args) do
    args
    |> Enum.zip(types)
    |> Enum.map(fn {arg, type} ->
      parse_args(arg, type)
    end)
  end

  defp parse_args(<<hexadecimal_digits::binary>>, type) when type in [:string, "string"],
    do: hexadecimal_digits |> Base.encode16() |> try_to_decode()

  defp parse_args(<<"0x", hexadecimal_digits::binary>>, _type), do: Base.decode16!(hexadecimal_digits, case: :mixed)

  defp parse_args(<<hexadecimal_digits::binary>>, _type), do: try_to_decode(hexadecimal_digits)

  defp parse_args(arg, _type), do: arg

  defp try_to_decode(hexadecimal_digits) do
    case Base.decode16(hexadecimal_digits, case: :mixed) do
      {:ok, decoded_value} ->
        decoded_value

      _ ->
        hexadecimal_digits
    end
  end

  @doc """
  Given a result from the blockchain, and the function selector, returns the result decoded.

  Values of `bytes` and `bytesN` types, including the ones nested in arrays and tuples, are returned as
  `t:EthereumJSONRPC.Bytes.t/0`. A top-level `address` is returned as a `0x`-prefixed hex string, while an address nested
  in an array or a tuple is returned as raw bytes.
  """
  def decode_result(_, _, leave_error_as_map \\ false)

  @spec decode_result(map(), ABI.FunctionSelector.t() | [ABI.FunctionSelector.t()]) ::
          {String.t(), {:ok, any()} | {:error, String.t() | :invalid_data}}
  def decode_result(%{error: %{code: code, data: data, message: message}, id: id}, _selector, leave_error_as_map) do
    if leave_error_as_map do
      {id, {:error, %{code: code, message: message, data: data}}}
    else
      {id, {:error, "(#{code}) #{message} (#{data})"}}
    end
  end

  def decode_result(%{error: %{code: code, message: message}, id: id}, _selector, leave_error_as_map) do
    if leave_error_as_map do
      {id, {:error, %{code: code, message: message}}}
    else
      {id, {:error, "(#{code}) #{message}"}}
    end
  end

  def decode_result(%{id: id, result: _result} = result, selectors, _leave_error_as_map) when is_list(selectors) do
    selectors
    |> Enum.map(fn selector ->
      try do
        decode_result(result, selector)
      rescue
        _ -> :error
      end
    end)
    |> Enum.find({id, {:error, :unable_to_decode}}, fn decode ->
      case decode do
        {_id, {:ok, _}} -> true
        _ -> false
      end
    end)
  end

  def decode_result(%{id: id, result: result}, function_selector, _leave_error_as_map) do
    types_list = List.wrap(function_selector.returns)

    decoded_data =
      result
      |> String.slice(2..-1//1)
      |> Base.decode16!(case: :lower)
      |> TypeDecoder.decode_raw(types_list)
      |> Enum.zip(types_list)
      |> Enum.map(fn
        {value, :address} -> "0x" <> Base.encode16(value, case: :lower)
        {value, :string} -> unescape(value)
        {value, type} -> wrap_bytes(value, type)
      end)

    {id, {:ok, decoded_data}}
  rescue
    MatchError ->
      {id, {:error, :invalid_data}}
  end

  # Wraps `bytes` and `bytesN` values at any nesting level into `EthereumJSONRPC.Bytes`.
  defp wrap_bytes(value, :bytes), do: %Bytes{bytes: value}
  defp wrap_bytes(value, {:bytes, _size}), do: %Bytes{bytes: value}
  defp wrap_bytes(values, {:array, type}), do: Enum.map(values, &wrap_bytes(&1, type))
  defp wrap_bytes(values, {:array, type, _size}), do: Enum.map(values, &wrap_bytes(&1, type))

  defp wrap_bytes(values, {:tuple, types}) do
    values
    |> Tuple.to_list()
    |> Enum.zip_with(types, &wrap_bytes/2)
    |> List.to_tuple()
  end

  defp wrap_bytes(value, _type), do: value

  def unescape(data) do
    if String.starts_with?(data, "\\x") do
      charlist = String.to_charlist(data)
      erlang_literal = ~c"\"#{charlist}\""
      {:ok, [{:string, _, unescaped_charlist}], _} = :erl_scan.string(erlang_literal)
      List.to_string(unescaped_charlist)
    else
      data
    end
  end
end
