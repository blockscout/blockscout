# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.CSPHeader do
  @moduledoc """
  Plug to set content-security-policy with websocket endpoints
  """

  alias Phoenix.Controller
  alias Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    config = Application.get_env(:block_scout_web, __MODULE__)
    google_url = "https://www.google.com"
    czilladx_url = "https://request-global.czilladx.com"
    coinzillatag_url = "https://coinzillatag.com"
    trustwallet_url = "https://raw.githubusercontent.com/trustwallet/assets/"
    walletconnect_urls = "wss://*.bridge.walletconnect.org https://registry.walletconnect.org/data/wallets.json"
    json_rpc_url = Application.get_env(:block_scout_web, :json_rpc)

    policy = """
    connect-src 'self' #{json_rpc_url} #{config[:mixpanel_url]} #{config[:amplitude_url]} #{websocket_endpoints(conn)} #{czilladx_url} #{trustwallet_url} #{walletconnect_urls};
    default-src 'self';
    script-src 'self' 'unsafe-inline' 'unsafe-eval' #{coinzillatag_url} #{google_url} https://www.gstatic.com;
    style-src 'self' 'unsafe-inline' 'unsafe-eval' https://fonts.googleapis.com;
    img-src 'self' * data:;
    media-src 'self' * data:;
    font-src 'self' 'unsafe-inline' 'unsafe-eval' https://fonts.gstatic.com data:;
    frame-src 'self' 'unsafe-inline' 'unsafe-eval' #{czilladx_url} #{google_url};
    """

    Controller.put_secure_browser_headers(conn, %{"content-security-policy" => normalize_whitespace(policy)})
  end

  # Header values must not contain line breaks, or leading or trailing whitespace
  # (RFC 9110, section 5.5). Cowboy >= 2.22 replaces the response with
  # "500 Internal Server Error" if they do.
  defp normalize_whitespace(value) do
    value
    |> String.split()
    |> Enum.join(" ")
  end

  defp websocket_endpoints(conn) do
    host = Conn.get_req_header(conn, "host")
    "ws://#{host} wss://#{host}"
  end
end
