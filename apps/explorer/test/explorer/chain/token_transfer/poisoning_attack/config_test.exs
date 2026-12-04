# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.TokenTransfer.PoisoningAttack.ConfigTest do
  # not async: the tests change the application env
  use ExUnit.Case, async: false

  alias Explorer.Chain.TokenTransfer.PoisoningAttack
  alias Explorer.Chain.TokenTransfer.PoisoningAttack.Config

  setup do
    initial = Application.get_env(:explorer, PoisoningAttack) || []
    on_exit(fn -> Application.put_env(:explorer, PoisoningAttack, initial) end)

    %{initial: initial}
  end

  describe "load/0" do
    test "falls back to the default known assets update interval unless it is positive", %{initial: initial} do
      for interval <- [0, -1, nil] do
        Application.put_env(:explorer, PoisoningAttack, Keyword.merge(initial, known_assets_update_interval: interval))

        assert Config.load().known_assets_update_interval == :timer.hours(1)
      end

      Application.put_env(:explorer, PoisoningAttack, Keyword.merge(initial, known_assets_update_interval: 5_000))

      assert Config.load().known_assets_update_interval == 5_000
    end
  end
end
