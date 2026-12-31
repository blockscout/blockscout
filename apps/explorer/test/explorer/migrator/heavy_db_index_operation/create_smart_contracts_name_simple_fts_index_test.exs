# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.CreateSmartContractsNameSimpleFtsIndexTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Migrator.{HeavyDbIndexOperation, MigrationStatus}
  alias Explorer.Migrator.HeavyDbIndexOperation.Helper

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    CreateSmartContractsNameSimpleFtsIndex,
    DropSmartContractsTrgmIdx
  }

  describe "Replaces `smart_contracts_trgm_idx` with `smart_contracts_name_simple_fts_index`" do
    setup do
      configuration = Application.get_env(:explorer, HeavyDbIndexOperation)
      Application.put_env(:explorer, HeavyDbIndexOperation, Keyword.merge(configuration || [], check_interval: 200))

      index_finished? = BackgroundMigrations.get_heavy_indexes_create_smart_contracts_name_simple_fts_index_finished()

      on_exit(fn ->
        Application.put_env(:explorer, HeavyDbIndexOperation, configuration)
        BackgroundMigrations.set_heavy_indexes_create_smart_contracts_name_simple_fts_index_finished(index_finished?)
      end)

      :ok
    end

    test "Creates the new index and drops the legacy one after that" do
      create_migration_name = "heavy_indexes_create_smart_contracts_name_simple_fts_index"
      drop_migration_name = "heavy_indexes_drop_smart_contracts_trgm_idx"
      new_index_name = "smart_contracts_name_simple_fts_index"
      legacy_index_name = "smart_contracts_trgm_idx"

      assert MigrationStatus.get_status(create_migration_name) == nil
      assert MigrationStatus.get_status(drop_migration_name) == nil
      assert Helper.db_index_exists_and_valid?(new_index_name) == %{exists?: false, valid?: nil}
      assert Helper.db_index_exists_and_valid?(legacy_index_name) == %{exists?: true, valid?: true}

      DropSmartContractsTrgmIdx.start_link([])
      Process.sleep(100)

      # The legacy index is kept until the new one is created
      assert MigrationStatus.get_status(drop_migration_name) == nil
      assert Helper.db_index_exists_and_valid?(legacy_index_name) == %{exists?: true, valid?: true}

      CreateSmartContractsNameSimpleFtsIndex.start_link([])
      Process.sleep(500)

      assert MigrationStatus.get_status(create_migration_name) == "completed"
      assert Helper.db_index_exists_and_valid?(new_index_name) == %{exists?: true, valid?: true}
      assert BackgroundMigrations.get_heavy_indexes_create_smart_contracts_name_simple_fts_index_finished() == true

      Process.sleep(500)

      assert MigrationStatus.get_status(drop_migration_name) == "completed"
      assert Helper.db_index_exists_and_valid?(legacy_index_name) == %{exists?: false, valid?: nil}
    end
  end
end
