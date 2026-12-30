# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndexTest do
  use Explorer.DataCase, async: false

  alias Explorer.Migrator.{HeavyDbIndexOperation, MigrationStatus}

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex,
    Helper,
    UpdateInternalTransactionsPrimaryKey
  }

  @index_name "internal_transactions_block_number_DESC_transaction_index_DESC_index_DESC_index"
  # PostgreSQL truncates the names to 63 bytes
  @stored_index_name "internal_transactions_block_number_DESC_transaction_index_DESC_"

  setup do
    configuration = Application.get_env(:explorer, HeavyDbIndexOperation)
    Application.put_env(:explorer, HeavyDbIndexOperation, Keyword.merge(configuration || [], check_interval: 50))

    on_exit(fn ->
      Application.put_env(:explorer, HeavyDbIndexOperation, configuration)
    end)

    # the index is left by the previous versions of the application
    :ok =
      Helper.create_db_index(@index_name, :internal_transactions, [
        "block_number DESC",
        "transaction_index DESC",
        "index DESC"
      ])

    :ok
  end

  test "finds the index by its name truncated by PostgreSQL" do
    assert stored_index_names() == [@stored_index_name]
    assert Helper.db_index_exists_and_valid?(@index_name) == %{exists?: true, valid?: true}

    migration = DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex
    assert migration.db_index_operation_status() == :not_initialized
    assert migration.check_db_index_operation_progress() == :finished_or_not_started

    assert migration.db_index_operation() == :ok
    assert migration.db_index_operation_status() == :completed
    assert stored_index_names() == []
  end

  test "drops the index only after the primary key is updated" do
    assert_dropped_after_primary_key_update()
  end

  test "drops the invalid index left by an interrupted creation" do
    Repo.query!("UPDATE pg_index SET indisvalid = false WHERE indexrelid = $1::text::regclass", [
      ~s("#{@stored_index_name}")
    ])

    assert Helper.db_index_exists_and_valid?(@index_name) == %{exists?: true, valid?: false}

    assert_dropped_after_primary_key_update()
  end

  test "drops the index right on the start if there are no blocks and the primary key is updated" do
    complete(UpdateInternalTransactionsPrimaryKey)

    assert DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex.start_link([]) == :ignore
    assert stored_index_names() == []
  end

  defp assert_dropped_after_primary_key_update do
    # with blocks in the DB `init/1` leaves the operation to the status checks
    insert(:block)
    migration_name = DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex.migration_name()

    {:ok, pid} = DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex.start_link([])
    ref = Process.monitor(pid)

    refute_receive {:DOWN, ^ref, :process, ^pid, _}, 150
    assert MigrationStatus.get_status(migration_name) == nil
    assert stored_index_names() == [@stored_index_name]

    complete(UpdateInternalTransactionsPrimaryKey)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert MigrationStatus.get_status(migration_name) == "completed"
    assert stored_index_names() == []
  end

  defp complete(migration) do
    insert(:db_migration_status, migration_name: migration.migration_name(), status: "completed")
  end

  defp stored_index_names do
    %{rows: rows} =
      Repo.query!(
        "SELECT indexname FROM pg_indexes WHERE tablename = 'internal_transactions' AND indexname LIKE '%\\_DESC\\_%'"
      )

    List.flatten(rows)
  end
end
