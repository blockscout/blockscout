# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.Migrations.RemoveLegacyOptimismL1BatchSubmitterConstant do
  use Ecto.Migration

  # The constant could hold the stale Superchain TOML genesis `batcherAddress`, which overrode
  # `SystemConfig.batcherHash()`. The batch submitter override is now read from the env only.
  def up do
    execute("DELETE FROM constants WHERE key = 'optimism_l1_batch_submitter'")
  end

  def down do
    :ok
  end
end
