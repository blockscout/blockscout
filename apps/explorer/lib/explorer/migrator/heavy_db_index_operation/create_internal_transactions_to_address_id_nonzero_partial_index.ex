# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsToAddressIdNonzeroPartialIndex do
  @moduledoc """
  Create partial B-tree index `internal_transactions_to_address_id_nonzero_partial_index` on `internal_transactions` table for (`to_address_id`, `block_number` DESC, `transaction_index` DESC, `index` DESC) columns, which doesn't contain zero-value calls.

  It serves the requests of internal transactions by address with `include_zero_value=false`.

  The predicate repeats the conditions of `Explorer.Chain.InternalTransaction.where_is_different_from_parent_transaction/1`
  and `Explorer.Chain.InternalTransaction.include_zero_value/2` one by one. Don't merge them into
  `(type = 'call' AND index > 0 AND value > 0) OR type != 'call'`: it's logically equivalent, but PostgreSQL
  doesn't match it with the query and doesn't use the index.
  """

  use Explorer.Migrator.HeavyDbIndexOperation

  alias Explorer.Migrator.{FillInternalTransactionsAddressIds, HeavyDbIndexOperation}

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    CreateInternalTransactionsToAddressIdPartialIndex,
    DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex
  }

  alias Explorer.Migrator.HeavyDbIndexOperation.Helper, as: HeavyDbIndexOperationHelper

  @table_name :internal_transactions
  @index_name "internal_transactions_to_address_id_nonzero_partial_index"
  @operation_type :create

  # The drop of the redundant index goes first in order to free the disk space
  @impl HeavyDbIndexOperation
  def dependent_from_migrations,
    do: [
      FillInternalTransactionsAddressIds.migration_name(),
      CreateInternalTransactionsToAddressIdPartialIndex.migration_name(),
      DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex.migration_name()
    ]

  @query_string """
  CREATE INDEX #{HeavyDbIndexOperationHelper.add_concurrently_flag?()} IF NOT EXISTS "#{@index_name}"
  ON #{@table_name}(to_address_id ASC, block_number DESC, transaction_index DESC, index DESC)
  WHERE ((type = 'call' AND index > 0) OR type != 'call')
    AND ((type = 'call' AND value > 0) OR type != 'call');
  """
end
