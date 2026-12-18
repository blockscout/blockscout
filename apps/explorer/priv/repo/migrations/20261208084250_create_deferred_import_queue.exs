# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.Migrations.CreateDeferredImportQueue do
  use Ecto.Migration

  # `kind` is a plain string, so a new kind of deferred data doesn't need a migration
  def change do
    create table(:deferred_import_queue, primary_key: false) do
      add(:block_number, :bigint, primary_key: true)
      add(:kind, :string, primary_key: true, null: false)

      timestamps(null: false, type: :utc_datetime_usec)
    end
  end
end
