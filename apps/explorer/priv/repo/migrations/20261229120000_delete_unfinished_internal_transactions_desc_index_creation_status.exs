# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.Migrations.DeleteUnfinishedInternalTransactionsDescIndexCreationStatus do
  use Ecto.Migration

  # The background migration creating the index is removed from the application. If it was interrupted, nothing would
  # ever complete it, and its "started" status would block all the other heavy operations on `internal_transactions`.
  def change do
    execute(
      """
      DELETE FROM migrations_status
      WHERE migration_name = 'heavy_indexes_create_internal_transactions_block_number_desc_transaction_index_desc_index_desc_index'
        AND status != 'completed'
      """,
      ""
    )
  end
end
