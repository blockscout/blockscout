# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Notifiers.TransactionFeed do
  @moduledoc """
  Pushes new transactions themselves, not only their number, to the
  `transactions:new_transaction_feed` and
  `transactions:new_pending_transaction_feed` websocket topics.

  The feed is served if `TRANSACTION_BROADCAST_TYPE` is `transaction`, and only
  while somebody listens to the topic on the current node.

  Every transaction handed over by `BlockScoutWeb.Notifier` is pushed. The
  transactions of one hand-over are split into messages of at most
  `TRANSACTION_BROADCAST_BATCH_SIZE` items, so that the amount of data loaded
  from the database and requested from the microservices for a single message
  is bounded whatever the size of a block is. The batch size is only the upper
  limit of a message: nothing is accumulated between the hand-overs, hence a
  couple of transactions are pushed as soon as they come.

  The rendering is done in this process rather than in the process that handles
  the chain events, since its cost grows with the number of transactions and it
  must not delay the other broadcasts (the blocks, first of all). The hand-overs
  are handled one by one, which keeps the order of the messages.
  """

  use GenServer

  use Utils.RuntimeEnvHelper,
    configured_broadcast_type: [:block_scout_web, [BlockScoutWeb.Notifier, :transaction_broadcast_type]],
    batch_size: [:block_scout_web, [BlockScoutWeb.Notifier, :transaction_broadcast_batch_size]]

  require Logger

  alias BlockScoutWeb.{Endpoint, Notifier}
  alias Explorer.Chain.Transaction

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc """
  Returns what the instance is configured to push about new transactions:
  `:count` - only their number, `:transaction` - the transactions themselves
  as well.
  """
  @spec broadcast_type() :: :count | :transaction
  def broadcast_type, do: configured_broadcast_type()

  @doc """
  Checks whether the instance is configured to push the transactions
  themselves.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: broadcast_type() == :transaction

  @doc """
  Queues the transactions for pushing to the subscribers of the feed topic.

  Returns immediately, the transactions are rendered and pushed by the feed
  process.

  ## Parameters
  - `transactions`: The transactions as they come with the `:transactions`
    chain event.
  - `topic`: The feed topic to push the transactions to.
  - `event`: The name of the pushed event.

  ## Returns
  - `:ok`
  """
  @spec broadcast([Transaction.t()], String.t(), String.t()) :: :ok
  def broadcast(transactions, topic, event) do
    GenServer.cast(__MODULE__, {:broadcast, transactions, topic, event})
  end

  @impl GenServer
  def init([]) do
    {:ok, []}
  end

  @impl GenServer
  def handle_cast({:broadcast, transactions, topic, event}, state) do
    transactions
    # The messages go from the oldest transactions to the newest ones. Pending
    # transactions have neither a block number nor an index, and the sorting is
    # stable, so they keep the order they came in.
    |> Enum.sort_by(&{&1.block_number, &1.index})
    |> Enum.chunk_every(batch_size())
    |> Enum.each(&broadcast_chunk(&1, topic, event))

    {:noreply, state}
  end

  # The subscribers are checked for every chunk, since the last of them may
  # leave while the previous chunks of a big hand-over are being rendered.
  defp broadcast_chunk(transactions, topic, event) do
    if has_subscribers?(topic) do
      {duration, rendered_transactions} = :timer.tc(fn -> Notifier.render_transactions_for_broadcast(transactions) end)

      Endpoint.local_broadcast(topic, event, %{transactions: rendered_transactions})

      Logger.debug(fn ->
        "Pushed #{length(transactions)} transactions to #{topic} topic, rendered in #{div(duration, 1000)} ms"
      end)
    end
  rescue
    # A chunk that cannot be rendered is skipped: the feed is a best-effort
    # stream, and a restart of the process would drop the transactions that are
    # already waiting in its mailbox.
    error ->
      Logger.error(fn ->
        [
          "Failed to push #{length(transactions)} transactions to #{topic} topic: ",
          Exception.format(:error, error, __STACKTRACE__)
        ]
      end)
  end

  defp has_subscribers?(topic) do
    Registry.lookup(BlockScoutWeb.PubSub, topic) != []
  end
end
