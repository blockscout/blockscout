# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.V2.TransactionChannel do
  @moduledoc """
  Establishes pub/sub channel for live updates of transaction events for API V2.
  """
  use BlockScoutWeb, :channel

  alias BlockScoutWeb.Notifiers.TransactionFeed

  def join("transactions:new_transaction", _params, socket) do
    {:ok, %{}, socket}
  end

  def join("transactions:new_pending_transaction", _params, socket) do
    {:ok, %{}, socket}
  end

  # The feed topics carry the transactions themselves, whereas the topics above
  # carry only their number. They are served only if the instance is configured
  # to render the transactions for them (`TRANSACTION_BROADCAST_TYPE=transaction`).
  def join("transactions:new_transaction_feed", _params, socket) do
    join_feed(socket)
  end

  def join("transactions:new_pending_transaction_feed", _params, socket) do
    join_feed(socket)
  end

  def join("transactions:stats", _params, socket) do
    {:ok, %{}, socket}
  end

  def join("transactions:" <> _transaction_hash, _params, socket) do
    {:ok, %{}, socket}
  end

  defp join_feed(socket) do
    if TransactionFeed.enabled?() do
      {:ok, %{}, socket}
    else
      {:error, %{reason: "disabled"}}
    end
  end
end
