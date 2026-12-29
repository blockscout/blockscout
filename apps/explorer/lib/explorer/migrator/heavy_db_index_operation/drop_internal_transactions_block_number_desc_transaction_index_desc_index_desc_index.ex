# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex do
  @moduledoc """
  Drops index "internal_transactions_block_number_DESC_transaction_index_DESC_index_DESC_index" btree (block_number DESC, transaction_index DESC, index DESC).

  The index duplicates the primary key (`block_number`, `transaction_index`, `index`), which serves the same
  ordering through a backward scan. That's why the index is dropped only after the primary key is updated.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation
  alias Explorer.Migrator.HeavyDbIndexOperation.UpdateInternalTransactionsPrimaryKey

  @table_name :internal_transactions
  @index_name "internal_transactions_block_number_DESC_transaction_index_DESC_index_DESC_index"
  @operation_type :drop

  @impl HeavyDbIndexOperation
  def dependent_from_migrations,
    do: [
      UpdateInternalTransactionsPrimaryKey.migration_name()
    ]
end
