# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractsNameSimpleFtsIndex do
  @moduledoc """
  Creates full-text search index on the `name` column of the `smart_contracts` table.

  The index is built with the `simple` text search configuration: lexemes are
  lowercased words without stemming, so a prefix query matches any word which
  starts with the searched term.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Chain.Cache.BackgroundMigrations
  alias Explorer.Migrator.HeavyDbIndexOperation
  alias Explorer.Migrator.HeavyDbIndexOperation.Helper, as: HeavyDbIndexOperationHelper

  @table_name :smart_contracts
  @index_name "smart_contracts_name_simple_fts_index"
  @operation_type :create

  @query_string """
  CREATE INDEX #{HeavyDbIndexOperationHelper.add_concurrently_flag?()} IF NOT EXISTS "#{@index_name}"
  ON #{@table_name} USING GIN (to_tsvector('simple', name));
  """

  @impl HeavyDbIndexOperation
  def update_cache do
    BackgroundMigrations.set_heavy_indexes_create_smart_contracts_name_simple_fts_index_finished(true)
  end
end
