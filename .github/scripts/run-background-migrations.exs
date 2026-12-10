# Runs all enabled background migrations (`Explorer.Migrator.*`) to completion.
#
# Intended for a database that has only the Ecto migrations applied and no
# indexed data: on such a database every background migration finishes during
# the application startup. The script starts the `:explorer` application only
# (no indexer, no web application), then waits until no migrator process is
# alive and no migration is left in the "started" status. A migration, which
# stopped in another status (e.g. waiting for a feature to be enabled), does
# not block the completion and is only reported.
#
# Usage (from the repository root, not in the `test` environment, since it
# disables background migrations):
#
#     mix run --no-start .github/scripts/run-background-migrations.exs

alias Explorer.Migrator.MigrationStatus
alias Explorer.Repo

timeout_seconds = "BACKGROUND_MIGRATIONS_TIMEOUT_SECONDS" |> System.get_env("600") |> String.to_integer()
poll_interval_ms = 2_000

{:ok, _} = Application.ensure_all_started(:explorer)

deadline = System.monotonic_time(:second) + timeout_seconds

running_migrators = fn ->
  for {id, pid, _type, _modules} <- Supervisor.which_children(Explorer.Supervisor),
      is_pid(pid),
      String.starts_with?(inspect(id), "Explorer.Migrator."),
      do: id
end

wait = fn wait ->
  running = running_migrators.()
  uncompleted = MigrationStatus.fetch_uncompleted_migrations()
  in_progress = for %{status: "started", migration_name: name} <- uncompleted, do: name

  cond do
    running == [] and in_progress == [] ->
      uncompleted

    System.monotonic_time(:second) > deadline ->
      IO.puts(:stderr, "Background migrations did not complete in #{timeout_seconds} seconds")
      IO.puts(:stderr, "Running migrators: #{inspect(running, limit: :infinity)}")
      IO.puts(:stderr, "Migrations in progress: #{inspect(in_progress, limit: :infinity)}")
      System.halt(1)

    true ->
      Process.sleep(poll_interval_ms)
      wait.(wait)
  end
end

not_completed = wait.(wait)

total_count = Repo.aggregate(MigrationStatus, :count)

if total_count == 0 do
  IO.puts(:stderr, "No background migrations were run: check that they are enabled in the #{Mix.env()} environment")
  System.halt(1)
end

IO.puts("Background migrations completed: #{total_count - length(not_completed)}")

for %{migration_name: name, status: status} <- not_completed do
  IO.puts("Background migration #{name} stopped in the status: #{status}")
end
