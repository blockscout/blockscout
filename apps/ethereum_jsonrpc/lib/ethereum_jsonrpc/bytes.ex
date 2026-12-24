# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.Bytes do
  @moduledoc """
  A `bytes` or `bytesN` value returned by a contract call.

  Raw bytes and a hex string are both binaries in Elixir, and `<<0x30, 0x78>>` equals `"0x"`, so a bare binary
  doesn't tell which of the two it is. The struct makes it explicit that `bytes` holds raw bytes.

  It is a counterpart of `Explorer.Chain.Data`, which can't be used here because `:explorer` depends on
  `:ethereum_jsonrpc`.
  """

  @enforce_keys [:bytes]
  defstruct [:bytes]

  @type t :: %__MODULE__{bytes: binary()}

  @doc """
  Converts the value to a `0x`-prefixed lowercase hex string.

      iex> EthereumJSONRPC.Bytes.to_string(%EthereumJSONRPC.Bytes{bytes: <<0x30, 0x78, 0xFF>>})
      "0x3078ff"

      iex> EthereumJSONRPC.Bytes.to_string(%EthereumJSONRPC.Bytes{bytes: <<>>})
      "0x"
  """
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{bytes: bytes}), do: "0x" <> Base.encode16(bytes, case: :lower)

  defimpl String.Chars do
    def to_string(data), do: @for.to_string(data)
  end

  defimpl JSON.Encoder do
    def encode(data, encoder) do
      data
      |> @for.to_string()
      |> JSON.Encoder.encode(encoder)
    end
  end
end
