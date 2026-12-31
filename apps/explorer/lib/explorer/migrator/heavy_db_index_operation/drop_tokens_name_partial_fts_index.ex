# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropTokensNamePartialFtsIndex do
  @moduledoc """
  Drops index "tokens_name_partial_fts_index" on the `tokens` table.

  The index is built with the `english` text search configuration and is replaced by
  "tokens_name_partial_simple_fts_index". The token search switches to the `simple` configuration
  only when both `simple` indexes on the table are built, so the operation waits for both of them.
  It waits for the creation of the dropped index as well, so the index is not created again after
  it's dropped: an absent index is not considered as dropped until its creation is completed.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation
  alias Explorer.Migrator.HeavyDbIndexOperation.Helper, as: HeavyDbIndexOperationHelper

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    CreateTokensNamePartialFtsIndex,
    CreateTokensNamePartialSimpleFtsIndex,
    CreateTokensSymbolNameSimpleFtsIndex
  }

  @table_name :tokens
  @index_name "tokens_name_partial_fts_index"
  @operation_type :drop

  @impl HeavyDbIndexOperation
  def dependent_from_migrations do
    [
      CreateTokensNamePartialFtsIndex.migration_name(),
      CreateTokensNamePartialSimpleFtsIndex.migration_name(),
      CreateTokensSymbolNameSimpleFtsIndex.migration_name()
    ]
  end

  # The index is created by a heavy operation as well, not by a DB migration, so it may not
  # exist yet (e.g. in a new instance). The absence of the index means that it's dropped only
  # once its creation is completed; otherwise the index would be created after this
  # operation is marked as completed, and would never be dropped.
  @impl HeavyDbIndexOperation
  def db_index_operation_status do
    if CreateTokensNamePartialFtsIndex.migration_finished?() do
      HeavyDbIndexOperationHelper.db_index_dropping_status(@index_name)
    else
      :not_initialized
    end
  end
end
