# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.CSPHeaderTest do
  use BlockScoutWeb.ConnCase, async: true

  alias BlockScoutWeb.CSPHeader

  describe "call/2" do
    test "sets a header value accepted by the web server", %{conn: conn} do
      value = csp_header(conn)

      # Cowboy replaces the response with "500 Internal Server Error" if a header
      # value has leading or trailing whitespace, or contains control characters.
      assert value == String.trim(value)
      refute value =~ ~r/[[:cntrl:]]/
    end

    test "separates sources and directives with single spaces", %{conn: conn} do
      refute csp_header(conn) =~ "  "
    end

    test "keeps all directives", %{conn: conn} do
      directives =
        conn
        |> csp_header()
        |> String.split(";", trim: true)
        |> Map.new(fn directive ->
          [name | sources] = String.split(directive)
          {name, sources}
        end)

      assert directives |> Map.keys() |> Enum.sort() ==
               ~w(connect-src default-src font-src frame-src img-src media-src script-src style-src)

      assert directives["default-src"] == ["'self'"]
      assert "ws://example.com" in directives["connect-src"]
      assert "wss://example.com" in directives["connect-src"]
    end
  end

  defp csp_header(conn) do
    [value] =
      %{conn | req_headers: [{"host", "example.com"}]}
      |> CSPHeader.call([])
      |> get_resp_header("content-security-policy")

    value
  end
end
