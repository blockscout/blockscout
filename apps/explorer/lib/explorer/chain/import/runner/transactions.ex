# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.Transactions do
  @moduledoc """
  Bulk imports `t:Explorer.Chain.Transaction.t/0`.
  """
  use Utils.CompileTimeEnvHelper, chain_identity: [:explorer, :chain_identity]

  require Ecto.Query

  import Ecto.Query, only: [from: 2]

  alias Ecto.{Multi, Repo}
  alias EthereumJSONRPC.Utility.RangesHelper

  alias Explorer.Chain.{
    Block,
    Hash,
    Import,
    PendingBlockOperation,
    PendingOperationsHelper,
    PendingTransactionOperation,
    Transaction
  }

  alias Explorer.Chain.Import.Runner.{EIP8430Transactions, TokenTransfers}
  alias Explorer.Prometheus.Instrumenter
  alias Explorer.Utility.MissingBlockRange

  @behaviour Import.Runner

  # milliseconds
  @timeout 60_000

  @type imported :: [Hash.Full.t()]

  @impl Import.Runner
  def ecto_schema_module, do: Transaction

  @impl Import.Runner
  def option_key, do: :transactions

  @impl Import.Runner
  def imported_table_row do
    %{
      value_type: "[#{ecto_schema_module()}.t()]",
      value_description: "List of `t:#{ecto_schema_module()}.t/0`s"
    }
  end

  @impl Import.Runner
  def run(multi, changes_list, %{timestamps: timestamps} = options) do
    insert_options =
      options
      |> Map.get(option_key(), %{})
      |> Map.take(~w(on_conflict timeout)a)
      |> Map.put_new(:timeout, @timeout)
      |> Map.put(:timestamps, timestamps)
      |> Map.put(:token_transfer_transaction_hash_set, token_transfer_transaction_hash_set(options))

    # Enforce ShareLocks tables order (see docs: sharelocks.md)
    multi
    |> Multi.run(:recollated_transactions, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn ->
          discard_blocks_for_recollated_transactions(repo, changes_list, insert_options)
        end,
        :block_referencing,
        :transactions,
        :recollated_transactions
      )
    end)
    |> Multi.run(:transactions, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn -> insert(repo, changes_list, insert_options) end,
        :block_referencing,
        :transactions,
        :transactions
      )
    end)
    # This step is after `:transactions`, so the runner locks all rows of `transactions` before the rows of
    # `eip_8430_transactions`.
    |> Multi.run(:clear_eip_8430_receipt_values, fn repo, %{recollated_transactions: recollated_transactions} ->
      Instrumenter.block_import_stage_runner(
        fn -> clear_eip_8430_receipt_values(repo, recollated_transactions.transaction_hashes, insert_options) end,
        :block_referencing,
        :transactions,
        :clear_eip_8430_receipt_values
      )
    end)
    |> Multi.run(:new_pending_operations, fn repo, %{transactions: transactions} ->
      Instrumenter.block_import_stage_runner(
        fn ->
          new_pending_operations(repo, transactions, insert_options)
        end,
        :block_referencing,
        :transactions,
        :new_pending_operations
      )
    end)
  end

  @impl Import.Runner
  def timeout, do: @timeout

  defp token_transfer_transaction_hash_set(options) do
    token_transfers_params = options[TokenTransfers.option_key()][:params] || []

    token_transfers_params
    |> Enum.flat_map(fn %{transaction_hash: transaction_hash} ->
      case Hash.Full.cast(transaction_hash) do
        {:ok, hash} -> [hash]
        _ -> []
      end
    end)
    |> MapSet.new()
  end

  @spec insert(Repo.t(), [map()], %{
          optional(:on_conflict) => Import.Runner.on_conflict(),
          required(:timeout) => timeout,
          required(:timestamps) => Import.timestamps(),
          required(:token_transfer_transaction_hash_set) => MapSet.t()
        }) :: {:ok, [Hash.t()]}
  defp insert(
         repo,
         changes_list,
         %{
           timeout: timeout,
           timestamps: timestamps,
           token_transfer_transaction_hash_set: token_transfer_transaction_hash_set
         } = options
       )
       when is_list(changes_list) do
    on_conflict = Map.get_lazy(options, :on_conflict, &default_on_conflict/0)

    # Enforce Transaction ShareLocks order (see docs: sharelocks.md)
    ordered_changes_list =
      changes_list
      |> put_has_token_transfers(token_transfer_transaction_hash_set)
      |> Enum.sort_by(&{&1.hash, Map.get(&1, :index)})
      |> Enum.uniq_by(& &1.hash)

    Import.insert_changes_list(
      repo,
      ordered_changes_list,
      conflict_target: :hash,
      on_conflict: on_conflict,
      for: Transaction,
      returning: true,
      timeout: timeout,
      timestamps: timestamps
    )
  end

  defp new_pending_operations(repo, inserted_transactions, %{timeout: timeout, timestamps: timestamps}) do
    traceable_consensus_transactions =
      inserted_transactions
      |> RangesHelper.filter_by_height_range(&RangesHelper.traceable_block_number?(&1.block_number))
      |> Transaction.filter_non_traceable_transactions()

    traceable_consensus_block_numbers = Enum.map(traceable_consensus_transactions, & &1.block_number) |> Enum.uniq()
    block_numbers_with_priorities = MissingBlockRange.find_priority_by_numbers(traceable_consensus_block_numbers)

    case PendingOperationsHelper.pending_operations_type() do
      "transactions" ->
        sorted_pending_ops =
          traceable_consensus_transactions
          |> Enum.reject(&is_nil(&1.block_number))
          |> Enum.map(&%{transaction_hash: &1.hash, priority: Map.get(block_numbers_with_priorities, &1.block_number)})
          |> Enum.sort()

        Import.insert_changes_list(
          repo,
          sorted_pending_ops,
          conflict_target: :transaction_hash,
          on_conflict: :nothing,
          for: PendingTransactionOperation,
          returning: true,
          timeout: timeout,
          timestamps: timestamps
        )

      "blocks" ->
        sorted_pending_ops =
          traceable_consensus_transactions
          |> Enum.reject(&is_nil(&1.block_number))
          |> Enum.map(
            &%{
              block_hash: &1.block_hash,
              block_number: &1.block_number,
              priority: Map.get(block_numbers_with_priorities, &1.block_number)
            }
          )
          |> Enum.sort()

        Import.insert_changes_list(
          repo,
          sorted_pending_ops,
          conflict_target: :block_hash,
          on_conflict: :nothing,
          for: PendingBlockOperation,
          returning: true,
          timeout: timeout,
          timestamps: timestamps
        )
    end
  end

  defp put_has_token_transfers(changes_list, token_transfer_transaction_hash_set) do
    Enum.map(changes_list, fn change ->
      Map.put(
        change,
        :has_token_transfers,
        MapSet.member?(token_transfer_transaction_hash_set, change.hash)
      )
    end)
  end

  # todo: avoid code duplication
  case @chain_identity do
    {:suave, nil} ->
      defp default_on_conflict do
        from(
          transaction in Transaction,
          update: [
            set: [
              block_hash: fragment("EXCLUDED.block_hash"),
              old_block_hash: transaction.block_hash,
              block_number: fragment("EXCLUDED.block_number"),
              block_consensus: fragment("EXCLUDED.block_consensus"),
              block_timestamp: fragment("EXCLUDED.block_timestamp"),
              created_contract_address_hash: fragment("EXCLUDED.created_contract_address_hash"),
              created_contract_code_indexed_at: fragment("EXCLUDED.created_contract_code_indexed_at"),
              cumulative_gas_used: fragment("EXCLUDED.cumulative_gas_used"),
              error: fragment("EXCLUDED.error"),
              from_address_hash: fragment("EXCLUDED.from_address_hash"),
              gas: fragment("EXCLUDED.gas"),
              gas_price: fragment("EXCLUDED.gas_price"),
              gas_used: fragment("EXCLUDED.gas_used"),
              index: fragment("EXCLUDED.index"),
              input: fragment("EXCLUDED.input"),
              nonce: fragment("EXCLUDED.nonce"),
              r: fragment("EXCLUDED.r"),
              s: fragment("EXCLUDED.s"),
              status: fragment("EXCLUDED.status"),
              to_address_hash: fragment("EXCLUDED.to_address_hash"),
              v: fragment("EXCLUDED.v"),
              value: fragment("EXCLUDED.value"),
              earliest_processing_start: fragment("EXCLUDED.earliest_processing_start"),
              revert_reason: fragment("EXCLUDED.revert_reason"),
              max_priority_fee_per_gas: fragment("EXCLUDED.max_priority_fee_per_gas"),
              max_fee_per_gas: fragment("EXCLUDED.max_fee_per_gas"),
              type: fragment("EXCLUDED.type"),
              execution_node_hash: fragment("EXCLUDED.execution_node_hash"),
              wrapped_type: fragment("EXCLUDED.wrapped_type"),
              wrapped_nonce: fragment("EXCLUDED.wrapped_nonce"),
              wrapped_to_address_hash: fragment("EXCLUDED.wrapped_to_address_hash"),
              wrapped_gas: fragment("EXCLUDED.wrapped_gas"),
              wrapped_gas_price: fragment("EXCLUDED.wrapped_gas_price"),
              wrapped_max_priority_fee_per_gas: fragment("EXCLUDED.wrapped_max_priority_fee_per_gas"),
              wrapped_max_fee_per_gas: fragment("EXCLUDED.wrapped_max_fee_per_gas"),
              wrapped_value: fragment("EXCLUDED.wrapped_value"),
              wrapped_input: fragment("EXCLUDED.wrapped_input"),
              wrapped_v: fragment("EXCLUDED.wrapped_v"),
              wrapped_r: fragment("EXCLUDED.wrapped_r"),
              wrapped_s: fragment("EXCLUDED.wrapped_s"),
              wrapped_hash: fragment("EXCLUDED.wrapped_hash"),
              has_token_transfers: fragment("EXCLUDED.has_token_transfers"),
              # Don't update `hash` as it is part of the primary key and used for the conflict target
              inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", transaction.inserted_at),
              updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", transaction.updated_at)
            ]
          ],
          where:
            fragment(
              "(EXCLUDED.block_hash, EXCLUDED.block_number, EXCLUDED.block_consensus, EXCLUDED.block_timestamp, EXCLUDED.created_contract_address_hash, EXCLUDED.created_contract_code_indexed_at, EXCLUDED.cumulative_gas_used, EXCLUDED.from_address_hash, EXCLUDED.gas, EXCLUDED.gas_price, EXCLUDED.gas_used, EXCLUDED.index, EXCLUDED.input, EXCLUDED.nonce, EXCLUDED.r, EXCLUDED.s, EXCLUDED.status, EXCLUDED.to_address_hash, EXCLUDED.v, EXCLUDED.value, EXCLUDED.earliest_processing_start, EXCLUDED.revert_reason, EXCLUDED.max_priority_fee_per_gas, EXCLUDED.max_fee_per_gas, EXCLUDED.type, EXCLUDED.execution_node_hash, EXCLUDED.wrapped_type, EXCLUDED.wrapped_nonce, EXCLUDED.wrapped_to_address_hash, EXCLUDED.wrapped_gas, EXCLUDED.wrapped_gas_price, EXCLUDED.wrapped_max_priority_fee_per_gas, EXCLUDED.wrapped_max_fee_per_gas, EXCLUDED.wrapped_value, EXCLUDED.wrapped_input, EXCLUDED.wrapped_v, EXCLUDED.wrapped_r, EXCLUDED.wrapped_s, EXCLUDED.wrapped_hash, EXCLUDED.has_token_transfers) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              transaction.block_hash,
              transaction.block_number,
              transaction.block_consensus,
              transaction.block_timestamp,
              transaction.created_contract_address_hash,
              transaction.created_contract_code_indexed_at,
              transaction.cumulative_gas_used,
              transaction.from_address_hash,
              transaction.gas,
              transaction.gas_price,
              transaction.gas_used,
              transaction.index,
              transaction.input,
              transaction.nonce,
              transaction.r,
              transaction.s,
              transaction.status,
              transaction.to_address_hash,
              transaction.v,
              transaction.value,
              transaction.earliest_processing_start,
              transaction.revert_reason,
              transaction.max_priority_fee_per_gas,
              transaction.max_fee_per_gas,
              transaction.type,
              transaction.execution_node_hash,
              transaction.wrapped_type,
              transaction.wrapped_nonce,
              transaction.wrapped_to_address_hash,
              transaction.wrapped_gas,
              transaction.wrapped_gas_price,
              transaction.wrapped_max_priority_fee_per_gas,
              transaction.wrapped_max_fee_per_gas,
              transaction.wrapped_value,
              transaction.wrapped_input,
              transaction.wrapped_v,
              transaction.wrapped_r,
              transaction.wrapped_s,
              transaction.wrapped_hash,
              transaction.has_token_transfers
            )
        )
      end

    {:eden, nil} ->
      defp default_on_conflict do
        from(
          transaction in Transaction,
          update: [
            set: [
              block_hash: fragment("EXCLUDED.block_hash"),
              old_block_hash: transaction.block_hash,
              block_number: fragment("EXCLUDED.block_number"),
              block_consensus: fragment("EXCLUDED.block_consensus"),
              block_timestamp: fragment("EXCLUDED.block_timestamp"),
              created_contract_address_hash: fragment("EXCLUDED.created_contract_address_hash"),
              created_contract_code_indexed_at: fragment("EXCLUDED.created_contract_code_indexed_at"),
              cumulative_gas_used: fragment("EXCLUDED.cumulative_gas_used"),
              error: fragment("EXCLUDED.error"),
              from_address_hash: fragment("EXCLUDED.from_address_hash"),
              gas: fragment("EXCLUDED.gas"),
              gas_price: fragment("EXCLUDED.gas_price"),
              gas_used: fragment("EXCLUDED.gas_used"),
              index: fragment("EXCLUDED.index"),
              input: fragment("EXCLUDED.input"),
              nonce: fragment("EXCLUDED.nonce"),
              r: fragment("EXCLUDED.r"),
              s: fragment("EXCLUDED.s"),
              status: fragment("EXCLUDED.status"),
              to_address_hash: fragment("EXCLUDED.to_address_hash"),
              v: fragment("EXCLUDED.v"),
              value: fragment("EXCLUDED.value"),
              earliest_processing_start: fragment("EXCLUDED.earliest_processing_start"),
              revert_reason: fragment("EXCLUDED.revert_reason"),
              max_priority_fee_per_gas: fragment("EXCLUDED.max_priority_fee_per_gas"),
              max_fee_per_gas: fragment("EXCLUDED.max_fee_per_gas"),
              type: fragment("EXCLUDED.type"),
              fee_payer_address_hash: fragment("EXCLUDED.fee_payer_address_hash"),
              calls: fragment("EXCLUDED.calls"),
              # Don't update `hash` as it is part of the primary key and used for the conflict target
              inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", transaction.inserted_at),
              updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", transaction.updated_at)
            ]
          ],
          where:
            fragment(
              "(EXCLUDED.block_hash, EXCLUDED.block_number, EXCLUDED.block_consensus, EXCLUDED.block_timestamp, EXCLUDED.created_contract_address_hash, EXCLUDED.created_contract_code_indexed_at, EXCLUDED.cumulative_gas_used, EXCLUDED.from_address_hash, EXCLUDED.gas, EXCLUDED.gas_price, EXCLUDED.gas_used, EXCLUDED.index, EXCLUDED.input, EXCLUDED.nonce, EXCLUDED.r, EXCLUDED.s, EXCLUDED.status, EXCLUDED.to_address_hash, EXCLUDED.v, EXCLUDED.value, EXCLUDED.earliest_processing_start, EXCLUDED.revert_reason, EXCLUDED.max_priority_fee_per_gas, EXCLUDED.max_fee_per_gas, EXCLUDED.type, EXCLUDED.fee_payer_address_hash, EXCLUDED.calls) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              transaction.block_hash,
              transaction.block_number,
              transaction.block_consensus,
              transaction.block_timestamp,
              transaction.created_contract_address_hash,
              transaction.created_contract_code_indexed_at,
              transaction.cumulative_gas_used,
              transaction.from_address_hash,
              transaction.gas,
              transaction.gas_price,
              transaction.gas_used,
              transaction.index,
              transaction.input,
              transaction.nonce,
              transaction.r,
              transaction.s,
              transaction.status,
              transaction.to_address_hash,
              transaction.v,
              transaction.value,
              transaction.earliest_processing_start,
              transaction.revert_reason,
              transaction.max_priority_fee_per_gas,
              transaction.max_fee_per_gas,
              transaction.type,
              transaction.fee_payer_address_hash,
              transaction.calls
            )
        )
      end

    {:optimism, nil} ->
      defp default_on_conflict do
        from(
          transaction in Transaction,
          update: [
            set: [
              block_hash: fragment("EXCLUDED.block_hash"),
              old_block_hash: transaction.block_hash,
              block_number: fragment("EXCLUDED.block_number"),
              block_consensus: fragment("EXCLUDED.block_consensus"),
              block_timestamp: fragment("EXCLUDED.block_timestamp"),
              created_contract_address_hash: fragment("EXCLUDED.created_contract_address_hash"),
              created_contract_code_indexed_at: fragment("EXCLUDED.created_contract_code_indexed_at"),
              cumulative_gas_used: fragment("EXCLUDED.cumulative_gas_used"),
              error: fragment("EXCLUDED.error"),
              from_address_hash: fragment("EXCLUDED.from_address_hash"),
              gas: fragment("EXCLUDED.gas"),
              gas_price: fragment("EXCLUDED.gas_price"),
              gas_used: fragment("EXCLUDED.gas_used"),
              index: fragment("EXCLUDED.index"),
              input: fragment("EXCLUDED.input"),
              nonce: fragment("EXCLUDED.nonce"),
              r: fragment("EXCLUDED.r"),
              s: fragment("EXCLUDED.s"),
              status: fragment("EXCLUDED.status"),
              to_address_hash: fragment("EXCLUDED.to_address_hash"),
              v: fragment("EXCLUDED.v"),
              value: fragment("EXCLUDED.value"),
              earliest_processing_start: fragment("EXCLUDED.earliest_processing_start"),
              revert_reason: fragment("EXCLUDED.revert_reason"),
              max_priority_fee_per_gas: fragment("EXCLUDED.max_priority_fee_per_gas"),
              max_fee_per_gas: fragment("EXCLUDED.max_fee_per_gas"),
              type: fragment("EXCLUDED.type"),
              l1_fee: fragment("EXCLUDED.l1_fee"),
              l1_fee_scalar: fragment("EXCLUDED.l1_fee_scalar"),
              l1_gas_price: fragment("EXCLUDED.l1_gas_price"),
              l1_gas_used: fragment("EXCLUDED.l1_gas_used"),
              l1_transaction_origin: fragment("EXCLUDED.l1_transaction_origin"),
              l1_block_number: fragment("EXCLUDED.l1_block_number"),
              operator_fee_scalar: fragment("EXCLUDED.operator_fee_scalar"),
              operator_fee_constant: fragment("EXCLUDED.operator_fee_constant"),
              da_footprint_gas_scalar: fragment("EXCLUDED.da_footprint_gas_scalar"),
              has_token_transfers: fragment("EXCLUDED.has_token_transfers"),
              # Don't update `hash` as it is part of the primary key and used for the conflict target
              inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", transaction.inserted_at),
              updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", transaction.updated_at)
            ]
          ],
          where:
            fragment(
              "(EXCLUDED.block_hash, EXCLUDED.block_number, EXCLUDED.block_consensus, EXCLUDED.block_timestamp, EXCLUDED.created_contract_address_hash, EXCLUDED.created_contract_code_indexed_at, EXCLUDED.cumulative_gas_used, EXCLUDED.from_address_hash, EXCLUDED.gas, EXCLUDED.gas_price, EXCLUDED.gas_used, EXCLUDED.index, EXCLUDED.input, EXCLUDED.nonce, EXCLUDED.r, EXCLUDED.s, EXCLUDED.status, EXCLUDED.to_address_hash, EXCLUDED.v, EXCLUDED.value, EXCLUDED.earliest_processing_start, EXCLUDED.revert_reason, EXCLUDED.max_priority_fee_per_gas, EXCLUDED.max_fee_per_gas, EXCLUDED.type, EXCLUDED.l1_fee, EXCLUDED.l1_fee_scalar, EXCLUDED.l1_gas_price, EXCLUDED.l1_gas_used, EXCLUDED.l1_transaction_origin, EXCLUDED.l1_block_number, EXCLUDED.operator_fee_scalar, EXCLUDED.operator_fee_constant, EXCLUDED.da_footprint_gas_scalar, EXCLUDED.has_token_transfers) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              transaction.block_hash,
              transaction.block_number,
              transaction.block_consensus,
              transaction.block_timestamp,
              transaction.created_contract_address_hash,
              transaction.created_contract_code_indexed_at,
              transaction.cumulative_gas_used,
              transaction.from_address_hash,
              transaction.gas,
              transaction.gas_price,
              transaction.gas_used,
              transaction.index,
              transaction.input,
              transaction.nonce,
              transaction.r,
              transaction.s,
              transaction.status,
              transaction.to_address_hash,
              transaction.v,
              transaction.value,
              transaction.earliest_processing_start,
              transaction.revert_reason,
              transaction.max_priority_fee_per_gas,
              transaction.max_fee_per_gas,
              transaction.type,
              transaction.l1_fee,
              transaction.l1_fee_scalar,
              transaction.l1_gas_price,
              transaction.l1_gas_used,
              transaction.l1_transaction_origin,
              transaction.l1_block_number,
              transaction.operator_fee_scalar,
              transaction.operator_fee_constant,
              transaction.da_footprint_gas_scalar,
              transaction.has_token_transfers
            )
        )
      end

    {:arbitrum, nil} ->
      defp default_on_conflict do
        from(
          transaction in Transaction,
          update: [
            set: [
              block_hash: fragment("EXCLUDED.block_hash"),
              old_block_hash: transaction.block_hash,
              block_number: fragment("EXCLUDED.block_number"),
              block_consensus: fragment("EXCLUDED.block_consensus"),
              block_timestamp: fragment("EXCLUDED.block_timestamp"),
              created_contract_address_hash: fragment("EXCLUDED.created_contract_address_hash"),
              created_contract_code_indexed_at: fragment("EXCLUDED.created_contract_code_indexed_at"),
              cumulative_gas_used: fragment("EXCLUDED.cumulative_gas_used"),
              error: fragment("EXCLUDED.error"),
              from_address_hash: fragment("EXCLUDED.from_address_hash"),
              gas: fragment("EXCLUDED.gas"),
              gas_price: fragment("EXCLUDED.gas_price"),
              gas_used: fragment("EXCLUDED.gas_used"),
              index: fragment("EXCLUDED.index"),
              input: fragment("EXCLUDED.input"),
              nonce: fragment("EXCLUDED.nonce"),
              r: fragment("EXCLUDED.r"),
              s: fragment("EXCLUDED.s"),
              status: fragment("EXCLUDED.status"),
              to_address_hash: fragment("EXCLUDED.to_address_hash"),
              v: fragment("EXCLUDED.v"),
              value: fragment("EXCLUDED.value"),
              earliest_processing_start: fragment("EXCLUDED.earliest_processing_start"),
              revert_reason: fragment("EXCLUDED.revert_reason"),
              max_priority_fee_per_gas: fragment("EXCLUDED.max_priority_fee_per_gas"),
              max_fee_per_gas: fragment("EXCLUDED.max_fee_per_gas"),
              type: fragment("EXCLUDED.type"),
              gas_used_for_l1: fragment("EXCLUDED.gas_used_for_l1"),
              has_token_transfers: fragment("EXCLUDED.has_token_transfers"),
              # Don't update `hash` as it is part of the primary key and used for the conflict target
              inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", transaction.inserted_at),
              updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", transaction.updated_at)
            ]
          ],
          where:
            fragment(
              "(EXCLUDED.block_hash, EXCLUDED.block_number, EXCLUDED.block_consensus, EXCLUDED.block_timestamp, EXCLUDED.created_contract_address_hash, EXCLUDED.created_contract_code_indexed_at, EXCLUDED.cumulative_gas_used, EXCLUDED.from_address_hash, EXCLUDED.gas, EXCLUDED.gas_price, EXCLUDED.gas_used, EXCLUDED.index, EXCLUDED.input, EXCLUDED.nonce, EXCLUDED.r, EXCLUDED.s, EXCLUDED.status, EXCLUDED.to_address_hash, EXCLUDED.v, EXCLUDED.value, EXCLUDED.earliest_processing_start, EXCLUDED.revert_reason, EXCLUDED.max_priority_fee_per_gas, EXCLUDED.max_fee_per_gas, EXCLUDED.type, EXCLUDED.gas_used_for_l1, EXCLUDED.has_token_transfers) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              transaction.block_hash,
              transaction.block_number,
              transaction.block_consensus,
              transaction.block_timestamp,
              transaction.created_contract_address_hash,
              transaction.created_contract_code_indexed_at,
              transaction.cumulative_gas_used,
              transaction.from_address_hash,
              transaction.gas,
              transaction.gas_price,
              transaction.gas_used,
              transaction.index,
              transaction.input,
              transaction.nonce,
              transaction.r,
              transaction.s,
              transaction.status,
              transaction.to_address_hash,
              transaction.v,
              transaction.value,
              transaction.earliest_processing_start,
              transaction.revert_reason,
              transaction.max_priority_fee_per_gas,
              transaction.max_fee_per_gas,
              transaction.type,
              transaction.gas_used_for_l1,
              transaction.has_token_transfers
            )
        )
      end

    {:scroll, nil} ->
      defp default_on_conflict do
        from(
          transaction in Transaction,
          update: [
            set: [
              block_hash: fragment("EXCLUDED.block_hash"),
              old_block_hash: transaction.block_hash,
              block_number: fragment("EXCLUDED.block_number"),
              block_consensus: fragment("EXCLUDED.block_consensus"),
              block_timestamp: fragment("EXCLUDED.block_timestamp"),
              created_contract_address_hash: fragment("EXCLUDED.created_contract_address_hash"),
              created_contract_code_indexed_at: fragment("EXCLUDED.created_contract_code_indexed_at"),
              cumulative_gas_used: fragment("EXCLUDED.cumulative_gas_used"),
              error: fragment("EXCLUDED.error"),
              from_address_hash: fragment("EXCLUDED.from_address_hash"),
              gas: fragment("EXCLUDED.gas"),
              gas_price: fragment("EXCLUDED.gas_price"),
              gas_used: fragment("EXCLUDED.gas_used"),
              index: fragment("EXCLUDED.index"),
              input: fragment("EXCLUDED.input"),
              nonce: fragment("EXCLUDED.nonce"),
              r: fragment("EXCLUDED.r"),
              s: fragment("EXCLUDED.s"),
              status: fragment("EXCLUDED.status"),
              to_address_hash: fragment("EXCLUDED.to_address_hash"),
              v: fragment("EXCLUDED.v"),
              value: fragment("EXCLUDED.value"),
              earliest_processing_start: fragment("EXCLUDED.earliest_processing_start"),
              revert_reason: fragment("EXCLUDED.revert_reason"),
              max_priority_fee_per_gas: fragment("EXCLUDED.max_priority_fee_per_gas"),
              max_fee_per_gas: fragment("EXCLUDED.max_fee_per_gas"),
              type: fragment("EXCLUDED.type"),
              l1_fee: fragment("EXCLUDED.l1_fee"),
              queue_index: fragment("EXCLUDED.queue_index"),
              has_token_transfers: fragment("EXCLUDED.has_token_transfers"),
              # Don't update `hash` as it is part of the primary key and used for the conflict target
              inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", transaction.inserted_at),
              updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", transaction.updated_at)
            ]
          ],
          where:
            fragment(
              "(EXCLUDED.block_hash, EXCLUDED.block_number, EXCLUDED.block_consensus, EXCLUDED.block_timestamp, EXCLUDED.created_contract_address_hash, EXCLUDED.created_contract_code_indexed_at, EXCLUDED.cumulative_gas_used, EXCLUDED.from_address_hash, EXCLUDED.gas, EXCLUDED.gas_price, EXCLUDED.gas_used, EXCLUDED.index, EXCLUDED.input, EXCLUDED.nonce, EXCLUDED.r, EXCLUDED.s, EXCLUDED.status, EXCLUDED.to_address_hash, EXCLUDED.v, EXCLUDED.value, EXCLUDED.earliest_processing_start, EXCLUDED.revert_reason, EXCLUDED.max_priority_fee_per_gas, EXCLUDED.max_fee_per_gas, EXCLUDED.type, EXCLUDED.l1_fee, EXCLUDED.queue_index, EXCLUDED.has_token_transfers) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              transaction.block_hash,
              transaction.block_number,
              transaction.block_consensus,
              transaction.block_timestamp,
              transaction.created_contract_address_hash,
              transaction.created_contract_code_indexed_at,
              transaction.cumulative_gas_used,
              transaction.from_address_hash,
              transaction.gas,
              transaction.gas_price,
              transaction.gas_used,
              transaction.index,
              transaction.input,
              transaction.nonce,
              transaction.r,
              transaction.s,
              transaction.status,
              transaction.to_address_hash,
              transaction.v,
              transaction.value,
              transaction.earliest_processing_start,
              transaction.revert_reason,
              transaction.max_priority_fee_per_gas,
              transaction.max_fee_per_gas,
              transaction.type,
              transaction.l1_fee,
              transaction.queue_index,
              transaction.has_token_transfers
            )
        )
      end

    {:optimism, :celo} ->
      defp default_on_conflict do
        from(
          transaction in Transaction,
          update: [
            set: [
              block_hash: fragment("EXCLUDED.block_hash"),
              old_block_hash: transaction.block_hash,
              block_number: fragment("EXCLUDED.block_number"),
              block_consensus: fragment("EXCLUDED.block_consensus"),
              block_timestamp: fragment("EXCLUDED.block_timestamp"),
              created_contract_address_hash: fragment("EXCLUDED.created_contract_address_hash"),
              created_contract_code_indexed_at: fragment("EXCLUDED.created_contract_code_indexed_at"),
              cumulative_gas_used: fragment("EXCLUDED.cumulative_gas_used"),
              error: fragment("EXCLUDED.error"),
              from_address_hash: fragment("EXCLUDED.from_address_hash"),
              gas: fragment("EXCLUDED.gas"),
              gas_price: fragment("EXCLUDED.gas_price"),
              gas_used: fragment("EXCLUDED.gas_used"),
              index: fragment("EXCLUDED.index"),
              input: fragment("EXCLUDED.input"),
              nonce: fragment("EXCLUDED.nonce"),
              r: fragment("EXCLUDED.r"),
              s: fragment("EXCLUDED.s"),
              status: fragment("EXCLUDED.status"),
              to_address_hash: fragment("EXCLUDED.to_address_hash"),
              v: fragment("EXCLUDED.v"),
              value: fragment("EXCLUDED.value"),
              earliest_processing_start: fragment("EXCLUDED.earliest_processing_start"),
              revert_reason: fragment("EXCLUDED.revert_reason"),
              max_priority_fee_per_gas: fragment("EXCLUDED.max_priority_fee_per_gas"),
              max_fee_per_gas: fragment("EXCLUDED.max_fee_per_gas"),
              type: fragment("EXCLUDED.type"),
              l1_fee: fragment("EXCLUDED.l1_fee"),
              l1_fee_scalar: fragment("EXCLUDED.l1_fee_scalar"),
              l1_gas_price: fragment("EXCLUDED.l1_gas_price"),
              l1_gas_used: fragment("EXCLUDED.l1_gas_used"),
              l1_transaction_origin: fragment("EXCLUDED.l1_transaction_origin"),
              l1_block_number: fragment("EXCLUDED.l1_block_number"),
              has_token_transfers: fragment("EXCLUDED.has_token_transfers"),
              # Don't update `hash` as it is part of the primary key and used for the conflict target
              inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", transaction.inserted_at),
              updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", transaction.updated_at),
              # Celo custom fields
              gas_token_contract_address_hash: fragment("EXCLUDED.gas_token_contract_address_hash"),
              gas_fee_recipient_address_hash: fragment("EXCLUDED.gas_fee_recipient_address_hash"),
              gateway_fee: fragment("EXCLUDED.gateway_fee")
            ]
          ],
          where:
            fragment(
              "(EXCLUDED.block_hash, EXCLUDED.block_number, EXCLUDED.block_consensus, EXCLUDED.block_timestamp, EXCLUDED.created_contract_address_hash, EXCLUDED.created_contract_code_indexed_at, EXCLUDED.cumulative_gas_used, EXCLUDED.from_address_hash, EXCLUDED.gas, EXCLUDED.gas_price, EXCLUDED.gas_used, EXCLUDED.index, EXCLUDED.input, EXCLUDED.nonce, EXCLUDED.r, EXCLUDED.s, EXCLUDED.status, EXCLUDED.to_address_hash, EXCLUDED.v, EXCLUDED.value, EXCLUDED.earliest_processing_start, EXCLUDED.revert_reason, EXCLUDED.max_priority_fee_per_gas, EXCLUDED.max_fee_per_gas, EXCLUDED.type, EXCLUDED.l1_fee, EXCLUDED.l1_fee_scalar, EXCLUDED.l1_gas_price, EXCLUDED.l1_gas_used, EXCLUDED.l1_transaction_origin, EXCLUDED.l1_block_number, EXCLUDED.gas_token_contract_address_hash, EXCLUDED.gas_fee_recipient_address_hash, EXCLUDED.gateway_fee, EXCLUDED.has_token_transfers) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              transaction.block_hash,
              transaction.block_number,
              transaction.block_consensus,
              transaction.block_timestamp,
              transaction.created_contract_address_hash,
              transaction.created_contract_code_indexed_at,
              transaction.cumulative_gas_used,
              transaction.from_address_hash,
              transaction.gas,
              transaction.gas_price,
              transaction.gas_used,
              transaction.index,
              transaction.input,
              transaction.nonce,
              transaction.r,
              transaction.s,
              transaction.status,
              transaction.to_address_hash,
              transaction.v,
              transaction.value,
              transaction.earliest_processing_start,
              transaction.revert_reason,
              transaction.max_priority_fee_per_gas,
              transaction.max_fee_per_gas,
              transaction.type,
              transaction.l1_fee,
              transaction.l1_fee_scalar,
              transaction.l1_gas_price,
              transaction.l1_gas_used,
              transaction.l1_transaction_origin,
              transaction.l1_block_number,
              transaction.gas_token_contract_address_hash,
              transaction.gas_fee_recipient_address_hash,
              transaction.gateway_fee,
              transaction.has_token_transfers
            )
        )
      end

    _ ->
      defp default_on_conflict do
        from(
          transaction in Transaction,
          update: [
            set: [
              block_hash: fragment("EXCLUDED.block_hash"),
              old_block_hash: transaction.block_hash,
              block_number: fragment("EXCLUDED.block_number"),
              block_consensus: fragment("EXCLUDED.block_consensus"),
              block_timestamp: fragment("EXCLUDED.block_timestamp"),
              created_contract_address_hash: fragment("EXCLUDED.created_contract_address_hash"),
              created_contract_code_indexed_at: fragment("EXCLUDED.created_contract_code_indexed_at"),
              cumulative_gas_used: fragment("EXCLUDED.cumulative_gas_used"),
              error: fragment("EXCLUDED.error"),
              from_address_hash: fragment("EXCLUDED.from_address_hash"),
              gas: fragment("EXCLUDED.gas"),
              gas_price: fragment("EXCLUDED.gas_price"),
              gas_used: fragment("EXCLUDED.gas_used"),
              index: fragment("EXCLUDED.index"),
              input: fragment("EXCLUDED.input"),
              nonce: fragment("EXCLUDED.nonce"),
              r: fragment("EXCLUDED.r"),
              s: fragment("EXCLUDED.s"),
              status: fragment("EXCLUDED.status"),
              to_address_hash: fragment("EXCLUDED.to_address_hash"),
              v: fragment("EXCLUDED.v"),
              value: fragment("EXCLUDED.value"),
              earliest_processing_start: fragment("EXCLUDED.earliest_processing_start"),
              revert_reason: fragment("EXCLUDED.revert_reason"),
              max_priority_fee_per_gas: fragment("EXCLUDED.max_priority_fee_per_gas"),
              max_fee_per_gas: fragment("EXCLUDED.max_fee_per_gas"),
              type: fragment("EXCLUDED.type"),
              has_token_transfers: fragment("EXCLUDED.has_token_transfers"),
              # Don't update `hash` as it is part of the primary key and used for the conflict target
              inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", transaction.inserted_at),
              updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", transaction.updated_at)
            ]
          ],
          where:
            fragment(
              "(EXCLUDED.block_hash, EXCLUDED.block_number, EXCLUDED.block_consensus, EXCLUDED.block_timestamp, EXCLUDED.created_contract_address_hash, EXCLUDED.created_contract_code_indexed_at, EXCLUDED.cumulative_gas_used, EXCLUDED.from_address_hash, EXCLUDED.gas, EXCLUDED.gas_price, EXCLUDED.gas_used, EXCLUDED.index, EXCLUDED.input, EXCLUDED.nonce, EXCLUDED.r, EXCLUDED.s, EXCLUDED.status, EXCLUDED.to_address_hash, EXCLUDED.v, EXCLUDED.value, EXCLUDED.earliest_processing_start, EXCLUDED.revert_reason, EXCLUDED.max_priority_fee_per_gas, EXCLUDED.max_fee_per_gas, EXCLUDED.type, EXCLUDED.has_token_transfers) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              transaction.block_hash,
              transaction.block_number,
              transaction.block_consensus,
              transaction.block_timestamp,
              transaction.created_contract_address_hash,
              transaction.created_contract_code_indexed_at,
              transaction.cumulative_gas_used,
              transaction.from_address_hash,
              transaction.gas,
              transaction.gas_price,
              transaction.gas_used,
              transaction.index,
              transaction.input,
              transaction.nonce,
              transaction.r,
              transaction.s,
              transaction.status,
              transaction.to_address_hash,
              transaction.v,
              transaction.value,
              transaction.earliest_processing_start,
              transaction.revert_reason,
              transaction.max_priority_fee_per_gas,
              transaction.max_fee_per_gas,
              transaction.type,
              transaction.has_token_transfers
            )
        )
      end
  end

  defp discard_blocks_for_recollated_transactions(repo, changes_list, %{
         timeout: timeout,
         timestamps: %{updated_at: updated_at}
       })
       when is_list(changes_list) do
    {transactions_hashes, transactions_block_hashes} =
      changes_list
      |> Enum.filter(&Map.has_key?(&1, :block_hash))
      |> Enum.map(fn %{hash: hash, block_hash: block_hash} ->
        {:ok, hash_bytes} = Hash.Full.dump(hash)
        {:ok, block_hash_bytes} = Hash.Full.dump(block_hash)
        {hash_bytes, block_hash_bytes}
      end)
      |> Enum.unzip()

    blocks_with_recollated_transactions =
      from(
        transaction in Transaction,
        join:
          new_transaction in fragment(
            "(SELECT unnest(?::bytea[]) as hash, unnest(?::bytea[]) as block_hash)",
            ^transactions_hashes,
            ^transactions_block_hashes
          ),
        on: transaction.hash == new_transaction.hash,
        where: transaction.block_hash != new_transaction.block_hash,
        select: %{hash: transaction.hash, block_hash: transaction.block_hash}
      )

    block_hashes =
      blocks_with_recollated_transactions
      |> repo.all()
      |> Enum.map(fn %{block_hash: block_hash} -> block_hash end)
      |> Enum.uniq()

    if Enum.empty?(block_hashes) do
      {:ok, %{block_numbers: [], transaction_hashes: []}}
    else
      query =
        from(
          block in Block,
          where: block.hash in ^block_hashes,
          # Enforce Block ShareLocks order (see docs: sharelocks.md)
          order_by: [asc: block.hash],
          lock: "FOR NO KEY UPDATE"
        )

      transactions_query =
        from(
          transaction in Transaction,
          where: transaction.block_hash in ^block_hashes,
          # Enforce Transaction ShareLocks order (see docs: sharelocks.md)
          order_by: [asc: :hash],
          lock: "FOR NO KEY UPDATE"
        )

      transactions_replacements = [
        block_hash: nil,
        block_number: nil,
        gas_used: nil,
        cumulative_gas_used: nil,
        index: nil,
        status: nil,
        error: nil,
        updated_at: updated_at
      ]

      try do
        {_, result} =
          repo.update_all(
            from(b in Block, join: s in subquery(query), on: b.hash == s.hash, select: b.number),
            [set: [refetch_needed: true, updated_at: updated_at]],
            timeout: timeout
          )

        {_, transaction_hashes} =
          repo.update_all(
            from(t in Transaction, join: s in subquery(transactions_query), on: t.hash == s.hash, select: t.hash),
            [set: transactions_replacements],
            timeout: timeout
          )

        PendingOperationsHelper.delete_related_transaction_operations(transaction_hashes)

        MissingBlockRange.add_ranges_by_block_numbers(result)

        {:ok, %{block_numbers: result, transaction_hashes: transaction_hashes}}
      rescue
        postgrex_error in Postgrex.Error ->
          {:error, %{exception: postgrex_error, block_hashes: block_hashes}}
      end
    end
  end

  # Sets the receipt values of the EIP-8430 transactions of the discarded blocks to `NULL`. These values
  # belong to the discarded block.
  defp clear_eip_8430_receipt_values(repo, transaction_hashes, %{
         timeout: timeout,
         timestamps: %{updated_at: updated_at}
       }) do
    {count, nil} =
      EIP8430Transactions.clear_receipt_values(repo, transaction_hashes, %{timeout: timeout, updated_at: updated_at})

    {:ok, count}
  rescue
    postgrex_error in Postgrex.Error ->
      {:error, %{exception: postgrex_error, transaction_hashes: transaction_hashes}}
  end
end
