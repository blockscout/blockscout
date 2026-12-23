# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.Migrations.AddErc8167ToProxyType do
  use Ecto.Migration

  def change do
    execute("ALTER TYPE proxy_type ADD VALUE 'erc8167'")
  end
end
