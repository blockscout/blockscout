# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Optimism.SuperchainConfigUpdater do
  @moduledoc """
  Runs once on startup to populate Optimism constants from Superchain TOML
  (with env fallback) into the `constants` table.
  """

  use GenServer

  require Logger

  alias Explorer.Chain.Optimism.SuperchainConfig

  @max_attempts 3
  @refresh_timeout_ms 20_000
  @retry_backoff_ms 2_000
  @finish_recheck_period_ms 1_000

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl GenServer
  def init(_) do
    if Application.get_env(:explorer, :chain_type) == :optimism do
      {:ok, %{attempt: 0, finished?: false}, {:continue, :refresh}}
    else
      {:ok, %{attempt: 0, finished?: true}}
    end
  end

  @doc """
  Waits until the initial refresh of the Superchain config is finished (successfully or after
  all attempts failed), so that the caller reads the values persisted by this run instead of
  absent or outdated ones. Rechecks every second while the refresh is pending or the updater
  is (re)starting.

  ## Parameters
  - `waiting_module`: The module which called this function (used in the log message).

  ## Returns
  - `:ok` when the refresh is finished.
  """
  @spec wait_for_refresh(module()) :: :ok
  def wait_for_refresh(waiting_module) do
    if refresh_finished?() do
      :ok
    else
      Logger.info(
        "#{inspect(waiting_module)} waits for #{inspect(__MODULE__)} to finish the Superchain config refresh. Rechecking in #{@finish_recheck_period_ms} ms..."
      )

      :timer.sleep(@finish_recheck_period_ms)
      wait_for_refresh(waiting_module)
    end
  end

  # The updater process is busy while a refresh attempt is running, so the state request
  # times out (or the process is not registered yet). Both mean that the refresh is pending.
  defp refresh_finished? do
    case Process.whereis(__MODULE__) do
      nil -> false
      pid -> Map.get(:sys.get_state(pid, @finish_recheck_period_ms), :finished?, false)
    end
  catch
    :exit, _ -> false
  end

  @impl GenServer
  def handle_continue(:refresh, state) do
    {:noreply, maybe_refresh(state)}
  end

  @impl GenServer
  def handle_info(:retry_refresh, state) do
    {:noreply, maybe_refresh(state)}
  end

  defp maybe_refresh(%{attempt: attempt} = state) do
    case refresh_with_timeout() do
      :ok ->
        %{state | finished?: true}

      {:error, reason} ->
        next_attempt = attempt + 1

        if next_attempt < @max_attempts do
          Logger.warning(
            "Superchain config refresh failed (attempt #{next_attempt}/#{@max_attempts}): #{inspect(reason)}. Retrying in #{@retry_backoff_ms}ms."
          )

          Process.send_after(self(), :retry_refresh, @retry_backoff_ms)
          %{state | attempt: next_attempt}
        else
          Logger.error("Superchain config refresh failed after #{@max_attempts} attempts: #{inspect(reason)}")

          # Do not block the waiting fetchers forever: they fall back to the env values.
          %{state | attempt: next_attempt, finished?: true}
        end
    end
  end

  defp refresh_with_timeout do
    task = Task.async(fn -> SuperchainConfig.refresh() end)

    try do
      case Task.await(task, @refresh_timeout_ms) do
        :ok -> :ok
        other -> {:error, {:unexpected_refresh_result, other}}
      end
    catch
      :exit, {:timeout, _} = timeout_reason ->
        Task.shutdown(task, :brutal_kill)
        {:error, timeout_reason}

      :exit, reason ->
        {:error, reason}
    end
  end
end
