defmodule Explorer.Chain.Cache.TotalEntries do
  @moduledoc """
  Cache for Total Entries.
  """

  @default_cache_period :timer.hours(2)

  use Explorer.Chain.MapCache,
    name: :total_entries,
    key: :cached_result,
    key: :async_task,
    global_ttl: cache_period(),
    ttl_check_interval: :timer.minutes(15),
    callback: &async_task_on_deletion(&1)

  require Logger

  alias Ecto.Adapters.SQL
  alias Explorer.Repo

  # Tables whose estimated row count may be requested through
  # `GET /api/metrics/total/:table_name`. Anything else is rejected.
  @allowed_tables ~w(
    addresses
    blocks
    fee_payments
    forward_transfers
    internal_transactions
    logs
    smart_contracts
    token_transfers
    tokens
    transactions
    withdrawals
  )

  @spec allowed_tables() :: [String.t()]
  def allowed_tables, do: @allowed_tables

  @doc """
  Normalizes a user supplied table name. Returns `{:ok, table_name}` when the table is in the
  allowlist and `:error` otherwise.
  """
  @spec validate_table_name(term()) :: {:ok, String.t()} | :error
  def validate_table_name(table_name) when is_binary(table_name) do
    downcased = String.downcase(table_name)

    if downcased in @allowed_tables do
      {:ok, downcased}
    else
      :error
    end
  end

  def validate_table_name(_), do: :error

  def cached_results(table_name) do
    cached_value = __MODULE__.get_cached_result()

    if is_nil(cached_value) do
      db_results(table_name)
    else
      cached_value
    end
  end

  def db_results(table_name) do
    with {:ok, table} <- validate_table_name(table_name),
         %Postgrex.Result{rows: [[count]]} <-
           SQL.query!(
             Repo,
             "SELECT reltuples::BIGINT AS estimate
      FROM pg_class
      WHERE relname = $1 AND relkind = 'r'",
             [table]
           ) do
      count
    else
      _ -> nil
    end
  end

  defp handle_fallback(:cached_result) do
    # This will get the task PID if one exists and launch a new task if not
    # See next `handle_fallback` definition
    get_async_task()

    {:return, nil}
  end

  defp handle_fallback(:async_task) do
    # If this gets called it means an async task was requested, but none exists
    # so a new one needs to be launched
    {:ok, task} =
      Task.start(fn ->
        try do
          result = Repo.aggregate(db_results(""), :cached_result, :hash, timeout: :infinity)

          set_cached_result(result)
        rescue
          e ->
            Logger.debug([
              "Coudn't update Total Entries test #{inspect(e)}"
            ])
        end

        set_async_task(nil)
      end)

    {:update, task}
  end

  # By setting this as a `callback` an async task will be started each time the
  # `count` expires (unless there is one already running)
  defp async_task_on_deletion({:delete, _, :cached_result}), do: get_async_task()

  defp async_task_on_deletion(_data), do: nil

  defp cache_period do
    "CACHE_TOTAL_ENTRIES"
    |> System.get_env("")
    |> Integer.parse()
    |> case do
      {integer, ""} -> :timer.seconds(integer)
      _ -> @default_cache_period
    end
  end
end
