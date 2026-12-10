# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.OnDemand.TokenTotalSupply do
  @moduledoc """
  Ensures that we have a reasonably up to date token supply.

  The fetch is triggered from API request handlers. To keep the request path
  cheap and the GenServer mailbox bounded:

    * the staleness check runs in the caller, using the already loaded
      `t:Explorer.Chain.Token.t/0`, before anything is enqueued;
    * an ETS table records tokens that are in flight or failed recently, so a
      token is enqueued at most once per attempt and failing tokens back off.
      It also records the tokens whose total supply could only be read at the
      latest block: they are stored without a block, so the staleness check
      cannot tell them from stale ones;
    * the JSON RPC call runs in a task under `__MODULE__.TaskSupervisor`,
      never in the GenServer itself, and at most `max_concurrency` tasks run at
      a time. Requests arriving above the cap are dropped and can be retried
      by a later request.
  """

  use GenServer
  use Indexer.Fetcher, restart: :permanent

  require Logger

  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.Chain.Events.Publisher
  alias Explorer.Chain.Token
  alias Explorer.Token.MetadataRetriever
  alias Explorer.Utility.RateLimiter

  @table_name :token_total_supply_on_demand
  @ttl_in_blocks 1
  @default_max_concurrency 5
  @default_threshold :timer.minutes(5)
  @sweep_interval :timer.minutes(1)

  # Non-token entries kept in the same ETS table.
  @slots_key :slots
  @max_concurrency_key :max_concurrency

  @typep key :: binary()

  ## Interface

  @doc """
  Schedules a total supply refresh for `token` when it is stale.

  Returns `:ok` in all cases. Does nothing when the fetcher is disabled or not
  running, when the token is fresh, when the caller is rate limited, or when
  the token is already in flight, failed recently, or was read without a block
  less than `#{@ttl_in_blocks + 1}` blocks ago.
  """
  @spec trigger_fetch(String.t() | nil, Token.t()) :: :ok
  def trigger_fetch(caller \\ nil, %Token{} = token) do
    with false <- __MODULE__.Supervisor.disabled?(),
         true <- table_exists?(),
         true <- stale?(token, BlockNumber.get_max()),
         :allow <- RateLimiter.check_rate(caller, :on_demand),
         true <- claim_and_reserve_slot(key(token)) do
      GenServer.cast(__MODULE__, {:fetch, token})
    else
      _ -> :ok
    end
  end

  @doc """
  Schedules a total supply refresh for `token` even when it is fresh.

  Used after the burn address balances of `token` were read on demand at the
  latest indexed block: the stored total supply can be up to
  `#{@ttl_in_blocks}` block older than those balances and still count as fresh
  for `trigger_fetch/2`, while the calculated circulating supply needs a total
  supply read at or after the block of the balances. The refresh is pinned to
  the latest indexed block, which is not below the block of a read that already
  happened.

  Not rate limited, since it is not triggered by a request directly. The other
  limits of `trigger_fetch/2` apply: nothing is scheduled when the fetcher is
  disabled or not running, when the token is already in flight or failed
  recently, or when all fetch slots are taken.

  Returns `:ok` in all cases.
  """
  @spec trigger_refresh(Token.t()) :: :ok
  def trigger_refresh(%Token{} = token) do
    with false <- __MODULE__.Supervisor.disabled?(),
         true <- table_exists?(),
         true <- claim_and_reserve_slot(key(token)) do
      GenServer.cast(__MODULE__, {:fetch, token})
    else
      _ -> :ok
    end
  end

  ## Callbacks

  def start_link([init_opts, server_opts]) do
    GenServer.start_link(__MODULE__, init_opts, server_opts)
  end

  @impl true
  def init(init_opts) do
    ensure_table()
    schedule_sweep()

    max_concurrency =
      Keyword.get(init_opts, :max_concurrency) ||
        Application.get_env(:indexer, __MODULE__, [])[:max_concurrency] ||
        @default_max_concurrency

    :ets.insert(@table_name, [{@slots_key, 0}, {@max_concurrency_key, max_concurrency}])

    {:ok, %{running: %{}}}
  end

  @impl true
  def handle_cast({:fetch, %Token{} = token}, %{running: running} = state) do
    key = key(token)

    if key in Map.values(running) do
      release_slot()
      {:noreply, state}
    else
      %Task{ref: ref} = Task.Supervisor.async_nolink(__MODULE__.TaskSupervisor, fn -> do_fetch(token) end)
      {:noreply, %{state | running: Map.put(running, ref, key)}}
    end
  end

  @impl true
  def handle_info({ref, result}, %{running: running} = state) when is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    {key, running} = Map.pop(running, ref)
    finish(key, result)
    release_slot()

    {:noreply, %{state | running: running}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: running} = state) when is_map_key(running, ref) do
    {key, running} = Map.pop(running, ref)
    Logger.error("On-demand token total supply fetch crashed: #{inspect(reason)}")
    mark_failed(key)
    release_slot()

    {:noreply, %{state | running: running}}
  end

  def handle_info(:sweep, %{running: running} = state) do
    sweep(Map.values(running))
    schedule_sweep()

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  ## Implementation

  @spec do_fetch(Token.t()) :: :ok | {:ok_unpinned, non_neg_integer()} | :error | {:error, Ecto.Changeset.t()}
  # The call is pinned to the latest indexed block, and that block is stored with
  # the result, so `total_supply` can be compared with indexed balances. When
  # the node cannot answer for that block, the result is the one of the latest
  # block and comes without a block, see `MetadataRetriever.get_total_supply_of/2`
  # and `Token.update/4`. Such a token still looks stale to `stale?/2`, so the
  # indexed block of the read is returned to be kept as its freshness mark.
  defp do_fetch(%Token{contract_address_hash: contract_address_hash} = token) do
    block_number = BlockNumber.get_max()

    case MetadataRetriever.get_total_supply_of(to_string(contract_address_hash), block_number) do
      %{total_supply: _} = token_params ->
        case Token.update(token, token_params) do
          {:ok, updated_token} ->
            Publisher.broadcast(%{token_total_supply: [updated_token]}, :on_demand)
            fetch_result(token_params, block_number)

          {:error, _changeset} = error ->
            error
        end

      _ ->
        :error
    end
  end

  defp fetch_result(%{total_supply_updated_at_block: _}, _block_number), do: :ok
  defp fetch_result(_unpinned_token_params, block_number), do: {:ok_unpinned, block_number}

  defp finish(key, :ok), do: :ets.delete(@table_name, key)

  # The token has no block to compare with the indexed head, so the block of the
  # read is kept here and plays the role of `total_supply_updated_at_block` in
  # `claim/1`: the token is not read again before it would be stale.
  defp finish(key, {:ok_unpinned, block_number}), do: :ets.insert(@table_name, {key, :unpinned, block_number})

  defp finish(key, error) do
    Logger.debug(fn -> "On-demand token total supply fetch failed: #{inspect(error)}" end)
    mark_failed(key)
  end

  defp mark_failed(key), do: :ets.insert(@table_name, {key, :failed, now_ms()})

  @spec stale?(Token.t(), non_neg_integer()) :: boolean()
  defp stale?(%Token{skip_metadata: true, total_supply_updated_at_block: nil}, _max_block_number), do: false
  defp stale?(%Token{total_supply_updated_at_block: nil}, _max_block_number), do: true

  defp stale?(%Token{total_supply_updated_at_block: updated_at_block}, max_block_number),
    do: max_block_number - updated_at_block > @ttl_in_blocks

  # Claims the token and a fetch slot. The ETS table is owned by the GenServer,
  # so it can disappear between `table_exists?/0` and these calls when the
  # fetcher is terminating; treat that as "nothing to do" instead of crashing
  # the request process.
  @spec claim_and_reserve_slot(key()) :: boolean()
  defp claim_and_reserve_slot(key) do
    claim(key) and reserve_slot(key)
  rescue
    ArgumentError -> false
  end

  # Marks the token as in flight. Returns `false` when it is already in flight,
  # failed less than `threshold` ago, or was read without a block (see
  # `finish/2`) at most `@ttl_in_blocks` blocks ago.
  @spec claim(key()) :: boolean()
  defp claim(key) do
    now = now_ms()

    case :ets.lookup(@table_name, key) do
      [] ->
        :ets.insert_new(@table_name, {key, :in_flight, now})

      [{_key, :in_flight, _at}] ->
        false

      [{_key, :failed, _failed_at}] ->
        # Atomically replace the failure record only if it is old enough, so
        # concurrent callers cannot both claim the same expired token.
        expired_before = now - threshold_ms()

        match_spec = [
          {{key, :failed, :"$1"}, [{:"=<", :"$1", expired_before}], [{{{:const, key}, :in_flight, {:const, now}}}]}
        ]

        :ets.select_replace(@table_name, match_spec) == 1

      [{_key, :unpinned, _block_number}] ->
        # Same atomic replacement, by the freshness rule of `stale?/2`.
        stale_until_block = BlockNumber.get_max() - @ttl_in_blocks

        match_spec = [
          {{key, :unpinned, :"$1"}, [{:<, :"$1", stale_until_block}], [{{{:const, key}, :in_flight, {:const, now}}}]}
        ]

        :ets.select_replace(@table_name, match_spec) == 1
    end
  end

  # Reserves one of `max_concurrency` fetch slots. On failure, releases the
  # token claim so a later request can retry.
  @spec reserve_slot(key()) :: boolean()
  defp reserve_slot(key) do
    if :ets.update_counter(@table_name, @slots_key, {2, 1}) > max_concurrency() do
      release_slot()
      :ets.delete(@table_name, key)
      false
    else
      true
    end
  end

  defp release_slot, do: :ets.update_counter(@table_name, @slots_key, {2, -1})

  defp max_concurrency do
    case :ets.lookup(@table_name, @max_concurrency_key) do
      [{_key, max_concurrency}] -> max_concurrency
      [] -> @default_max_concurrency
    end
  end

  # Removes expired failure records, in-flight markers that are not backed by a
  # running task (for example, casts lost while the server restarted), and the
  # freshness marks of unpinned reads that no longer hold a token back.
  @spec sweep([key()]) :: :ok
  defp sweep(running_keys) do
    now = now_ms()
    threshold = threshold_ms()
    stale_until_block = BlockNumber.get_max() - @ttl_in_blocks

    :ets.foldl(
      fn
        {key, :failed, failed_at}, acc when now - failed_at >= threshold ->
          [key | acc]

        {key, :in_flight, started_at}, acc when now - started_at >= 2 * threshold ->
          if key in running_keys, do: acc, else: [key | acc]

        {key, :unpinned, block_number}, acc when block_number < stale_until_block ->
          [key | acc]

        _entry, acc ->
          acc
      end,
      [],
      @table_name
    )
    |> Enum.each(&:ets.delete(@table_name, &1))
  end

  defp ensure_table do
    if :ets.whereis(@table_name) == :undefined do
      :ets.new(@table_name, [:set, :named_table, :public, read_concurrency: true, write_concurrency: true])
    end
  end

  defp table_exists?, do: :ets.whereis(@table_name) != :undefined

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval)

  defp key(%Token{contract_address_hash: %{bytes: bytes}}), do: bytes

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp threshold_ms do
    Application.get_env(:indexer, __MODULE__, [])[:threshold] || @default_threshold
  end
end
