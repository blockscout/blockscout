# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex do
  @moduledoc """
  Drops index "internal_transactions_block_number_DESC_transaction_index_DESC_index_DESC_index" btree (block_number DESC, transaction_index DESC, index DESC).

  The index duplicates the primary key (`block_number`, `transaction_index`, `index`), which serves the same
  ordering through a backward scan. That's why the index is dropped only after the primary key is updated.

  It also waits for the migration creating the index: otherwise the index could be created after the drop is
  completed, and nothing would remove it.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    CreateInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex,
    UpdateInternalTransactionsPrimaryKey
  }

  @table_name :internal_transactions
  @index_name "internal_transactions_block_number_DESC_transaction_index_DESC_index_DESC_index"
  @operation_type :drop

  @impl HeavyDbIndexOperation
  def dependent_from_migrations,
    do: [
      CreateInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex.migration_name(),
      UpdateInternalTransactionsPrimaryKey.migration_name()
    ]
end
