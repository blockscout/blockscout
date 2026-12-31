# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.CreateTokensSymbolNameSimpleFtsIndex do
  @moduledoc """
  Creates full-text search index on the `symbol` and `name` columns of the `tokens` table.

  The index is built with the `simple` text search configuration: lexemes are
  lowercased words without stemming, so a prefix query matches any word which
  starts with the searched term.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Migrator.HeavyDbIndexOperation
  alias Explorer.Migrator.HeavyDbIndexOperation.Helper, as: HeavyDbIndexOperationHelper

  @table_name :tokens
  @index_name "tokens_symbol_name_simple_fts_index"
  @operation_type :create

  @query_string """
  CREATE INDEX #{HeavyDbIndexOperationHelper.add_concurrently_flag?()} IF NOT EXISTS "#{@index_name}"
  ON #{@table_name} USING GIN (to_tsvector('simple', symbol || ' ' || name));
  """

  @impl HeavyDbIndexOperation
  def update_cache do
    BackgroundMigrations.set_heavy_indexes_create_tokens_symbol_name_simple_fts_index_finished(true)
  end
end
