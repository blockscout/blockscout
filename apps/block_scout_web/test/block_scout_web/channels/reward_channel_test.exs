# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.RewardChannelTest do
  use BlockScoutWeb.ChannelCase, async: false

  alias BlockScoutWeb.Notifier

  describe "user subscribed to rewards" do
    test "is not notified of new block rewards" do
      address = insert(:address)
      block = insert(:block)
      reward = insert(:reward, address_hash: address.hash, block_hash: block.hash)

      topic = "rewards_old:#{address.hash}"
      @endpoint.subscribe(topic)

      Notifier.handle_event({:chain_event, :block_rewards, :realtime, [reward]})

      refute_receive _, :timer.seconds(2)
    end
  end
end
