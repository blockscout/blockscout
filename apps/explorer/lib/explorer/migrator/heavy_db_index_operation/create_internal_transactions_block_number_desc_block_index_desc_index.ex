# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex do
  @moduledoc """
  Create B-tree index `internal_transactions_block_number_DESC_transaction_index_DESC_index_DESC_index` on `internal_transactions` table for (`block_number` DESC, `transaction_index` DESC, `index` DESC) columns.

  The index is dropped by `Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex`
  once the primary key on the same columns is in place.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.HeavyDbIndexOperation
  alias Explorer.Migrator.HeavyDbIndexOperation.DropInternalTransactionsFromAddressHashIndex

  @table_name :internal_transactions
  @index_name "internal_transactions_block_number_DESC_transaction_index_DESC_index_DESC_index"
  @operation_type :create
  @table_columns ["block_number DESC", "transaction_index DESC", "index DESC"]

  @impl HeavyDbIndexOperation
  def dependent_from_migrations,
    do: [
      DropInternalTransactionsFromAddressHashIndex.migration_name()
    ]
end
