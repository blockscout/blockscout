# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropSmartContractsTrgmIdx do
  @moduledoc """
  Drops index "smart_contracts_trgm_idx" on the `smart_contracts` table.

  The index is built with the `english` text search configuration and is replaced by
  "smart_contracts_name_simple_fts_index".
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation
  alias Explorer.Migrator.HeavyDbIndexOperation.CreateSmartContractsNameSimpleFtsIndex

  @table_name :smart_contracts
  @index_name "smart_contracts_trgm_idx"
  @operation_type :drop

  @impl HeavyDbIndexOperation
  def dependent_from_migrations do
    [CreateSmartContractsNameSimpleFtsIndex.migration_name()]
  end
end
