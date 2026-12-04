# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeVerifiedAddresses do
  @moduledoc """
  Sets `verified` field to `true` for all addresses that have a corresponding
  entry in `smart_contracts` table.

  NOTE: This migrator runs on every application start. The migration (re)starts
  if any unprocessed data appeared (or still present) in the database. Its
  outcome is kept in `migrations_status`, see `migration_finished?/0`.
  """

  use GenServer, restart: :transient

  import Ecto.Query

  alias Explorer.Chain.{Address, SmartContract}
  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Migrator.MigrationStatus
  alias Explorer.Repo

  @migration_name "sanitize_verified_addresses"

  @doc """
  Name under which the status of the sanitizer is kept in `migrations_status`.
  """
  @spec migration_name() :: String.t()
  def migration_name, do: @migration_name

  @doc """
  Whether the last run of the sanitizer found nothing left to fix.

  The status is kept in the database so that the nodes which do not run the
  sanitizer can tell whether `addresses.verified` is set for every smart
  contract. A run which finds unprocessed data puts the status back to
  `started` until it is done.
  """
  @spec migration_finished?() :: boolean()
  def migration_finished? do
    MigrationStatus.get_status(@migration_name) == "completed"
  end

  @doc """
  Smart contracts whose address exists but is not marked as verified.

  The query is driven from `smart_contracts` and anti-joined with the verified
  addresses, so that it is answered from `smart_contracts_address_hash_index`
  and the partial `addresses_verified_hash_index`. Looking for addresses with
  `verified` unset instead takes a primary key lookup in `addresses` per smart
  contract, which is slowest when there is nothing left to fix.
  """
  @spec unprocessed_data_query() :: Ecto.Query.t()
  def unprocessed_data_query do
    from(smart_contract in SmartContract,
      as: :smart_contract,
      where:
        not exists(
          from(address in Address,
            where: address.hash == parent_as(:smart_contract).address_hash and address.verified == true
          )
        ),
      where: exists(from(address in Address, where: address.hash == parent_as(:smart_contract).address_hash))
    )
  end

  @doc """
  Whether there is at least one smart contract whose address is not marked as
  verified.
  """
  @spec unprocessed_data_exists?() :: boolean()
  def unprocessed_data_exists? do
    Repo.exists?(unprocessed_data_query(), timeout: :infinity)
  end

  def last_unprocessed_identifiers do
    limit = batch_size() * concurrency()

    unprocessed_data_query()
    |> select([smart_contract], smart_contract.address_hash)
    |> limit(^limit)
    |> Repo.all(timeout: :infinity)
  end

  def update_batch(address_hashes) do
    query =
      from(address in Address,
        where: address.hash in ^address_hashes,
        update: [set: [verified: true]]
      )

    {count, _} = Repo.update_all(query, [], timeout: :infinity)

    count
  end

  def start_link(_) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl true
  def init(_) do
    {:ok, %{}, {:continue, :ok}}
  end

  # Called once when the GenServer starts to initialize the migration process by
  # checking its current status and taking appropriate action.
  #
  # ## Parameters
  # - `state`: The current state of the GenServer
  #
  # ## Returns
  # - `{:stop, :normal, state}` if migration is completed
  # - `{:noreply, state}` to continue with migration, where state is restored
  #   from the previous run or initialized as empty map
  @impl true
  def handle_continue(:ok, state) do
    if unprocessed_data_exists?() do
      MigrationStatus.set_status(@migration_name, "started")
      # `nil` drops the cached value, here and on the nodes it is propagated to,
      # so that the next read falls back to the status in the database. A
      # cached `false` would stay if the final `true` did not reach a node.
      BackgroundMigrations.set_sanitize_verified_addresses_finished(nil)
      schedule_batch_migration(0)
      {:noreply, %{}}
    else
      update_cache()
      {:stop, :normal, state}
    end
  end

  # Processes a batch of unprocessed identifiers for migration.
  #
  # Retrieves the next batch of unprocessed identifiers and processes them in
  # parallel. If no identifiers remain, completes the migration. Otherwise,
  # processes the batch and continues migration.
  #
  # When identifiers are found, the function splits them into chunks and
  # processes each chunk by spawning a task that calls update_batch. It waits
  # for all tasks to complete with no timeout limit. After processing, it
  # checkpoints the state to allow using it after restart, then schedules the
  # next batch processing using the configured timeout from the application
  # config (defaults to 0ms if not set).
  #
  # When no more identifiers are found, the process is simply stopped.
  #
  # ## Parameters
  # - `state`: Current migration state containing progress information
  #
  # ## Returns
  # - `{:stop, :normal, new_state}` when migration is complete
  # - `{:noreply, new_state}` when more batches remain to be processed
  @impl true
  def handle_info(:migrate_batch, _state) do
    case last_unprocessed_identifiers() do
      [] ->
        update_cache()
        {:stop, :normal, %{}}

      identifiers ->
        identifiers
        |> Enum.chunk_every(batch_size())
        |> Enum.map(&run_task/1)
        |> Task.await_many(:infinity)

        schedule_batch_migration()

        {:noreply, %{}}
    end
  end

  @spec run_task([any()]) :: any()
  defp run_task(batch), do: Task.async(fn -> update_batch(batch) end)

  # Schedules the next batch migration by sending a delayed :migrate_batch message.
  #
  # ## Parameters
  # - `timeout`: Optional delay in milliseconds before sending the message. If nil,
  #   uses the configured timeout from application config, defaulting to 0.
  #
  # ## Returns
  # - Reference to the scheduled timer
  @spec schedule_batch_migration(timeout :: non_neg_integer | nil) :: reference()
  defp schedule_batch_migration(timeout \\ nil) do
    Process.send_after(
      self(),
      :migrate_batch,
      timeout || Application.get_env(:explorer, __MODULE__)[:timeout]
    )
  end

  @spec update_cache() :: :ok
  defp update_cache do
    MigrationStatus.set_status(@migration_name, "completed")
    BackgroundMigrations.set_sanitize_verified_addresses_finished(true)
  end

  @spec batch_size() :: non_neg_integer()
  defp batch_size do
    Application.get_env(:explorer, __MODULE__)[:batch_size]
  end

  @spec concurrency() :: non_neg_integer()
  defp concurrency do
    Application.get_env(:explorer, __MODULE__)[:concurrency]
  end
end
