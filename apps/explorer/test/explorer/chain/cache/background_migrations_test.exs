# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Cache.BackgroundMigrationsTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Migrator.HeavyDbIndexOperation.UpdateInternalTransactionsPrimaryKey

  test "discovers the completion of the internal transactions primary key update without the propagation" do
    initial_value = BackgroundMigrations.get_heavy_indexes_update_internal_transactions_primary_key_finished()
    BackgroundMigrations.set_heavy_indexes_update_internal_transactions_primary_key_finished(nil)

    on_exit(fn ->
      BackgroundMigrations.set_heavy_indexes_update_internal_transactions_primary_key_finished(initial_value)
    end)

    refute BackgroundMigrations.get_heavy_indexes_update_internal_transactions_primary_key_finished()

    insert(:db_migration_status,
      migration_name: UpdateInternalTransactionsPrimaryKey.migration_name(),
      status: "completed"
    )

    assert BackgroundMigrations.get_heavy_indexes_update_internal_transactions_primary_key_finished()
  end
end
