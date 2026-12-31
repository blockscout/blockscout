# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo do
  use Ecto.Repo,
    otp_app: :explorer,
    adapter: Ecto.Adapters.Postgres

  require Logger

  alias Explorer.Repo.ConfigHelper
  alias Explorer.Utility.AddressIdToAddressHash.Cache, as: AddressIdToAddressHashCache

  # Default timeout of `DBConnection`
  @default_timeout :timer.seconds(15)

  @doc """
  Dynamically loads the repository url from the
  DATABASE_URL environment variable.
  """
  def init(_, opts) do
    {:ok, opts} = ConfigHelper.init_repo_module(__MODULE__, opts)

    {:ok, AddressIdToAddressHashCache.add_invalidation_on_connect(opts)}
  end

  def logged_transaction(fun_or_multi, opts \\ []) do
    transaction_id = :erlang.unique_integer([:positive])

    Explorer.Logger.metadata(
      fn ->
        {microseconds, value} = :timer.tc(__MODULE__, :transaction, [fun_or_multi, opts])

        milliseconds = div(microseconds, 100) / 10.0
        Logger.debug(["transaction_time=", :io_lib_format.fwrite_g(milliseconds), ?m, ?s])

        value
      end,
      transaction_id: transaction_id
    )
  end

  @doc """
  Runs `fun`, which executes `statements_count` statements, so that either all of
  them take effect or none.

  A transaction is opened only when it is needed: a single statement is atomic on
  its own, and a caller that is already in a transaction keeps control over it. In
  particular, such a caller can still rescue an exception raised by `fun` before the
  database is reached, which a nested transaction would turn into a rollback of the
  outer one.

  ## Parameters
  - `statements_count`: The number of statements `fun` executes.
  - `fun`: The function to run.
  - `opts`: Accepts `:timeout`, the timeout of one statement. The timeout of a
    transaction covers all its statements, so it is multiplied by `statements_count`.
    Defaults to the timeout configured for the repo.

  ## Returns
  - The result of `fun`. An exception raised by `fun` rolls everything back and reaches the caller.
  """
  @spec run_atomically(non_neg_integer(), (-> result), Keyword.t()) :: result when result: any()
  def run_atomically(statements_count, fun, opts \\ []) when is_function(fun, 0) do
    if statements_count <= 1 or in_transaction?() do
      fun.()
    else
      {:ok, result} = transaction(fun, timeout: transaction_timeout(statements_count, opts))

      result
    end
  end

  defp transaction_timeout(statements_count, opts) do
    repo_timeout = :explorer |> Application.get_env(__MODULE__, []) |> Keyword.get(:timeout, @default_timeout)

    case Keyword.get(opts, :timeout, repo_timeout) do
      :infinity -> :infinity
      timeout -> timeout * statements_count
    end
  end

  @doc """
  Chunks elements into multiple `insert_all`'s to avoid DB driver param limits.

  The chunks are inserted atomically: if one of them fails, none is stored, see
  `run_atomically/3`. The locks taken by a chunk are therefore held until the last one
  is inserted, so `elements` should be sorted in the lock order of the table.
  """
  def safe_insert_all(kind, elements, opts) do
    chunks = Enum.chunk_every(elements, 500)

    chunks
    |> length()
    |> run_atomically(fn -> insert_chunks(kind, chunks, opts) end, Keyword.take(opts, [:timeout]))
  end

  defp insert_chunks(kind, chunks, opts) do
    returning = opts[:returning]

    Enum.reduce(chunks, {0, []}, fn chunk, {total_count, acc} ->
      {count, inserted} =
        try do
          insert_all(kind, chunk, opts)
        rescue
          exception ->
            old_truncate = Application.get_env(:logger, :truncate)
            Logger.configure(truncate: :infinity)

            Logger.error(fn ->
              [
                "Could not insert all of chunk into ",
                to_string(kind),
                " using options because of error.\n",
                "\n",
                "Chunk Size: ",
                chunk |> length() |> to_string(),
                "\n",
                "Chunk:\n",
                "\n",
                inspect(chunk, limit: :infinity, printable_limit: :infinity),
                "\n",
                "\n",
                "Options:\n",
                "\n",
                inspect(opts),
                "\n",
                "\n",
                "Exception:\n",
                "\n",
                Exception.format(:error, exception, __STACKTRACE__)
              ]
            end)

            Logger.configure(truncate: old_truncate)

            # reraise to kill caller
            reraise exception, __STACKTRACE__
        end

      if returning do
        {count + total_count, acc ++ inserted}
      else
        {count + total_count, nil}
      end
    end)
  end

  def stream_in_transaction(query, fun) when is_function(fun, 1) do
    transaction(
      fn ->
        query
        |> stream(timeout: :infinity)
        |> fun.()
      end,
      timeout: :infinity
    )
  end

  def stream_each(query, fun) when is_function(fun, 1) do
    stream_in_transaction(query, &Enum.each(&1, fun))
  end

  def stream_reduce(query, initial, reducer) when is_function(reducer, 2) do
    stream_in_transaction(query, &Enum.reduce(&1, initial, reducer))
  end

  if Mix.env() == :test do
    def replica, do: __MODULE__
  else
    def replica, do: (Application.get_env(:explorer, :replica_inaccessible?) && Explorer.Repo) || replica_repo()
  end

  def replica_repo, do: Explorer.Repo.Replica1

  def account_repo, do: Explorer.Repo.Account

  defmodule Replica1 do
    use Ecto.Repo,
      otp_app: :explorer,
      adapter: Ecto.Adapters.Postgres,
      read_only: true

    def init(_, opts) do
      {:ok, opts} = ConfigHelper.init_repo_module(__MODULE__, opts)

      {:ok, AddressIdToAddressHashCache.add_invalidation_on_connect(opts)}
    end
  end

  for repo <- [
        # Feature dependent repos
        Explorer.Repo.Account,
        Explorer.Repo.BridgedTokens,
        Explorer.Repo.ShrunkInternalTransactions,
        Explorer.Repo.EventNotifications,

        # Chain-type dependent repos
        Explorer.Repo.Arbitrum,
        Explorer.Repo.Bera,
        Explorer.Repo.Beacon,
        Explorer.Repo.Blackfort,
        Explorer.Repo.Celo,
        Explorer.Repo.Eden,
        Explorer.Repo.Filecoin,
        Explorer.Repo.Optimism,
        Explorer.Repo.PolygonEdge,
        Explorer.Repo.RSK,
        Explorer.Repo.Shibarium,
        Explorer.Repo.Stability,
        Explorer.Repo.Suave,
        Explorer.Repo.ZkSync
      ] do
    defmodule repo do
      use Ecto.Repo,
        otp_app: :explorer,
        adapter: Ecto.Adapters.Postgres

      def init(_, opts) do
        ConfigHelper.init_repo_module(__MODULE__, opts)
      end
    end
  end
end
