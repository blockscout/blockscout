# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropTokensTrgmIdx do
  @moduledoc """
  Drops index "tokens_trgm_idx" on the `tokens` table.

  The index is built with the `english` text search configuration and is replaced by
  "tokens_symbol_name_simple_fts_index". The token search switches to the `simple` configuration
  only when both `simple` indexes on the table are built, so the operation waits for both of them.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    CreateTokensNamePartialSimpleFtsIndex,
    CreateTokensSymbolNameSimpleFtsIndex
  }

  @table_name :tokens
  @index_name "tokens_trgm_idx"
  @operation_type :drop

  @impl HeavyDbIndexOperation
  def dependent_from_migrations do
    [
      CreateTokensSymbolNameSimpleFtsIndex.migration_name(),
      CreateTokensNamePartialSimpleFtsIndex.migration_name()
    ]
  end
end
