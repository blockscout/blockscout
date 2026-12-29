# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.WriteLock do
  @moduledoc """
  Probes whether a table can be written to without waiting for a conflicting
  table lock.

  A write takes a `ROW EXCLUSIVE` lock on the table, which waits behind the
  `ACCESS EXCLUSIVE` lock held by `VACUUM FULL`, `CLUSTER` or most forms of
  `ALTER TABLE` for the whole duration of the operation. A block import waiting
  for such a lock stops the indexing and keeps the rows it already locked.

  `acquire/3` takes the `ROW EXCLUSIVE` lock explicitly at the beginning of the
  write and gives up after a short `lock_timeout`. The caller then defers the
  write (see `Explorer.Utility.DeferredImportQueue`) instead of waiting.

  The "locked" state is remembered per table in `:persistent_term`. While a
  table is known to be locked, the next probes don't wait at all (`NOWAIT`). A
  successful probe resets the state. The state is changed only on transitions,
  since every `:persistent_term.put/2` triggers a global GC.
  """

  require Logger

  @default_lock_timeout 1_000

  @doc """
  Takes a `ROW EXCLUSIVE` lock on the table of the given Ecto schema within the
  current transaction of `repo`. Must be called inside a transaction.

  Waits for the lock up to the configured `lock_timeout` (see
  `lock_timeout/0`). Doesn't wait at all when the table is known to be locked
  (see `locked?/1`), when the configured timeout is `0`, or when the `nowait:
  true` option is given.

  The lock request runs in a savepoint, so the transaction stays usable when
  the lock is not available.

  ## Returns
  - `:ok` - the lock is taken and held until the end of the transaction.
  - `:locked` - the table is locked by a conflicting lock (SQLSTATE `55P03`).

  Any other database error is raised.
  """
  @spec acquire(Ecto.Repo.t(), module(), Keyword.t()) :: :ok | :locked
  def acquire(repo, schema, opts \\ []) do
    table = schema.__schema__(:source)
    configured_lock_timeout = lock_timeout()

    nowait? = Keyword.get(opts, :nowait, false) or configured_lock_timeout == 0 or locked?(schema)

    result =
      if nowait? do
        lock_table(repo, table, "NOWAIT")
      else
        lock_table_with_timeout(repo, table, configured_lock_timeout)
      end

    case result do
      {:ok, _} ->
        set_locked(repo, schema, table, false)
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} ->
        set_locked(repo, schema, table, true)
        :locked

      {:error, error} ->
        raise error
    end
  end

  @doc """
  Returns `true` when the last probe of the table of the given Ecto schema
  found the table locked.
  """
  @spec locked?(module()) :: boolean()
  def locked?(schema) do
    :persistent_term.get(flag_key(schema), false)
  end

  @doc """
  The configured lock timeout in milliseconds. `0` means that the lock is never
  waited for.
  """
  @spec lock_timeout() :: non_neg_integer()
  def lock_timeout do
    case Application.get_env(:explorer, __MODULE__, [])[:lock_timeout] do
      timeout when is_integer(timeout) and timeout >= 0 -> timeout
      _ -> @default_lock_timeout
    end
  end

  defp lock_table(repo, table, suffix) do
    # `LOCK TABLE` doesn't accept the table name as a bind parameter; the name
    # comes from the Ecto schema only
    repo.query("LOCK TABLE #{table} IN ROW EXCLUSIVE MODE #{suffix}", [], mode: :savepoint)
  end

  # `lock_timeout` is set for the lock request only and reset right after it:
  # `SET LOCAL` runs outside of the savepoint, so it is not rolled back with
  # it, and a leftover timeout would limit the waits on rows later in the same
  # transaction.
  defp lock_table_with_timeout(repo, table, timeout) do
    # `SET` doesn't accept bind parameters; the value is a checked integer.
    repo.query!("SET LOCAL lock_timeout = #{timeout}")

    try do
      lock_table(repo, table, "")
    after
      repo.query!("SET LOCAL lock_timeout TO DEFAULT")
    end
  end

  defp set_locked(repo, schema, table, locked?) do
    if locked?(schema) != locked? do
      if locked? do
        log_locked(repo, table)
      else
        Logger.info(fn -> [table, " table is writable again"] end)
      end

      :persistent_term.put(flag_key(schema), locked?)
    end
  end

  defp log_locked(repo, table) do
    Logger.warning(fn ->
      [
        table,
        " table is locked by a conflicting lock, the writes to it are deferred. Lock holders and waiters: ",
        inspect(lock_holders(repo, table)),
        ". CLUSTER / VACUUM FULL progress: ",
        inspect(cluster_progress(repo, table))
      ]
    end)
  end

  defp lock_holders(repo, table) do
    diagnostic_query(
      repo,
      """
      SELECT l.pid, l.mode, l.granted,
             EXTRACT(EPOCH FROM now() - a.xact_start)::bigint AS transaction_age_seconds,
             left(a.query, 200) AS query
      FROM pg_locks l
      JOIN pg_stat_activity a ON a.pid = l.pid
      WHERE l.relation = $1::text::regclass AND l.pid <> pg_backend_pid()
      """,
      [table]
    )
  end

  defp cluster_progress(repo, table) do
    diagnostic_query(
      repo,
      """
      SELECT pid, command, phase, heap_blks_total, heap_blks_scanned, heap_tuples_written
      FROM pg_stat_progress_cluster
      WHERE relid = $1::text::regclass
      """,
      [table]
    )
  end

  # Diagnostics only, they never affect the probe result
  defp diagnostic_query(repo, query, params) do
    case repo.query(query, params, mode: :savepoint) do
      {:ok, %Postgrex.Result{columns: columns, rows: rows}} ->
        Enum.map(rows, &Enum.zip(columns, &1))

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp flag_key(schema), do: {__MODULE__, schema.__schema__(:source)}
end
