# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Stage.BlockTransactionReferencing do
  @moduledoc """
  Imports any data that is related to blocks and transactions.
  """

  alias Explorer.Chain.Import.{Runner, Stage}

  @behaviour Stage

  # Keep `Runner.EIP8430Transactions` after each runner that changes rows of `transactions`.
  # `Runner.FheOperations` is such a runner. `Runner.Blocks` and `Runner.Transactions` lock all
  # their rows of `transactions` first and the rows of `eip_8430_transactions` second when a
  # reorg clears the receipt values. With the opposite order here, two concurrent imports can
  # deadlock.
  @runners [
    Runner.TokenTransfers,
    Runner.Transaction.Forks,
    Runner.Block.Rewards,
    Runner.Block.SecondDegreeRelations,
    Runner.Withdrawals,
    Runner.SignedAuthorizations,
    Runner.FheOperations,
    Runner.EIP8430Transactions
  ]

  @impl Stage
  def runners, do: @runners

  @impl Stage
  def all_runners, do: runners()

  @impl Stage
  def multis(runner_to_changes_list, options) do
    {final_multi, final_remaining_runner_to_changes_list} =
      Stage.single_multi(runners(), runner_to_changes_list, options)

    {[final_multi], final_remaining_runner_to_changes_list}
  end
end
