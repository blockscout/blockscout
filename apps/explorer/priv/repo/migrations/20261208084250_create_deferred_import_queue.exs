# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.Migrations.CreateDeferredImportQueue do
  use Ecto.Migration

  def change do
    execute(
      "CREATE TYPE deferred_import_queue_kind AS ENUM ('logs', 'zilliqa_zrc2_tokens')",
      "DROP TYPE deferred_import_queue_kind"
    )

    create table(:deferred_import_queue, primary_key: false) do
      add(:block_number, :bigint, primary_key: true)
      add(:kind, :deferred_import_queue_kind, primary_key: true, null: false)

      timestamps(null: false, type: :utc_datetime_usec)
    end
  end
end
