# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.StatementTimeout do
  @moduledoc """
  Runs read queries which the database must abort when they take too long.

  The client timeout of a query doesn't stop it in the database. `run/3`
  executes the given function inside a transaction with the PostgreSQL
  `statement_timeout` parameter set for that transaction only (`SET LOCAL`), so
  the database itself aborts the query.
  """

  require Logger

  @doc """
  Runs `fun` with the given repo inside a transaction with PostgreSQL
  `statement_timeout` set for that transaction to `statement_timeout`
  milliseconds. The timeout applies to each query separately.

  `fun` receives the repo and must use it for all its queries, so they run on
  the transaction connection.

  ## Returns

  - `{:ok, result}` where `result` is the return value of `fun`.
  - `{:error, :statement_timeout}` when a query inside `fun` took longer than
    the timeout. The transaction is rolled back.
  """
  @spec run(module(), pos_integer(), (module() -> result)) :: {:ok, result} | {:error, :statement_timeout}
        when result: term()
  def run(repo, statement_timeout, fun)
      when is_atom(repo) and is_integer(statement_timeout) and statement_timeout > 0 and is_function(fun, 1) do
    repo.transaction(fn ->
      # `SET` doesn't accept bind parameters; the value is a checked integer.
      repo.query!("SET LOCAL statement_timeout = #{statement_timeout}")
      fun.(repo)
    end)
  rescue
    error in Postgrex.Error ->
      case error do
        %Postgrex.Error{postgres: %{code: :query_canceled}} ->
          Logger.warning("Query on #{inspect(repo)} aborted after running longer than #{statement_timeout} ms")
          {:error, :statement_timeout}

        _ ->
          reraise error, __STACKTRACE__
      end
  end
end
