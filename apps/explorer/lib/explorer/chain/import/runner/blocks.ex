# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.Blocks do
  @moduledoc """
  Bulk imports `t:Explorer.Chain.Block.t/0`.
  """

  require Ecto.Query

  import Ecto.Query
  import Explorer.Chain.Import.Runner.Helper, only: [chain_identity_dependent_import: 3]
  import Explorer.QueryHelper, only: [select_ctid: 1, join_on_ctid: 2]

  alias Ecto.{Changeset, Multi, Repo}

  alias EthereumJSONRPC.Utility.RangesHelper

  alias Explorer.Chain.{
    Address,
    Block,
    BlockNumberHelper,
    DenormalizationHelper,
    Hash,
    Import,
    Log,
    PendingOperationsHelper,
    SmartContract,
    Token,
    Token.Instance,
    TokenTransfer,
    TokenTransfer.PoisoningAttack,
    Transaction
  }

  alias Explorer.Chain.Block.Reward
  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.Chain.Cache.Counters.{AddressCounters, AddressCountersConsolidator, TokenCounters}
  alias Explorer.Chain.Cache.Counters.TokenCountersConsolidator
  alias Explorer.Chain.Import.Runner
  alias Explorer.Chain.Import.Runner.Address.CurrentTokenBalances
  alias Explorer.Chain.Import.Runner.{Addresses, TokenInstances, Tokens}
  alias Explorer.Chain.InternalTransaction.DeleteQueue, as: InternalTransactionDeleteQueue
  alias Explorer.Chain.Token.Erc404
  alias Explorer.Chain.Zilliqa.Zrc2.TokenTransfer, as: Zrc2TokenTransfer
  alias Explorer.Prometheus.Instrumenter
  alias Explorer.Repo, as: ExplorerRepo
  alias Explorer.Utility.{CountersRefetchBlock, MissingBlockRange}

  alias Explorer.Chain.Celo.AggregatedElectionReward, as: CeloAggregatedElectionReward
  alias Explorer.Chain.Celo.ElectionReward, as: CeloElectionReward
  alias Explorer.Chain.Celo.Epoch, as: CeloEpoch
  alias Explorer.Chain.Celo.EpochReward, as: CeloEpochReward
  alias Explorer.Utility.LogHelper

  @behaviour Runner

  # milliseconds
  @timeout 60_000

  @type imported :: [Block.t()]

  @impl Runner
  def ecto_schema_module, do: Block

  @impl Runner
  def option_key, do: :blocks

  @impl Runner
  def imported_table_row do
    %{
      value_type: "[#{ecto_schema_module()}.t()]",
      value_description: "List of `t:#{ecto_schema_module()}.t/0`s"
    }
  end

  @impl Runner
  def run(multi, changes_list, %{timestamps: timestamps} = options) do
    insert_options =
      options
      |> Map.get(option_key(), %{})
      |> Map.take(~w(on_conflict timeout)a)
      |> Map.put_new(:timeout, @timeout)
      |> Map.put(:timestamps, timestamps)

    hashes = Enum.map(changes_list, & &1.hash)

    # Enforce ShareLocks tables order (see docs: sharelocks.md)
    run_func = fn repo ->
      {:ok, %{nonconsensus_blocks: nonconsensus_items} = consensus_result} =
        lose_consensus(repo, changes_list, insert_options)

      {:ok,
       %{
         consensus_result
         | nonconsensus_blocks:
             RangesHelper.filter_by_height_range(nonconsensus_items, fn {number, _hash} ->
               RangesHelper.traceable_block_number?(number)
             end)
       }}
    end

    multi
    |> Multi.run(:blocks_consensus, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn -> run_func.(repo) end,
        :address_referencing,
        :blocks,
        :lose_consensus
      )
    end)
    # The beacon deposit fetcher is notified by `Explorer.Chain.Import.all/1`
    # from `:blocks_consensus` once the transaction has committed, see
    # `notify_beacon_deposit_fetcher/1`.
    |> Multi.run(:lose_consensus, fn _repo, %{blocks_consensus: %{nonconsensus_blocks: nonconsensus_blocks}} ->
      {:ok, nonconsensus_blocks}
    end)
    |> Multi.run(:counters_refetched_block_numbers, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn ->
          # Note, needs to be executed before `blocks` which resets `refetch_needed`
          counters_refetched_block_numbers(repo, changes_list, insert_options)
        end,
        :address_referencing,
        :blocks,
        :counters_refetched_block_numbers
      )
    end)
    |> Multi.run(:blocks, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn ->
          # Note, needs to be executed after `lose_consensus` for lock acquisition
          insert(repo, changes_list, insert_options)
        end,
        :address_referencing,
        :blocks,
        :blocks
      )
    end)
    |> Multi.run(:uncle_fetched_block_second_degree_relations, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn ->
          update_block_second_degree_relations(repo, hashes, %{
            timeout:
              options[Runner.Block.SecondDegreeRelations.option_key()][:timeout] ||
                Runner.Block.SecondDegreeRelations.timeout(),
            timestamps: timestamps
          })
        end,
        :address_referencing,
        :blocks,
        :uncle_fetched_block_second_degree_relations
      )
    end)
    |> Multi.run(:delete_rewards, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn -> delete_rewards(repo, changes_list, insert_options) end,
        :address_referencing,
        :blocks,
        :delete_rewards
      )
    end)
    |> Multi.run(:fork_transactions, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn ->
          fork_transactions(%{
            repo: repo,
            timeout: options[Runner.Transactions.option_key()][:timeout] || Runner.Transactions.timeout(),
            timestamps: timestamps,
            blocks_changes: changes_list
          })
        end,
        :address_referencing,
        :blocks,
        :fork_transactions
      )
    end)
    |> Multi.run(:derive_transaction_forks, fn repo, %{fork_transactions: transactions} ->
      Instrumenter.block_import_stage_runner(
        fn ->
          derive_transaction_forks(%{
            repo: repo,
            timeout: options[Runner.Transaction.Forks.option_key()][:timeout] || Runner.Transaction.Forks.timeout(),
            timestamps: timestamps,
            transactions: transactions
          })
        end,
        :address_referencing,
        :blocks,
        :derive_transaction_forks
      )
    end)
    |> Multi.run(:delete_address_token_balances, fn repo, %{lose_consensus: non_consensus_blocks} ->
      Instrumenter.block_import_stage_runner(
        fn -> delete_address_token_balances(repo, non_consensus_blocks, insert_options) end,
        :address_referencing,
        :blocks,
        :delete_address_token_balances
      )
    end)
    |> Multi.run(:select_address_current_token_balances_for_delete, fn repo, %{lose_consensus: non_consensus_blocks} ->
      Instrumenter.block_import_stage_runner(
        fn -> select_address_current_token_balances_for_delete(repo, non_consensus_blocks, insert_options) end,
        :address_referencing,
        :blocks,
        :select_address_current_token_balances_for_delete
      )
    end)
    |> Multi.run(:derive_address_current_token_balances, fn repo,
                                                            %{
                                                              select_address_current_token_balances_for_delete:
                                                                address_current_token_balances_for_delete
                                                            } ->
      Instrumenter.block_import_stage_runner(
        fn ->
          derive_address_current_token_balances(repo, address_current_token_balances_for_delete, insert_options)
        end,
        :address_referencing,
        :blocks,
        :derive_address_current_token_balances
      )
    end)
    |> Multi.run(:delete_address_current_token_balances, fn repo, %{lose_consensus: non_consensus_blocks} ->
      Instrumenter.block_import_stage_runner(
        fn -> delete_address_current_token_balances(repo, non_consensus_blocks, insert_options) end,
        :address_referencing,
        :blocks,
        :delete_address_current_token_balances
      )
    end)
    |> Multi.run(:insert_derived_address_current_token_balances, fn repo,
                                                                    %{
                                                                      derive_address_current_token_balances:
                                                                        derived_address_current_token_balances
                                                                    } ->
      Instrumenter.block_import_stage_runner(
        fn ->
          insert_derived_address_current_token_balances(repo, derived_address_current_token_balances, insert_options)
        end,
        :address_referencing,
        :blocks,
        :insert_derived_address_current_token_balances
      )
    end)
    |> Multi.run(:delete_address_coin_balances, fn repo, %{lose_consensus: non_consensus_blocks} ->
      Instrumenter.block_import_stage_runner(
        fn -> delete_address_coin_balances(repo, non_consensus_blocks, insert_options) end,
        :address_referencing,
        :blocks,
        :delete_address_coin_balances
      )
    end)
    |> Multi.run(:derive_address_fetched_coin_balances, fn repo,
                                                           %{delete_address_coin_balances: delete_address_coin_balances} ->
      Instrumenter.block_import_stage_runner(
        fn -> derive_address_fetched_coin_balances(repo, delete_address_coin_balances, insert_options) end,
        :address_referencing,
        :blocks,
        :derive_address_fetched_coin_balances
      )
    end)
    |> Multi.run(:save_internal_transactions_for_delete, fn repo, %{lose_consensus: non_consensus_blocks} ->
      Instrumenter.block_import_stage_runner(
        fn -> save_internal_transactions_for_delete(repo, non_consensus_blocks, insert_options) end,
        :address_referencing,
        :blocks,
        :save_internal_transactions_for_delete
      )
    end)
    |> Multi.run(:delete_logs, fn repo, %{lose_consensus: non_consensus_blocks} ->
      Instrumenter.block_import_stage_runner(
        fn -> delete_logs(repo, non_consensus_blocks, insert_options) end,
        :address_referencing,
        :blocks,
        :delete_logs
      )
    end)
    |> Multi.run(:delete_token_transfer_poisoning_attacks, fn repo,
                                                              %{
                                                                blocks_consensus: %{
                                                                  lost_consensus_block_numbers: block_numbers
                                                                }
                                                              } ->
      Instrumenter.block_import_stage_runner(
        fn -> delete_token_transfer_poisoning_attacks(repo, block_numbers, insert_options) end,
        :address_referencing,
        :blocks,
        :delete_token_transfer_poisoning_attacks
      )
    end)
    |> Multi.run(:update_token_instances_owner, fn repo, %{derive_transaction_forks: transactions} ->
      Instrumenter.block_import_stage_runner(
        fn -> update_token_instances_owner(repo, transactions, insert_options) end,
        :address_referencing,
        :blocks,
        :update_token_instances_owner
      )
    end)
    |> Multi.run(:counters_corrections, fn repo,
                                           %{
                                             counters_refetched_block_numbers: refetched_block_numbers,
                                             fork_transactions: forked_transactions,
                                             delete_address_current_token_balances: deleted,
                                             insert_derived_address_current_token_balances: inserted
                                           } ->
      Instrumenter.block_import_stage_runner(
        fn ->
          counters_corrections(
            repo,
            refetched_block_numbers,
            forked_transactions,
            holder_count_token_hashes(deleted, inserted),
            insert_options
          )
        end,
        :address_referencing,
        :blocks,
        :counters_corrections
      )
    end)
    |> Multi.run(:blocks_update_token_holder_counts, fn repo,
                                                        %{
                                                          delete_address_current_token_balances: deleted,
                                                          insert_derived_address_current_token_balances: inserted
                                                        } ->
      Instrumenter.block_import_stage_runner(
        fn ->
          deltas = CurrentTokenBalances.token_holder_count_deltas(repo, %{deleted: deleted, inserted: inserted})
          # if `counters_corrections` updated tokens, these ones are already locked by `acquire_tokens/4`
          Tokens.update_holder_counts_with_deltas(repo, deltas, insert_options)
        end,
        :address_referencing,
        :blocks,
        :blocks_update_token_holder_counts
      )
    end)
    |> chain_identity_dependent_import(
      {:optimism, :celo},
      &Multi.run(
        &1,
        :celo_delete_epoch_rewards,
        fn repo, %{lose_consensus: non_consensus_blocks} ->
          Instrumenter.block_import_stage_runner(
            fn -> celo_delete_epoch_rewards(repo, non_consensus_blocks, insert_options) end,
            :address_referencing,
            :blocks,
            :celo_delete_epoch_rewards
          )
        end
      )
    )
  end

  @impl Runner
  def timeout, do: @timeout

  # Detects which of the incoming blocks are re-imports of blocks queued for a
  # re-fetch: their stored row still has `refetch_needed` set (the upcoming
  # `blocks` upsert resets it). Blocks already present in the
  # `counters_refetch_blocks` queue are skipped — their current content
  # was never added to the counters, so there is nothing to subtract.
  defp counters_refetched_block_numbers(repo, blocks_changes, %{timeout: timeout}) do
    hashes = blocks_changes |> Enum.map(& &1.hash) |> Enum.uniq()

    refetched_numbers =
      repo.all(
        from(block in Block,
          where: block.hash in ^hashes and block.refetch_needed == true,
          select: block.number
        ),
        timeout: timeout
      )

    case refetched_numbers do
      [] ->
        {:ok, []}

      _ ->
        pending_numbers =
          repo.all(
            from(refetch_block in CountersRefetchBlock,
              where: refetch_block.block_number in ^refetched_numbers,
              select: refetch_block.block_number
            ),
            timeout: timeout
          )

        {:ok, refetched_numbers -- pending_numbers}
    end
  rescue
    postgrex_error in Postgrex.Error ->
      {:error, %{exception: postgrex_error}}
  end

  # Corrects the incremental address and token counters for content changing
  # under already-consolidated ranges:
  #
  # * deep reorgs — participants of forked transactions and of their token
  #   transfers whose `counters_updated_at` watermark covers the forked block
  #   get their watermark reset for a full recalculation (reorgs within the
  #   consolidation safety lag never satisfy the condition). Token watermarks
  #   need no fork handling: token transfer rows of forked blocks stay
  #   physically present (only `block_consensus` flips) and the token counter
  #   counts physical rows;
  # * block re-fetches — the old content of the re-imported blocks is
  #   subtracted from the already-covered address and token counters while it
  #   is still in the DB, and the block numbers are queued in
  #   `counters_refetch_blocks` so that
  #   `Explorer.Chain.Cache.Counters.Consolidation` adds the re-imported
  #   content back once the re-fetch completes. Content of forked transactions
  #   is excluded (`block_number` already nulled) — those addresses are
  #   covered by the watermark reset.
  defp counters_corrections(repo, refetched_block_numbers, forked_transactions, holder_count_token_hashes, %{
         timeout: timeout,
         timestamps: timestamps
       }) do
    reset_bytes = reset_watermarks_for_forked(repo, forked_transactions, timeout)

    {subtracted_address_bytes, subtracted_token_bytes} =
      subtract_refetched_blocks_content(repo, refetched_block_numbers, holder_count_token_hashes, timeout, timestamps)

    AddressCounters.invalidate(reset_bytes ++ subtracted_address_bytes)
    TokenCounters.invalidate(subtracted_token_bytes)

    {:ok, %{reset: reset_bytes, refetched_block_numbers: refetched_block_numbers}}
  rescue
    postgrex_error in Postgrex.Error ->
      {:error, %{exception: postgrex_error}}
  end

  defp reset_watermarks_for_forked(_repo, [], _timeout), do: []

  defp reset_watermarks_for_forked(repo, forked_transactions, timeout) do
    forked_hashes = Enum.map(forked_transactions, & &1.hash)

    forked_token_transfers =
      repo.all(
        from(token_transfer in TokenTransfer,
          where: token_transfer.transaction_hash in ^forked_hashes,
          select: struct(token_transfer, [:block_number, :from_address_hash, :to_address_hash])
        ),
        timeout: timeout
      )

    (forked_transactions ++ forked_token_transfers)
    |> Enum.flat_map(fn row ->
      for address_hash <- [row.from_address_hash, row.to_address_hash],
          not is_nil(address_hash) and not is_nil(row.block_number),
          do: {address_hash.bytes, row.block_number}
    end)
    |> Enum.reduce(%{}, fn {bytes, block_number}, acc ->
      Map.update(acc, bytes, block_number, &min(&1, block_number))
    end)
    |> AddressCountersConsolidator.reset_covered_watermarks(repo)
  end

  # tokens whose holder counts `blocks_update_token_holder_counts` may update
  defp holder_count_token_hashes(deleted_current_token_balances, inserted_current_token_balances) do
    (deleted_current_token_balances ++ inserted_current_token_balances)
    |> Enum.map(& &1.token_contract_address_hash)
    |> Enum.uniq()
  end

  defp subtract_refetched_blocks_content(_repo, [], _holder_count_token_hashes, _timeout, _timestamps), do: {[], []}

  defp subtract_refetched_blocks_content(repo, block_numbers, holder_count_token_hashes, timeout, timestamps) do
    transactions =
      repo.all(
        from(transaction in Transaction,
          where: transaction.block_number in ^block_numbers,
          select: struct(transaction, [:block_number, :from_address_hash, :to_address_hash, :gas_used])
        ),
        timeout: timeout
      )

    token_transfers =
      repo.all(
        from(token_transfer in TokenTransfer,
          where: token_transfer.block_number in ^block_numbers,
          select:
            struct(token_transfer, [:block_number, :from_address_hash, :to_address_hash, :token_contract_address_hash])
        ),
        timeout: timeout
      )

    updated_address_bytes =
      AddressCountersConsolidator.apply_covered_deltas(transactions, token_transfers, :negative, repo)

    acquire_tokens(repo, token_transfers, holder_count_token_hashes, timeout)

    updated_token_bytes = TokenCountersConsolidator.apply_covered_transfer_deltas(token_transfers, :negative, repo)

    # Enforce CountersRefetchBlock ShareLocks order (see docs: sharelocks.md)
    repo.insert_all(
      CountersRefetchBlock,
      block_numbers
      |> Enum.sort()
      |> Enum.map(&%{block_number: &1, inserted_at: timestamps.inserted_at, updated_at: timestamps.updated_at}),
      on_conflict: :nothing,
      timeout: timeout
    )

    {updated_address_bytes, updated_token_bytes}
  end

  # Both the token counters correction and `blocks_update_token_holder_counts` update `tokens` in this transaction.
  # Each of them locks its tokens in order, but the second one would lock its tokens while holding the ones of the
  # first one, so concurrent imports could deadlock. The tokens both of them may update are locked here at once.
  defp acquire_tokens(_repo, [], _holder_count_token_hashes, _timeout), do: :ok

  defp acquire_tokens(_repo, _token_transfers, [], _timeout), do: :ok

  defp acquire_tokens(repo, token_transfers, holder_count_token_hashes, timeout) do
    token_transfers
    |> Enum.map(& &1.token_contract_address_hash)
    |> Enum.concat(holder_count_token_hashes)
    |> Enum.uniq()
    |> Token.lock_query()
    |> repo.all(timeout: timeout)

    :ok
  end

  defp fork_transactions(%{
         repo: repo,
         timeout: timeout,
         timestamps: %{updated_at: updated_at},
         blocks_changes: blocks_changes
       }) do
    query =
      from(
        transaction in where_forked(blocks_changes),
        select: transaction,
        # Enforce Transaction ShareLocks order (see docs: sharelocks.md)
        order_by: [asc: :hash],
        lock: "FOR NO KEY UPDATE"
      )

    update_query =
      from(
        t in Transaction,
        join: s in subquery(query),
        on: t.hash == s.hash,
        update: [
          set: [
            block_hash: nil,
            block_number: nil,
            gas_used: nil,
            cumulative_gas_used: nil,
            index: nil,
            status: nil,
            error: nil,
            updated_at: ^updated_at
          ]
        ],
        select: s
      )

    {_num, transactions} = repo.update_all(update_query, [], timeout: timeout)

    transactions
    |> Enum.map(& &1.hash)
    |> PendingOperationsHelper.delete_related_transaction_operations()

    {:ok, transactions}
  rescue
    postgrex_error in Postgrex.Error ->
      {:error, %{exception: postgrex_error}}
  end

  defp derive_transaction_forks(%{
         repo: repo,
         timeout: timeout,
         timestamps: %{inserted_at: inserted_at, updated_at: updated_at},
         transactions: transactions
       }) do
    transaction_forks =
      transactions
      |> Enum.map(fn transaction ->
        %{
          uncle_hash: transaction.block_hash,
          index: transaction.index,
          hash: transaction.hash,
          inserted_at: inserted_at,
          updated_at: updated_at
        }
      end)
      # Enforce Fork ShareLocks order (see docs: sharelocks.md)
      |> Enum.sort_by(&{&1.uncle_hash, &1.index})

    {_total, forked_transaction} =
      repo.insert_all(
        Transaction.Fork,
        transaction_forks,
        conflict_target: [:uncle_hash, :index],
        on_conflict:
          from(
            transaction_fork in Transaction.Fork,
            update: [set: [hash: fragment("EXCLUDED.hash")]],
            where: fragment("EXCLUDED.hash <> ?", transaction_fork.hash)
          ),
        returning: [:hash],
        timeout: timeout
      )

    {:ok, Enum.map(forked_transaction, & &1.hash)}
  end

  @spec insert(Repo.t(), [map()], %{
          optional(:on_conflict) => Runner.on_conflict(),
          required(:timeout) => timeout,
          required(:timestamps) => Import.timestamps()
        }) :: {:ok, [Block.t()]} | {:error, [Changeset.t()]}
  defp insert(repo, changes_list, %{timeout: timeout, timestamps: timestamps} = options) when is_list(changes_list) do
    on_conflict = Map.get_lazy(options, :on_conflict, &default_on_conflict/0)

    # Enforce Block ShareLocks order (see docs: sharelocks.md)
    ordered_changes_list =
      changes_list
      |> Enum.sort_by(& &1.hash)
      |> Enum.dedup_by(& &1.hash)

    Import.insert_changes_list(
      repo,
      ordered_changes_list,
      conflict_target: :hash,
      on_conflict: on_conflict,
      for: Block,
      returning: true,
      timeout: timeout,
      timestamps: timestamps
    )
  end

  defp default_on_conflict do
    chain_type = Application.get_env(:explorer, :chain_type)

    base_fields = [
      consensus: dynamic(fragment("EXCLUDED.consensus")),
      difficulty: dynamic(fragment("EXCLUDED.difficulty")),
      gas_limit: dynamic(fragment("EXCLUDED.gas_limit")),
      gas_used: dynamic(fragment("EXCLUDED.gas_used")),
      miner_hash: dynamic(fragment("EXCLUDED.miner_hash")),
      nonce: dynamic(fragment("EXCLUDED.nonce")),
      number: dynamic(fragment("EXCLUDED.number")),
      parent_hash: dynamic(fragment("EXCLUDED.parent_hash")),
      size: dynamic(fragment("EXCLUDED.size")),
      timestamp: dynamic(fragment("EXCLUDED.timestamp")),
      total_difficulty: dynamic(fragment("EXCLUDED.total_difficulty")),
      refetch_needed: dynamic(fragment("EXCLUDED.refetch_needed")),
      base_fee_per_gas: dynamic(fragment("EXCLUDED.base_fee_per_gas")),
      is_empty: dynamic(fragment("EXCLUDED.is_empty")),
      # Don't update `hash` as it is used for the conflict target
      inserted_at: dynamic([block], fragment("LEAST(?, EXCLUDED.inserted_at)", block.inserted_at)),
      updated_at: dynamic([block], fragment("GREATEST(?, EXCLUDED.updated_at)", block.updated_at))
    ]

    base_condition =
      dynamic(
        [block],
        fragment(
          "(EXCLUDED.consensus, EXCLUDED.difficulty, EXCLUDED.gas_limit, EXCLUDED.gas_used, EXCLUDED.miner_hash, EXCLUDED.nonce, EXCLUDED.number, EXCLUDED.parent_hash, EXCLUDED.size, EXCLUDED.timestamp, EXCLUDED.total_difficulty, EXCLUDED.refetch_needed, EXCLUDED.base_fee_per_gas, EXCLUDED.is_empty) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
          block.consensus,
          block.difficulty,
          block.gas_limit,
          block.gas_used,
          block.miner_hash,
          block.nonce,
          block.number,
          block.parent_hash,
          block.size,
          block.timestamp,
          block.total_difficulty,
          block.refetch_needed,
          block.base_fee_per_gas,
          block.is_empty
        )
      )

    case on_conflict_chain_type_extension(chain_type) do
      {chain_type_fields, chain_type_condition} ->
        base_with_chain_type_fields = Keyword.merge(base_fields, chain_type_fields)
        base_with_chain_type_condition = dynamic(^base_condition or ^chain_type_condition)

        from(
          block in Block,
          update: ^[set: base_with_chain_type_fields],
          where: ^base_with_chain_type_condition
        )

      _ ->
        from(
          block in Block,
          update: ^[set: base_fields],
          where: ^base_condition
        )
    end
  end

  defp on_conflict_chain_type_extension(:ethereum) do
    {
      [
        blob_gas_used: dynamic(fragment("EXCLUDED.blob_gas_used")),
        excess_blob_gas: dynamic(fragment("EXCLUDED.excess_blob_gas"))
      ],
      dynamic(
        [block],
        fragment(
          "(EXCLUDED.blob_gas_used, EXCLUDED.excess_blob_gas) IS DISTINCT FROM (?, ?)",
          block.blob_gas_used,
          block.excess_blob_gas
        )
      )
    }
  end

  defp on_conflict_chain_type_extension(:rsk) do
    {
      [
        bitcoin_merged_mining_header: dynamic(fragment("EXCLUDED.bitcoin_merged_mining_header")),
        bitcoin_merged_mining_coinbase_transaction:
          dynamic(fragment("EXCLUDED.bitcoin_merged_mining_coinbase_transaction")),
        bitcoin_merged_mining_merkle_proof: dynamic(fragment("EXCLUDED.bitcoin_merged_mining_merkle_proof")),
        hash_for_merged_mining: dynamic(fragment("EXCLUDED.hash_for_merged_mining")),
        minimum_gas_price: dynamic(fragment("EXCLUDED.minimum_gas_price"))
      ],
      dynamic(
        [block],
        fragment(
          "(EXCLUDED.bitcoin_merged_mining_header, EXCLUDED.bitcoin_merged_mining_coinbase_transaction, EXCLUDED.bitcoin_merged_mining_merkle_proof, EXCLUDED.hash_for_merged_mining, EXCLUDED.minimum_gas_price) IS DISTINCT FROM (?, ?, ?, ?, ?)",
          block.bitcoin_merged_mining_header,
          block.bitcoin_merged_mining_coinbase_transaction,
          block.bitcoin_merged_mining_merkle_proof,
          block.hash_for_merged_mining,
          block.minimum_gas_price
        )
      )
    }
  end

  defp on_conflict_chain_type_extension(:arbitrum) do
    {
      [
        send_count: dynamic(fragment("EXCLUDED.send_count")),
        send_root: dynamic(fragment("EXCLUDED.send_root")),
        l1_block_number: dynamic(fragment("EXCLUDED.l1_block_number"))
      ],
      dynamic(
        [block],
        fragment(
          "(EXCLUDED.send_count, EXCLUDED.send_root, EXCLUDED.l1_block_number) IS DISTINCT FROM (?, ?, ?)",
          block.send_count,
          block.send_root,
          block.l1_block_number
        )
      )
    }
  end

  defp on_conflict_chain_type_extension(:zilliqa) do
    {
      [
        zilliqa_view: dynamic(fragment("EXCLUDED.zilliqa_view"))
      ],
      dynamic(
        [block],
        fragment(
          "EXCLUDED.zilliqa_view IS DISTINCT FROM ?",
          block.zilliqa_view
        )
      )
    }
  end

  defp on_conflict_chain_type_extension(_), do: nil

  defp consensus_block_numbers(blocks_changes) when is_list(blocks_changes) do
    blocks_changes
    |> Enum.filter(& &1.consensus)
    |> Enum.map(& &1.number)
  end

  # Handles block consensus loss.
  #
  # ## Parameters
  # - `repo`: The `t:Explorer.Repo.t/0` or db replica instance.
  # - `changes_list`: List of block changes to process.
  # - `_opts`: The options containing timeout and `updated_at` timestamp for db operations.
  #
  # ## Returns
  # - `{:ok, %{nonconsensus_blocks: [{block_number, block_hash}], beacon_deposit_reorg_block_number: number | nil}}`
  #   where `nonconsensus_blocks` lists every block marked non-consensus here (including
  #   blocks that already were), and `beacon_deposit_reorg_block_number` is the lowest
  #   block number near the chain head that actually lost consensus, see
  #   `notify_beacon_deposit_fetcher/1`.
  # - `{:error, %{exception: postgrex_error}}` in case of database error.
  defp lose_consensus(
         repo,
         changes_list,
         %{
           timeout: timeout,
           timestamps: %{updated_at: updated_at}
         } = _opts
       ) do
    hashes = Enum.map(changes_list, & &1.hash)
    consensus_block_numbers = consensus_block_numbers(changes_list)

    acquire_query =
      from(
        block in where_invalid_neighbor(changes_list),
        or_where: block.number in ^consensus_block_numbers,
        # we also need to acquire blocks that will be upserted here, for ordering
        or_where: block.hash in ^hashes,
        select: %{hash: block.hash, number: block.number, consensus: block.consensus},
        # Enforce Block ShareLocks order (see docs: sharelocks.md)
        order_by: [asc: block.hash],
        lock: "FOR NO KEY UPDATE"
      )

    # `s.consensus` is read by the locked subquery before the update, so it
    # tells whether the block actually lost consensus here or was already
    # non-consensus (e.g. a fork block re-touched by a later import of its
    # number).
    {_, removed_consensus_blocks_with_previous_consensus} =
      repo.update_all(
        from(
          block in Block,
          join: s in subquery(acquire_query),
          on: block.hash == s.hash,
          # we don't want to remove consensus from blocks that will be upserted
          where: block.hash not in ^hashes,
          select: {block.number, block.hash, s.consensus}
        ),
        [set: [consensus: false, updated_at: updated_at]],
        timeout: timeout
      )

    removed_consensus_blocks =
      Enum.map(removed_consensus_blocks_with_previous_consensus, fn {number, hash, _previous_consensus} ->
        {number, hash}
      end)

    removed_consensus_block_numbers =
      removed_consensus_blocks
      |> Enum.map(fn {number, _hash} -> number end)

    lost_consensus_block_numbers =
      removed_consensus_blocks_with_previous_consensus
      |> Enum.filter(fn {_number, _hash, previous_consensus} -> previous_consensus end)
      |> Enum.map(fn {number, _hash, _previous_consensus} -> number end)

    beacon_deposit_reorg_block_number = recent_block_number(lost_consensus_block_numbers)

    # a consensus block imported again as a non-consensus one loses consensus
    # through the upsert, not here
    demoted_block_numbers = demoted_block_numbers(repo, changes_list, timeout)

    # the imported non-consensus blocks are processed only along with the blocks that lost consensus here
    unless Enum.empty?(removed_consensus_blocks) do
      imported_non_consensus_blocks =
        changes_list
        |> Enum.reject(& &1.consensus)
        |> Enum.map(&{&1.number, &1.hash})

      non_consensus_blocks =
        removed_consensus_blocks
        |> Enum.filter(fn {number, _hash} -> Enum.member?(consensus_block_numbers, number) end)
        |> Enum.concat(imported_non_consensus_blocks)
        |> Enum.uniq()

      remove_non_consensus_blocks_data(repo, non_consensus_blocks, updated_at, timeout)
    end

    removed_consensus_block_numbers
    |> Enum.reject(&Enum.member?(consensus_block_numbers, &1))
    |> MissingBlockRange.add_ranges_by_block_numbers()

    {:ok,
     %{
       nonconsensus_blocks: removed_consensus_blocks,
       lost_consensus_block_numbers: Enum.uniq(lost_consensus_block_numbers ++ demoted_block_numbers),
       beacon_deposit_reorg_block_number: beacon_deposit_reorg_block_number
     }}
  rescue
    postgrex_error in Postgrex.Error ->
      {:error, %{exception: postgrex_error}}
  end

  # The numbers of the stored consensus blocks the import is about to turn into
  # non-consensus ones.
  defp demoted_block_numbers(repo, changes_list, timeout) do
    case changes_list |> Enum.reject(& &1.consensus) |> Enum.map(& &1.hash) do
      [] ->
        []

      non_consensus_hashes ->
        repo.all(
          from(block in Block,
            where: block.hash in ^non_consensus_hashes and block.consensus == true,
            select: block.number
          ),
          timeout: timeout
        )
    end
  end

  # Marks transactions and token transfers of the given `{number, hash}` blocks as non-consensus and removes
  # the contracts created in them. The blocks are filtered by explicit hashes: joining the locking subquery
  # instead let the planner scan all contract creation transactions for `created_contract_address_hash IS NOT NULL`.
  defp remove_non_consensus_blocks_data(_repo, [], _updated_at, _timeout), do: :ok

  defp remove_non_consensus_blocks_data(repo, non_consensus_blocks, updated_at, timeout) do
    {block_numbers, block_hashes} = Enum.unzip(non_consensus_blocks)

    {_count, transactions_created_contract_address_hashes} =
      repo.update_all(
        from(transaction in Transaction,
          where: transaction.block_hash in ^block_hashes,
          select: transaction.created_contract_address_hash
        ),
        [set: [block_consensus: false, updated_at: updated_at]],
        timeout: timeout
      )

    repo.update_all(
      from(
        token_transfer in TokenTransfer,
        where: token_transfer.block_number in ^block_numbers and token_transfer.block_hash in ^block_hashes
      ),
      [set: [block_consensus: false, updated_at: updated_at]],
      timeout: timeout
    )

    # the update returns `created_contract_address_hash` of every transaction of the blocks
    created_contract_address_hashes =
      transactions_created_contract_address_hashes
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if created_contract_address_hashes != [] do
      repo.delete_all(
        from(smart_contract in SmartContract, where: smart_contract.address_hash in ^created_contract_address_hashes),
        timeout: timeout
      )

      repo.update_all(
        from(address in Address, where: address.hash in ^created_contract_address_hashes),
        [set: [contract_code: nil, updated_at: updated_at]],
        timeout: timeout
      )
    end

    if Application.get_env(:explorer, :chain_type) == :zilliqa do
      repo.delete_all(
        from(
          zrc2_token_transfer in Zrc2TokenTransfer,
          where: zrc2_token_transfer.block_number in ^block_numbers and zrc2_token_transfer.block_hash in ^block_hashes
        ),
        timeout: timeout
      )
    end

    :ok
  end

  # The lowest of the given block numbers that lies within the reorg depth the
  # beacon deposit fetcher cares about (64 blocks below the chain head), or
  # `nil` when there is none.
  defp recent_block_number([]), do: nil

  defp recent_block_number(block_numbers) do
    maximum_block_number = BlockNumber.get_max()

    block_numbers
    |> Enum.filter(fn n -> n >= maximum_block_number - 64 end)
    |> Enum.min(fn -> nil end)
  end

  @doc """
    Notifies the beacon deposit fetcher that blocks lost consensus, based on the
    `:blocks_consensus` result of `run/3`.

    Must be called only after the import transaction has committed: the
    fetcher reacts by deleting deposits above the reported block number and
    rewinding its cursor, which would be wrong if the import was rolled back.
    Does nothing when no block near the chain head actually lost consensus.
  """
  @spec notify_beacon_deposit_fetcher(
          %{:beacon_deposit_reorg_block_number => non_neg_integer() | nil, optional(atom()) => any()}
          | nil
        ) :: :ok
  def notify_beacon_deposit_fetcher(%{beacon_deposit_reorg_block_number: block_number}) when is_integer(block_number) do
    GenServer.cast(Indexer.Fetcher.Beacon.Deposit, {:lost_consensus, block_number})
  end

  def notify_beacon_deposit_fetcher(_), do: :ok

  @doc """
    Processes consensus for blocks that failed to import completely.

    This function handles the consistency updates needed when a block import fails,
    ensuring that the chain's consensus state remains valid. It runs outside of
    the import transaction, so the beacon deposit fetcher is notified right away
    when a block near the chain head lost consensus.

    ## Parameters
    - `blocks_changes`: List of block changes to process

    ## Returns
    - `{:ok, removed_consensus_blocks}`: List of tuples {number, hash} for blocks that lost consensus
    - `{:error, reason}`: The error encountered during processing
  """
  @spec process_blocks_consensus([map()], module(), map() | nil) ::
          {:ok, [{non_neg_integer(), binary()}]} | {:error, map()}
  def process_blocks_consensus(blocks_changes, repo \\ ExplorerRepo, insert_options \\ nil) do
    opts =
      insert_options ||
        %{
          timeout: @timeout,
          timestamps: %{updated_at: DateTime.utc_now()}
        }

    with {:ok, %{nonconsensus_blocks: nonconsensus_blocks} = consensus_result} <-
           lose_consensus(repo, blocks_changes, opts) do
      notify_beacon_deposit_fetcher(consensus_result)
      {:ok, nonconsensus_blocks}
    end
  end

  defp delete_address_coin_balances(_repo, [], _options), do: {:ok, []}

  defp delete_address_coin_balances(repo, non_consensus_blocks, %{timeout: timeout}) do
    non_consensus_block_numbers = Enum.map(non_consensus_blocks, fn {number, _hash} -> number end)

    ordered_query =
      from(cb in Address.CoinBalance,
        where: cb.block_number in ^non_consensus_block_numbers,
        select: map(cb, [:address_hash, :block_number]),
        # Enforce TokenBalance ShareLocks order (see docs: sharelocks.md)
        order_by: [cb.address_hash, cb.block_number],
        lock: "FOR UPDATE"
      )

    query =
      from(cb in Address.CoinBalance,
        select: {cb.address_hash, cb.block_number},
        inner_join: ordered_address_coin_balance in subquery(ordered_query),
        on:
          ordered_address_coin_balance.address_hash == cb.address_hash and
            ordered_address_coin_balance.block_number == cb.block_number
      )

    try do
      {_count, deleted_coin_balances} = repo.delete_all(query, timeout: timeout)

      {:ok, deleted_coin_balances}
    rescue
      postgrex_error in Postgrex.Error ->
        {:error, %{exception: postgrex_error, block_numbers: non_consensus_block_numbers}}
    end
  end

  defp derive_address_fetched_coin_balances(_repo, [], _options), do: {:ok, []}

  defp derive_address_fetched_coin_balances(repo, deleted_coin_balances, options) do
    {deleted_balances_address_hashes, deleted_balances_block_numbers} = Enum.unzip(deleted_coin_balances)

    filtered_address_hashes_query =
      from(a in Address,
        where:
          a.hash in ^deleted_balances_address_hashes and
            a.fetched_coin_balance_block_number in ^deleted_balances_block_numbers,
        select: a.hash
      )

    filtered_address_hashes = repo.all(filtered_address_hashes_query)

    last_balances_query =
      from(cb in Address.CoinBalance,
        where: cb.address_hash in ^filtered_address_hashes,
        where: not is_nil(cb.value),
        distinct: cb.address_hash,
        order_by: [asc: cb.address_hash, desc: cb.block_number],
        select: %{
          hash: cb.address_hash,
          fetched_coin_balance: cb.value,
          fetched_coin_balance_block_number: cb.block_number
        }
      )

    addresses_params =
      last_balances_query
      |> repo.all()
      |> Enum.sort_by(& &1.hash)

    addresses_options =
      Map.put(options, :on_conflict, {:replace, [:fetched_coin_balance, :fetched_coin_balance_block_number]})

    Addresses.insert(repo, addresses_params, addresses_options)
  end

  defp delete_address_token_balances(_, [], _), do: {:ok, []}

  defp delete_address_token_balances(repo, non_consensus_blocks, %{timeout: timeout}) do
    non_consensus_block_numbers = Enum.map(non_consensus_blocks, fn {number, _hash} -> number end)

    ordered_query =
      from(tb in Address.TokenBalance,
        where: tb.block_number in ^non_consensus_block_numbers,
        select: select_ctid(tb),
        # Enforce TokenBalance ShareLocks order (see docs: sharelocks.md)
        order_by: [
          tb.token_contract_address_hash,
          tb.token_id,
          tb.address_hash,
          tb.block_number
        ],
        lock: "FOR UPDATE"
      )

    query =
      from(tb in Address.TokenBalance,
        select: map(tb, [:address_hash, :token_contract_address_hash, :block_number]),
        inner_join: ordered_address_token_balance in subquery(ordered_query),
        on: join_on_ctid(tb, ordered_address_token_balance)
      )

    try do
      {_count, deleted_address_token_balances} = repo.delete_all(query, timeout: timeout)

      {:ok, deleted_address_token_balances}
    rescue
      postgrex_error in Postgrex.Error ->
        {:error, %{exception: postgrex_error, block_numbers: non_consensus_block_numbers}}
    end
  end

  defp select_address_current_token_balances_for_delete(_, [], _), do: {:ok, []}

  defp select_address_current_token_balances_for_delete(repo, non_consensus_blocks, %{timeout: timeout}) do
    non_consensus_block_numbers = Enum.map(non_consensus_blocks, fn {number, _hash} -> number end)

    query =
      from(ctb in Address.CurrentTokenBalance,
        select:
          map(ctb, [
            :address_hash,
            :token_contract_address_hash,
            :token_id,
            :token_type,
            :value
          ]),
        where: ctb.block_number in ^non_consensus_block_numbers
      )

    {:ok, repo.all(query, timeout: timeout)}
  end

  defp delete_address_current_token_balances(_, [], _), do: {:ok, []}

  defp delete_address_current_token_balances(repo, non_consensus_blocks, %{timeout: timeout}) do
    non_consensus_block_numbers = Enum.map(non_consensus_blocks, fn {number, _hash} -> number end)

    ordered_query =
      from(ctb in Address.CurrentTokenBalance,
        where: ctb.block_number in ^non_consensus_block_numbers,
        select: select_ctid(ctb),
        # Enforce CurrentTokenBalance ShareLocks order (see docs: sharelocks.md)
        order_by: [
          ctb.token_contract_address_hash,
          ctb.token_id,
          ctb.address_hash
        ],
        lock: "FOR UPDATE"
      )

    query =
      from(ctb in Address.CurrentTokenBalance,
        select:
          map(ctb, [
            :address_hash,
            :token_contract_address_hash,
            :token_id,
            :token_type,
            # Used to determine if `address_hash` was a holder of `token_contract_address_hash` before

            # `address_current_token_balance` is deleted in `update_tokens_holder_count`.
            :value
          ]),
        inner_join: ordered_address_current_token_balance in subquery(ordered_query),
        on: join_on_ctid(ctb, ordered_address_current_token_balance)
      )

    try do
      {_count, deleted_address_current_token_balances} = repo.delete_all(query, timeout: timeout)

      {:ok, deleted_address_current_token_balances}
    rescue
      postgrex_error in Postgrex.Error ->
        {:error, %{exception: postgrex_error, block_numbers: non_consensus_block_numbers}}
    end
  end

  defp derive_address_current_token_balances(_, [], _), do: {:ok, []}

  defp derive_address_current_token_balances(
         repo,
         deleted_address_current_token_balances,
         %{timeout: timeout}
       )
       when is_list(deleted_address_current_token_balances) do
    keys =
      Enum.uniq_by(
        deleted_address_current_token_balances,
        &{&1.address_hash, &1.token_contract_address_hash, &1.token_id}
      )

    address_hashes = Enum.map(keys, & &1.address_hash)
    token_contract_address_hashes = Enum.map(keys, & &1.token_contract_address_hash)
    token_ids = Enum.map(keys, & &1.token_id)

    # The latest balance of every key is looked up separately, by the unique index on
    # (address_hash, token_contract_address_hash, COALESCE(token_id, -1), block_number).
    # DISTINCT ON over all the keys at once read the whole balance history of every key.
    latest_token_balance_query =
      from(
        tb in Address.TokenBalance,
        where:
          tb.address_hash == parent_as(:key).address_hash and
            tb.token_contract_address_hash == parent_as(:key).token_contract_address_hash and
            fragment("COALESCE(?, -1::numeric) = COALESCE(?, -1::numeric)", tb.token_id, parent_as(:key).token_id),
        order_by: [desc: tb.block_number],
        limit: 1,
        select: %{
          address_hash: tb.address_hash,
          token_contract_address_hash: tb.token_contract_address_hash,
          token_id: tb.token_id,
          block_number: tb.block_number,
          token_type: tb.token_type,
          value: tb.value,
          value_fetched_at: tb.value_fetched_at
        }
      )

    query =
      from(
        key in fragment(
          "SELECT * FROM unnest(?, ?, ?) AS key(address_hash, token_contract_address_hash, token_id)",
          type(^address_hashes, {:array, Hash.Address}),
          type(^token_contract_address_hashes, {:array, Hash.Address}),
          type(^token_ids, {:array, :decimal})
        ),
        as: :key,
        inner_lateral_join: tb in subquery(latest_token_balance_query),
        on: true,
        select: tb
      )

    {:ok, repo.all(query, timeout: timeout)}
  end

  defp insert_derived_address_current_token_balances(_, [], _), do: {:ok, []}

  defp insert_derived_address_current_token_balances(repo, current_token_balances, %{timeout: timeout} = options) do
    timestamps = Import.timestamps()

    # The restored balances carry the type of the historical ones they are
    # derived from, which can still be the legacy one of a token retyped to
    # ERC-404, see `Explorer.Chain.Token.Erc404`. No token row is locked by this
    # transaction yet, so the advisory lock is taken in the same order as by the
    # retyping.
    current_token_balances = Erc404.normalize_imported_token_balances(repo, current_token_balances)

    result =
      CurrentTokenBalances.insert_changes_list_with_and_without_token_id(
        current_token_balances,
        repo,
        timestamps,
        timeout,
        options
      )

    derived_address_current_token_balances =
      Enum.map(
        result,
        &Map.take(&1, [:address_hash, :token_contract_address_hash, :token_id, :token_type, :block_number, :value])
      )

    {:ok, derived_address_current_token_balances}
  end

  defp save_internal_transactions_for_delete(_, [], _), do: {:ok, []}

  defp save_internal_transactions_for_delete(repo, non_consensus_blocks, %{timeout: timeout, timestamps: timestamps}) do
    insert_params =
      non_consensus_blocks
      |> Enum.map(fn {number, _hash} ->
        Map.put(timestamps, :block_number, number)
      end)
      |> Enum.uniq()

    {_total, result} =
      repo.insert_all(
        InternalTransactionDeleteQueue,
        insert_params,
        conflict_target: [:block_number],
        on_conflict: {:replace, [:updated_at]},
        returning: [:block_number],
        timeout: timeout
      )

    {:ok, Enum.map(result, & &1.block_number)}
  end

  # The poisoning verdicts are keyed by block number, so the ones of a block
  # that lost consensus have to go before its replacement is scored. Only the
  # numbers of the blocks that had consensus are given: a fork block marked
  # non-consensus once more shares its number with the consensus block the
  # verdicts belong to.
  defp delete_token_transfer_poisoning_attacks(_, [], _), do: {:ok, 0}

  defp delete_token_transfer_poisoning_attacks(repo, block_numbers, %{timeout: timeout}) do
    {:ok, PoisoningAttack.delete_by_block_numbers(repo, block_numbers, timeout)}
  rescue
    postgrex_error in Postgrex.Error ->
      {:error, %{exception: postgrex_error, block_numbers: block_numbers}}
  end

  defp delete_logs(_, [], _), do: {:ok, []}

  defp delete_logs(repo, non_consensus_blocks, %{timeout: timeout}) do
    non_consensus_block_numbers = Enum.map(non_consensus_blocks, fn {number, _hash} -> number end)

    ordered_query =
      Log
      |> where([l], l.block_number in ^non_consensus_block_numbers)
      |> select([l], select_ctid(l))
      |> then(fn query ->
        if LogHelper.primary_key_updated?() do
          order_by(query, [l], [l.transaction_index, l.index, l.block_number])
        else
          order_by(query, [l], [l.transaction_hash, l.index, l.block_hash])
        end
      end)
      |> lock("FOR UPDATE")

    query =
      from(l in Log,
        inner_join: ordered_log in subquery(ordered_query),
        on: join_on_ctid(l, ordered_log)
      )

    try do
      {_count, deleted_logs} = repo.delete_all(query, timeout: timeout)

      {:ok, deleted_logs}
    rescue
      postgrex_error in Postgrex.Error ->
        {:error, %{exception: postgrex_error, block_numbers: non_consensus_block_numbers}}
    end
  end

  defp update_token_instances_owner(_, [], _), do: {:ok, []}

  defp update_token_instances_owner(repo, forked_transaction_hashes, options) do
    forked_transaction_hashes
    |> forked_token_transfers_query()
    |> repo.all(timeout: options[:timeout])
    |> process_forked_token_transfers(repo, options)
  end

  defp process_forked_token_transfers([], _, _), do: {:ok, []}

  defp process_forked_token_transfers(token_transfers, repo, options) do
    changes_initial =
      Enum.reduce(token_transfers, %{}, fn tt, acc ->
        Map.put_new(acc, {tt.token_contract_address_hash, tt.token_id}, %{
          token_contract_address_hash: tt.token_contract_address_hash,
          token_id: tt.token_id,
          owner_address_hash: tt.from,
          owner_updated_at_block: -1,
          owner_updated_at_log_index: -1
        })
      end)

    non_consensus_block_numbers = token_transfers |> Enum.map(fn tt -> tt.block_number end) |> Enum.uniq()
    forked_token_ids = token_transfers |> Enum.map(fn tt -> tt.token_id end) |> Enum.uniq()

    filtered_query = TokenTransfer.only_consensus_transfers_query()

    matching_token_transfers_query =
      Enum.reduce(token_transfers, subquery(filtered_query), fn tt, acc ->
        from(token_transfer in acc,
          or_where:
            token_transfer.token_contract_address_hash == ^tt.token_contract_address_hash and
              fragment("? @> ARRAY[?::decimal]", token_transfer.token_ids, ^tt.token_id) and
              token_transfer.block_number < ^tt.block_number and
              token_transfer.block_number not in ^non_consensus_block_numbers
        )
      end)

    # A historical transfer may carry several token ids (e.g. an ERC-1155 batch
    # transfer emitted by the same contract), so `token_ids` is unnested to find
    # the latest block per forked token id instead of relying on the first
    # element of the array.
    historical_token_transfers_query =
      from(token_transfer in subquery(matching_token_transfers_query),
        inner_join: unnested in fragment("LATERAL (SELECT unnest(?) AS token_id)", token_transfer.token_ids),
        on: true,
        where: fragment("? = ANY(?)", unnested.token_id, type(^forked_token_ids, {:array, :decimal})),
        select: %{
          token_contract_address_hash: token_transfer.token_contract_address_hash,
          token_id: fragment("?::numeric", unnested.token_id),
          block_number: max(token_transfer.block_number)
        },
        group_by: [token_transfer.token_contract_address_hash, unnested.token_id]
      )

    refs_to_token_transfers = refs_to_token_transfers_query(historical_token_transfers_query, filtered_query)

    derived_token_transfers_query = derived_token_transfers_query(refs_to_token_transfers, filtered_query)

    changes =
      derived_token_transfers_query
      |> repo.all(timeout: options[:timeout])
      |> Enum.reduce(changes_initial, fn tt, acc ->
        current_key = {tt.token_contract_address_hash, tt.token_id}

        case acc do
          %{^current_key => current} ->
            params = %{
              token_contract_address_hash: tt.token_contract_address_hash,
              token_id: tt.token_id,
              owner_address_hash: tt.to_address_hash,
              owner_updated_at_block: tt.block_number,
              owner_updated_at_log_index: tt.log_index
            }

            Map.put(
              acc,
              current_key,
              # credo:disable-for-next-line Credo.Check.Refactor.Nesting
              Enum.max_by([current, params], fn %{
                                                  owner_updated_at_block: block_number,
                                                  owner_updated_at_log_index: log_index
                                                } ->
                {block_number, log_index}
              end)
            )

          _ ->
            acc
        end
      end)
      |> Map.values()

    TokenInstances.insert(
      repo,
      changes,
      options
      |> Map.put(:timestamps, Import.timestamps())
      |> Map.put(:on_conflict, token_instances_on_conflict())
    )
  end

  defp forked_token_transfers_query(forked_transaction_hashes) do
    if DenormalizationHelper.tt_denormalization_finished?() do
      from(token_transfer in TokenTransfer,
        where: token_transfer.transaction_hash in ^forked_transaction_hashes,
        where: token_transfer.token_type == "ERC-721",
        inner_join: instance in Instance,
        # `token_id = ANY(token_ids)` lets instances be looked up by (token_contract_address_hash, token_id);
        # with `token_ids @> ARRAY[token_id]` the planner hashed the whole token_instances table instead
        on:
          instance.token_contract_address_hash == token_transfer.token_contract_address_hash and
            instance.token_id == fragment("ANY(?)", token_transfer.token_ids),
        # per one token instance we will have only one token transfer
        where:
          token_transfer.block_number == instance.owner_updated_at_block and
            token_transfer.log_index == instance.owner_updated_at_log_index,
        select: %{
          from: token_transfer.from_address_hash,
          to: token_transfer.to_address_hash,
          token_id: instance.token_id,
          token_contract_address_hash: token_transfer.token_contract_address_hash,
          block_number: token_transfer.block_number,
          log_index: token_transfer.log_index
        }
      )
    else
      from(token_transfer in TokenTransfer,
        where: token_transfer.transaction_hash in ^forked_transaction_hashes,
        inner_join: token in Token,
        on: token.contract_address_hash == token_transfer.token_contract_address_hash,
        where: token.type == "ERC-721",
        inner_join: instance in Instance,
        # `token_id = ANY(token_ids)` lets instances be looked up by (token_contract_address_hash, token_id);
        # with `token_ids @> ARRAY[token_id]` the planner hashed the whole token_instances table instead
        on:
          instance.token_contract_address_hash == token_transfer.token_contract_address_hash and
            instance.token_id == fragment("ANY(?)", token_transfer.token_ids),
        # per one token instance we will have only one token transfer
        where:
          token_transfer.block_number == instance.owner_updated_at_block and
            token_transfer.log_index == instance.owner_updated_at_log_index,
        select: %{
          from: token_transfer.from_address_hash,
          to: token_transfer.to_address_hash,
          token_id: instance.token_id,
          token_contract_address_hash: token_transfer.token_contract_address_hash,
          block_number: token_transfer.block_number,
          log_index: token_transfer.log_index
        }
      )
    end
  end

  defp refs_to_token_transfers_query(historical_token_transfers_query, filtered_query) do
    from(historical_tt in subquery(historical_token_transfers_query),
      inner_join: tt in subquery(filtered_query),
      on:
        tt.token_contract_address_hash == historical_tt.token_contract_address_hash and
          tt.block_number == historical_tt.block_number and
          fragment("? @> ARRAY[?::decimal]", tt.token_ids, historical_tt.token_id),
      select: %{
        token_contract_address_hash: tt.token_contract_address_hash,
        token_id: historical_tt.token_id,
        log_index: max(tt.log_index),
        block_number: tt.block_number
      },
      group_by: [tt.token_contract_address_hash, historical_tt.token_id, tt.block_number]
    )
  end

  defp derived_token_transfers_query(refs_to_token_transfers, filtered_query) do
    from(tt in filtered_query,
      inner_join: tt_1 in subquery(refs_to_token_transfers),
      on:
        tt_1.log_index == tt.log_index and tt_1.block_number == tt.block_number and
          tt_1.token_contract_address_hash == tt.token_contract_address_hash and
          fragment("? @> ARRAY[?::decimal]", tt.token_ids, tt_1.token_id),
      select: %{
        token_contract_address_hash: tt.token_contract_address_hash,
        token_id: tt_1.token_id,
        to_address_hash: tt.to_address_hash,
        block_number: tt.block_number,
        log_index: tt.log_index
      }
    )
  end

  defp token_instances_on_conflict do
    from(
      token_instance in Instance,
      update: [
        set: [
          metadata: token_instance.metadata,
          error: token_instance.error,
          owner_updated_at_block: fragment("EXCLUDED.owner_updated_at_block"),
          owner_updated_at_log_index: fragment("EXCLUDED.owner_updated_at_log_index"),
          owner_address_hash: fragment("EXCLUDED.owner_address_hash"),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", token_instance.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", token_instance.updated_at)
        ]
      ]
    )
  end

  # `block_rewards` are linked to `blocks.hash`, but fetched by `blocks.number`, so when a block with the same number is
  # inserted, the old block rewards need to be deleted, so that the old and new rewards aren't combined.
  defp delete_rewards(repo, blocks_changes, %{timeout: timeout}) do
    {hashes, numbers} =
      Enum.reduce(blocks_changes, {[], []}, fn
        %{consensus: false, hash: hash}, {acc_hashes, acc_numbers} ->
          {[hash | acc_hashes], acc_numbers}

        %{consensus: true, number: number}, {acc_hashes, acc_numbers} ->
          {acc_hashes, [number | acc_numbers]}
      end)

    query =
      from(reward in Reward,
        inner_join: block in assoc(reward, :block),
        where: block.hash in ^hashes or block.number in ^numbers,
        # Enforce Reward ShareLocks order (see docs: sharelocks.md)
        order_by: [asc: :address_hash, asc: :address_type, asc: :block_hash],
        # acquire locks for `reward`s only
        lock: fragment("FOR UPDATE OF ?", reward)
      )

    delete_query =
      from(r in Reward,
        join: s in subquery(query),
        on:
          r.address_hash == s.address_hash and
            r.address_type == s.address_type and
            r.block_hash == s.block_hash
      )

    try do
      {count, nil} = repo.delete_all(delete_query, timeout: timeout)

      {:ok, count}
    rescue
      postgrex_error in Postgrex.Error ->
        {:error, %{exception: postgrex_error, blocks_changes: blocks_changes}}
    end
  end

  defp update_block_second_degree_relations(repo, uncle_hashes, %{
         timeout: timeout,
         timestamps: %{updated_at: updated_at}
       })
       when is_list(uncle_hashes) do
    query =
      from(
        bsdr in Block.SecondDegreeRelation,
        where: bsdr.uncle_hash in ^uncle_hashes,
        # Enforce SeconDegreeRelation ShareLocks order (see docs: sharelocks.md)
        order_by: [asc: :nephew_hash, asc: :uncle_hash],
        lock: "FOR NO KEY UPDATE"
      )

    update_query =
      from(
        b in Block.SecondDegreeRelation,
        join: s in subquery(query),
        on: b.nephew_hash == s.nephew_hash and b.uncle_hash == s.uncle_hash,
        update: [set: [uncle_fetched_at: ^updated_at]],
        select: map(b, [:nephew_hash, :uncle_hash, :index])
      )

    try do
      {_, result} = repo.update_all(update_query, [], timeout: timeout)

      {:ok, result}
    rescue
      postgrex_error in Postgrex.Error ->
        {:error, %{exception: postgrex_error, uncle_hashes: uncle_hashes}}
    end
  end

  defp where_forked(blocks_changes) when is_list(blocks_changes) do
    initial = from(t in Transaction, where: false)

    Enum.reduce(blocks_changes, initial, fn %{consensus: consensus, hash: hash, number: number}, acc ->
      if consensus do
        from(transaction in acc, or_where: transaction.block_hash != ^hash and transaction.block_number == ^number)
      else
        from(transaction in acc, or_where: transaction.block_hash == ^hash and transaction.block_number == ^number)
      end
    end)
  end

  defp where_invalid_neighbor(blocks_changes) when is_list(blocks_changes) do
    initial = from(b in Block, where: false)

    invalid_neighbors_query =
      Enum.reduce(blocks_changes, initial, fn %{
                                                consensus: consensus,
                                                hash: hash,
                                                parent_hash: parent_hash,
                                                number: number
                                              },
                                              acc ->
        previous_block_number = BlockNumberHelper.previous_block_number(number)
        next_block_number = BlockNumberHelper.next_block_number(number)

        if consensus do
          from(
            block in acc,
            or_where: block.number == ^previous_block_number and block.hash != ^parent_hash,
            or_where: block.number == ^next_block_number and block.parent_hash != ^hash
          )
        else
          acc
        end
      end)

    where(invalid_neighbors_query, [block], block.consensus)
  end

  defp celo_delete_epoch_rewards(_repo, [], _options), do: {:ok, []}

  defp celo_delete_epoch_rewards(repo, non_consensus_blocks, %{timeout: timeout}) do
    non_consensus_block_hashes = Enum.map(non_consensus_blocks, fn {_number, hash} -> hash end)

    ordered_query =
      from(epoch in CeloEpoch,
        where:
          epoch.start_processing_block_hash in ^non_consensus_block_hashes or
            epoch.end_processing_block_hash in ^non_consensus_block_hashes,
        # Enforce Epoch ShareLocks order (see docs: sharelocks.md)
        order_by: epoch.number,
        lock: "FOR UPDATE"
      )

    repo.all(ordered_query, timeout: timeout)

    epoch_rewards_query =
      from(reward in CeloEpochReward,
        join: epoch in subquery(ordered_query),
        on: reward.epoch_number == epoch.number
      )

    election_rewards_query =
      from(reward in CeloElectionReward,
        join: epoch in subquery(ordered_query),
        on: reward.epoch_number == epoch.number
      )

    aggregated_election_rewards_query =
      from(reward in CeloAggregatedElectionReward,
        join: epoch in subquery(ordered_query),
        on: reward.epoch_number == epoch.number
      )

    repo.delete_all(epoch_rewards_query, timeout: timeout)
    repo.delete_all(election_rewards_query, timeout: timeout)
    repo.delete_all(aggregated_election_rewards_query, timeout: timeout)

    {_count, updated_epochs} =
      repo.update_all(
        from(epoch in CeloEpoch,
          join: ordered_epoch in subquery(ordered_query),
          on: epoch.number == ordered_epoch.number,
          select: epoch
        ),
        [set: [fetched?: false]],
        timeout: timeout
      )

    {:ok, updated_epochs}
  end
end
