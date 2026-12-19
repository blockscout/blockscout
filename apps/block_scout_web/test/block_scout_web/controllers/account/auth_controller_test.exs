# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Account.AuthControllerTest do
  use BlockScoutWeb.ConnCase

  test "redirects development sign-in to Mockatoo", %{conn: conn} do
    conn = get(conn, "/auth/auth0")
    location = redirected_to(conn)

    assert location =~ "https://app.mockatoo.globalunderdog.com/github/login/oauth/authorize"
    assert location =~ "client_id=mockatoo"
  end
end
