# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule EthereumJSONRPC.BytesTest do
  use ExUnit.Case, async: true

  alias EthereumJSONRPC.Bytes

  doctest EthereumJSONRPC.Bytes

  test "is converted to a string as hex, even if the bytes look like a hex string" do
    assert to_string(%Bytes{bytes: "0x12"}) == "0x30783132"
  end

  test "is encoded to JSON as a hex string" do
    assert JSON.encode!(%{value: %Bytes{bytes: <<0, 255>>}}) == ~s({"value":"0x00ff"})
  end
end
