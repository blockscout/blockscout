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
  are handled one by one, which keeps the order of the messages. If more than
  100 of them are waiting, the oldest ones are dropped: the feed is a
  best-effort stream.
  """

  use GenServer

  use Utils.RuntimeEnvHelper,
    configured_broadcast_type: [:block_scout_web, [BlockScoutWeb.Notifier, :transaction_broadcast_type]],
    batch_size: [:block_scout_web, [BlockScoutWeb.Notifier, :transaction_broadcast_batch_size]]

  require Logger

  # The number of hand-overs allowed to wait for rendering
  @max_queue_length 100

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
    # The hand-overs wait in the mailbox of the process. If they come faster
    # than they are rendered, the oldest of them are dropped rather than kept
    # in memory and pushed with a growing delay.
    if queue_length() > @max_queue_length do
      Logger.warning(fn ->
        "Dropped #{length(transactions)} transactions of #{topic} topic: the feed is more than " <>
          "#{@max_queue_length} hand-overs behind"
      end)
    else
      broadcast_chunks(transactions, topic, event)
    end

    {:noreply, state}
  end

  defp queue_length do
    {:message_queue_len, length} = Process.info(self(), :message_queue_len)
    length
  end

  defp broadcast_chunks(transactions, topic, event) do
    transactions
    # The messages go from the oldest transactions to the newest ones. Pending
    # transactions have neither a block number nor an index, and the sorting is
    # stable, so they keep the order they came in.
    |> Enum.sort_by(&{&1.block_number, &1.index})
    |> Enum.chunk_every(batch_size())
    |> Enum.each(&broadcast_chunk(&1, topic, event))
  end

  # The subscribers are checked for every chunk, since the last of them may
  # leave while the previous chunks of a big hand-over are being rendered.
  defp broadcast_chunk(transactions, topic, event) do
    if has_subscribers?(topic) do
      transactions |> render() |> push(transactions, topic, event)
    end
  end

  defp push({:ok, {duration, rendered_transactions}}, transactions, topic, event) do
    Endpoint.local_broadcast(topic, event, %{transactions: rendered_transactions})

    Logger.debug(fn ->
      "Pushed #{length(transactions)} transactions to #{topic} topic, rendered in #{div(duration, 1000)} ms"
    end)
  end

  # A chunk that cannot be rendered is skipped: the feed is a best-effort
  # stream, and a restart of the process would drop the transactions that are
  # already waiting in its mailbox.
  defp push({:exit, reason}, transactions, topic, _event) do
    Logger.error(fn ->
      [
        "Failed to push #{length(transactions)} transactions to #{topic} topic: ",
        Exception.format_exit(reason)
      ]
    end)
  end

  # Renders in a task that is not linked to the feed process. A failure of the
  # rendering is not always an exception that could be rescued here: `Repo`
  # preloads the associations in tasks linked to their caller, hence a failed
  # query of a preload kills the caller with an exit signal. The task takes it
  # instead of the feed process, which only gets the reason.
  #
  # Every transaction of the chain gets here, so the token transfers, whose
  # number per transaction is unbounded, are not loaded. A full chunk asks the
  # microservices about far more addresses than an address topic does, hence
  # the enrichment timeout follows the size of the chunk.
  defp render(transactions) do
    Explorer.TaskSupervisor
    |> Task.Supervisor.async_nolink(fn ->
      :timer.tc(fn ->
        Notifier.render_transactions_for_broadcast(transactions,
          preload_token_transfers?: false,
          scale_enrichment_timeout?: true
        )
      end)
    end)
    |> Task.yield(:infinity)
  end

  defp has_subscribers?(topic) do
    Registry.lookup(BlockScoutWeb.PubSub, topic) != []
  end
end
