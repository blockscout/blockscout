# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.DeferredImportQueue do
  @moduledoc """
  Re-imports the data which the block import deferred because its table was
  locked by a conflicting lock (`VACUUM FULL`, `ALTER TABLE`, etc.), see
  `Explorer.Chain.Import.WriteLock` and `Explorer.Utility.DeferredImportQueue`.

  On every tick each kind of the queue is processed by `process_kind/2`:
  1. a batch of the queued heights with a consensus block is selected, starting
     from the highest one;
  2. a short transaction checks that the table of the kind is writable
     (`NOWAIT`), so the node is not requested while the table is still locked;
  3. the step of the kind prepares the data outside of any transaction (e.g.
     requests the node);
  4. a short transaction takes the table lock (`NOWAIT`), writes the prepared
     data by the step and removes the processed heights from the queue.

  So a height stays in the queue until its data is written. The data derived
  from the written data is queued for its own kind within the same transaction
  (the `:logs` step queues the heights for `:zilliqa_zrc2_tokens`), so it can't
  be lost either.

  While any kind has more queued heights, the next tick starts immediately.
  Otherwise the next tick waits for the configured interval, doubled for every
  consecutive failure (locked table or error) of the kind, up to 2 minutes.

  `INDEXER_DISABLE_DEFERRED_IMPORT_QUEUE_FETCHER=true` disables only this
  fetcher: the block import keeps deferring the data while its table is locked,
  and the deferred heights stay in the queue (the API reports their data as not
  yet processed) until the fetcher is enabled again.

  A new kind is added with a new value of `Explorer.Utility.DeferredImportQueue`
  `kind`, a `step/1` clause and the step module implementing `table/0`,
  `prepare/2` and `apply/2`.
  """

  use GenServer
  use Indexer.Fetcher, restart: :permanent

  require Logger

  alias Explorer.Chain.Import.WriteLock
  alias Explorer.Repo
  alias Explorer.Utility.DeferredImportQueue, as: Queue
  alias Indexer.Block.Fetcher, as: BlockFetcher
  alias Indexer.Fetcher.DeferredImportQueue.{Logs, ZilliqaZrc2Tokens}
  alias Indexer.Prometheus.Instrumenter

  @default_interval :timer.seconds(10)
  @default_batch_size 20
  @max_interval :timer.minutes(2)
  @transaction_timeout :timer.seconds(60)
  # caps the growth of the backoff exponent, the delay is capped by `@max_interval` anyway
  @max_backoff_exponent 16

  @typedoc """
  The result of processing a batch of one kind:
  - `:done` - the queue of the kind has no heights to process;
  - `:more` - a batch is processed, the queue may have more heights;
  - `:locked` - the table of the kind is still locked;
  - `:error` - the batch failed and stays in the queue.
  """
  @type result :: :done | :more | :locked | :error

  defstruct block_fetcher: nil, backoff: %{}, results: %{}

  def child_spec([init_arguments]) do
    child_spec([init_arguments, []])
  end

  def child_spec([_init_arguments, _gen_server_options] = start_link_arguments) do
    default = %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, start_link_arguments}
    }

    Supervisor.child_spec(default, [])
  end

  def start_link(init_opts, gen_server_opts \\ []) do
    GenServer.start_link(__MODULE__, init_opts, gen_server_opts)
  end

  @impl GenServer
  def init(opts) when is_list(opts) do
    %BlockFetcher{} = block_fetcher = Keyword.fetch!(opts, :block_fetcher)

    send(self(), :process)

    {:ok, %__MODULE__{block_fetcher: block_fetcher}}
  end

  @impl GenServer
  def handle_info(:process, %__MODULE__{block_fetcher: block_fetcher, backoff: backoff, results: previous} = state) do
    results = Map.new(Queue.kinds(), &{&1, process_kind(&1, block_fetcher)})

    log_processed_queues(results, previous)

    {delay, backoff} = next_tick(results, backoff, interval())
    Process.send_after(self(), :process, delay)

    {:noreply, %__MODULE__{state | backoff: backoff, results: results}}
  end

  @doc """
  Processes one batch of the queue of the given kind, see the module docs.
  """
  @spec process_kind(Queue.kind(), BlockFetcher.t(module())) :: result()
  def process_kind(kind, block_fetcher) do
    update_metrics(kind)

    case Queue.batch(kind, batch_size()) do
      [] -> :done
      block_numbers -> process_batch(kind, step(kind), block_numbers, block_fetcher)
    end
  rescue
    error ->
      Logger.error(fn ->
        [
          "Failed to process the deferred ",
          to_string(kind),
          " import: ",
          Exception.format(:error, error, __STACKTRACE__)
        ]
      end)

      :error
  end

  @doc """
  Calculates the delay of the next tick and the new backoff exponents of the
  kinds from the results of the current tick.

  The next tick starts immediately when any kind has more queued heights.
  Otherwise the delay is the minimum over the kinds of `interval * 2^k`
  capped by 2 minutes (or by `interval` when it is greater), where `k` is the
  number of consecutive failures of the kind.
  """
  @spec next_tick(%{Queue.kind() => result()}, %{Queue.kind() => non_neg_integer()}, non_neg_integer()) ::
          {non_neg_integer(), %{Queue.kind() => non_neg_integer()}}
  def next_tick(results, backoff, interval) do
    new_backoff =
      Map.new(results, fn {kind, result} -> {kind, next_backoff_exponent(result, Map.get(backoff, kind, 0))} end)

    delay =
      if Enum.any?(results, fn {_kind, result} -> result == :more end) do
        0
      else
        new_backoff
        |> Map.values()
        |> Enum.map(&backoff_delay(interval, &1))
        |> Enum.min(fn -> interval end)
      end

    {delay, new_backoff}
  end

  defp next_backoff_exponent(result, exponent) when result in [:locked, :error],
    do: min(exponent + 1, @max_backoff_exponent)

  defp next_backoff_exponent(_result, _exponent), do: 0

  defp backoff_delay(interval, exponent), do: min(interval * Integer.pow(2, exponent), max(@max_interval, interval))

  defp process_batch(kind, step, block_numbers, block_fetcher) do
    with :ok <- probe(step),
         {:ok, prepared} <- prepare(kind, step, block_numbers, block_fetcher),
         :ok <- write(kind, step, prepared) do
      :more
    end
  end

  # Checks that the table is writable before requesting the node, so the node is
  # not loaded while the table is locked
  defp probe(step) do
    {:ok, result} = Repo.transaction(fn -> WriteLock.acquire(Repo, step.table(), nowait: true) end)
    result
  end

  defp prepare(kind, step, block_numbers, block_fetcher) do
    case step.prepare(block_numbers, block_fetcher) do
      {:ok, prepared} ->
        {:ok, prepared}

      {:error, reason} ->
        Logger.warning(fn ->
          [
            "Failed to prepare the deferred ",
            to_string(kind),
            " import of the blocks ",
            inspect(block_numbers),
            ": ",
            inspect(reason)
          ]
        end)

        :error
    end
  end

  defp write(kind, step, prepared) do
    Repo.transaction(
      fn ->
        with {:lock, :ok} <- {:lock, WriteLock.acquire(Repo, step.table(), nowait: true)},
             {:ok, processed} <- step.apply(Repo, prepared) do
          :ok = Queue.dequeue(Repo, kind, processed)
          processed
        else
          {:lock, :locked} -> Repo.rollback(:locked)
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      timeout: @transaction_timeout
    )
    |> case do
      {:ok, _processed} ->
        :ok

      {:error, :locked} ->
        :locked

      {:error, reason} ->
        Logger.error(fn -> ["Failed to import the deferred ", to_string(kind), ": ", inspect(reason)] end)
        :error
    end
  end

  defp step(:logs), do: Logs
  defp step(:zilliqa_zrc2_tokens), do: ZilliqaZrc2Tokens

  defp update_metrics(kind) do
    {count, oldest_inserted_at} = Queue.stats(kind)

    age =
      if is_nil(oldest_inserted_at), do: 0, else: max(DateTime.diff(DateTime.utc_now(), oldest_inserted_at), 0)

    Instrumenter.deferred_import_queue_count(kind, count)
    Instrumenter.deferred_import_queue_oldest_entry_age_seconds(kind, age)
  end

  # Logs once when the queue of a kind becomes processed
  defp log_processed_queues(results, previous) do
    Enum.each(results, fn {kind, result} ->
      if result == :done and Map.get(previous, kind, :done) != :done do
        Logger.info(fn -> ["The deferred ", to_string(kind), " import queue is processed"] end)
      end
    end)
  end

  defp batch_size do
    Application.get_env(:indexer, __MODULE__, [])[:batch_size] || @default_batch_size
  end

  defp interval do
    Application.get_env(:indexer, __MODULE__, [])[:interval] || @default_interval
  end
end
