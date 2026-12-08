# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Optimism.SuperchainConfigUpdaterTest do
  use ExUnit.Case, async: false

  alias Indexer.Fetcher.Optimism.SuperchainConfigUpdater

  describe "wait_for_refresh/1" do
    test "returns immediately when the updater has nothing to refresh" do
      original_chain_type = Application.get_env(:explorer, :chain_type)
      Application.put_env(:explorer, :chain_type, :default)
      on_exit(fn -> Application.put_env(:explorer, :chain_type, original_chain_type) end)

      start_supervised!(SuperchainConfigUpdater)

      assert :ok = SuperchainConfigUpdater.wait_for_refresh(__MODULE__)
    end

    test "waits while the refresh is pending and returns once it is finished" do
      # A stand-in process with the updater's state shape, registered under the updater's name.
      start_supervised!(%{
        id: SuperchainConfigUpdater,
        start: {Agent, :start_link, [fn -> %{attempt: 0, finished?: false} end, [name: SuperchainConfigUpdater]]}
      })

      waiter = Task.async(fn -> SuperchainConfigUpdater.wait_for_refresh(__MODULE__) end)

      assert is_nil(Task.yield(waiter, 1_500))

      Agent.update(SuperchainConfigUpdater, &%{&1 | finished?: true})

      assert :ok = Task.await(waiter, 3_000)
    end
  end
end
