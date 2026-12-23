# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.ThirdPartyIntegrations.UniversalProxy.SocketHandlerTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Explorer.ThirdPartyIntegrations.UniversalProxy.SocketHandler
  alias Plug.Conn

  @api_key "secret_api_key"

  setup do
    # `TargetClient` is linked to the process that runs the handler
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "websocket_init/1" do
    test "hides the upstream error from the client and logs it without the API key" do
      bypass = Bypass.open()
      Bypass.expect_once(bypass, "GET", "/ws/#{@api_key}", &Conn.resp(&1, 401, ""))

      state = state("ws://localhost:#{bypass.port}/ws/#{@api_key}")

      log =
        capture_log(fn ->
          assert {:reply, {:close, 1011, "Failed to connect to target"}, ^state} = SocketHandler.websocket_init(state)
        end)

      assert log =~ "localhost"
      assert log =~ "401"
      refute log =~ @api_key
    end

    test "does not log the target URL when it is invalid" do
      state = state("ftp://localhost/ws/#{@api_key}")

      log =
        capture_log(fn ->
          assert {:reply, {:close, 1011, "Failed to connect to target"}, ^state} = SocketHandler.websocket_init(state)
        end)

      assert log =~ "invalid target URL"
      refute log =~ @api_key
    end
  end

  defp state(url), do: %{target: nil, opts: [url: url]}
end
