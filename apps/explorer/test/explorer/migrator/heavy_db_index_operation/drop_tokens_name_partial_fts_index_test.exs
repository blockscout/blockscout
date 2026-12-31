# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.DropTokensNamePartialFtsIndexTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Migrator.{HeavyDbIndexOperation, MigrationStatus}
  alias Explorer.Migrator.HeavyDbIndexOperation.Helper

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    CreateTokensNamePartialFtsIndex,
    CreateTokensNamePartialSimpleFtsIndex,
    CreateTokensSymbolNameSimpleFtsIndex,
    DropTokensNamePartialFtsIndex
  }

  @legacy_index_name "tokens_name_partial_fts_index"
  @drop_migration_name "heavy_indexes_drop_tokens_name_partial_fts_index"

  describe "Drops heavy index `tokens_name_partial_fts_index`" do
    setup do
      configuration = Application.get_env(:explorer, HeavyDbIndexOperation)
      Application.put_env(:explorer, HeavyDbIndexOperation, Keyword.merge(configuration || [], check_interval: 100))

      legacy_index_finished? = BackgroundMigrations.get_heavy_indexes_create_tokens_name_partial_fts_index_finished()

      symbol_name_index_finished? =
        BackgroundMigrations.get_heavy_indexes_create_tokens_symbol_name_simple_fts_index_finished()

      name_index_finished? =
        BackgroundMigrations.get_heavy_indexes_create_tokens_name_partial_simple_fts_index_finished()

      on_exit(fn ->
        Application.put_env(:explorer, HeavyDbIndexOperation, configuration)

        BackgroundMigrations.set_heavy_indexes_create_tokens_name_partial_fts_index_finished(legacy_index_finished?)

        BackgroundMigrations.set_heavy_indexes_create_tokens_symbol_name_simple_fts_index_finished(
          symbol_name_index_finished?
        )

        BackgroundMigrations.set_heavy_indexes_create_tokens_name_partial_simple_fts_index_finished(
          name_index_finished?
        )
      end)

      :ok
    end

    test "Waits for the creation of the legacy index which doesn't exist yet, and drops it after that" do
      # The legacy index is created by a heavy index operation, not by a DB migration
      assert Helper.db_index_exists_and_valid?(@legacy_index_name) == %{exists?: false, valid?: nil}
      assert MigrationStatus.get_status(@drop_migration_name) == nil

      DropTokensNamePartialFtsIndex.start_link([])
      Process.sleep(300)

      # The absent index is not considered as dropped: it's going to be created
      assert MigrationStatus.get_status(@drop_migration_name) == nil

      CreateTokensNamePartialSimpleFtsIndex.start_link([])
      CreateTokensSymbolNameSimpleFtsIndex.start_link([])

      wait_for_migration(CreateTokensNamePartialSimpleFtsIndex.migration_name())
      wait_for_migration(CreateTokensSymbolNameSimpleFtsIndex.migration_name())
      Process.sleep(300)

      assert MigrationStatus.get_status(@drop_migration_name) == nil

      CreateTokensNamePartialFtsIndex.start_link([])

      wait_for_migration(CreateTokensNamePartialFtsIndex.migration_name())
      wait_for_migration(@drop_migration_name)

      assert Helper.db_index_exists_and_valid?(@legacy_index_name) == %{exists?: false, valid?: nil}
      assert Helper.db_index_exists_and_valid?("tokens_name_partial_simple_fts_index") == %{exists?: true, valid?: true}
      assert Helper.db_index_exists_and_valid?("tokens_symbol_name_simple_fts_index") == %{exists?: true, valid?: true}
    end
  end

  defp wait_for_migration(migration_name, attempts \\ 50) do
    cond do
      MigrationStatus.get_status(migration_name) == "completed" ->
        :ok

      attempts == 0 ->
        flunk("Migration #{migration_name} is not completed")

      true ->
        Process.sleep(100)
        wait_for_migration(migration_name, attempts - 1)
    end
  end
end
