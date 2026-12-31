# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropTokensNamePartialFtsIndex do
  @moduledoc """
  Drops index "tokens_name_partial_fts_index" on the `tokens` table.

  The index is built with the `english` text search configuration and is replaced by
  "tokens_name_partial_simple_fts_index". The token search switches to the `simple` configuration
  only when both `simple` indexes on the table are built, so the operation waits for both of them.
  It waits for the creation of the dropped index as well, so the index is not created again after
  it's dropped.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation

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
end
