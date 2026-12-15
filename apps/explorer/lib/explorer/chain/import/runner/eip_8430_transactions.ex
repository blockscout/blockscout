# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.EIP8430Transactions do
  @moduledoc """
  Bulk imports `t:Explorer.Chain.EIP8430Transaction.t/0`.

  The block import uses the default `on_conflict`, which replaces the row. Thus the row of a
  mined transaction gets the receipt values, also if the row was written for the pending
  transaction before.

  `Indexer.Fetcher.PendingTransaction` imports the rows of pending transactions with
  `on_conflict: :nothing`. Such a row has no receipt values, and it does not replace the row of
  a mined transaction.

  A reorg changes the transactions of a lost block to pending transactions. The receipt values
  of their rows belong to the lost block, so `clear_receipt_values/3` sets them to `NULL` in
  the same database transaction. The next block import of such a transaction sets the values
  again through the default `on_conflict`.
  """

  require Ecto.Query

  import Ecto.Query, only: [from: 2]

  alias Ecto.{Changeset, Multi, Repo}
  alias Explorer.Chain.{EIP8430Transaction, Hash, Import}
  alias Explorer.Prometheus.Instrumenter

  @behaviour Import.Runner

  # milliseconds
  @timeout 60_000

  @type imported :: [EIP8430Transaction.t()]

  @impl Import.Runner
  def ecto_schema_module, do: EIP8430Transaction

  @impl Import.Runner
  def option_key, do: :eip_8430_transactions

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

    Multi.run(multi, :eip_8430_transactions, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn -> insert(repo, changes_list, insert_options) end,
        :block_referencing,
        :eip_8430_transactions,
        :eip_8430_transactions
      )
    end)
  end

  @impl Import.Runner
  def timeout, do: @timeout

  @doc """
    Sets the receipt values to `NULL` in the rows of the given transactions.

    The receipt values are `resolved_payer_address_hash` and `committed_phases_count`. The
    runners of blocks and transactions call this function for the transactions that a reorg
    changed to pending transactions. The other columns of a row stay, because they come from
    the signed transaction and not from the receipt.

    The function locks the rows in the order of `transaction_hash`, the same order as `run/3`
    uses. It changes only a row that has a receipt value, and it sends no query for an empty
    list.

    ## Parameters
    - `repo`: The repo of the import. With the repo of an `Ecto.Multi` step, the update is in
      the same database transaction as the update of `transactions`.
    - `transaction_hashes`: The hashes of the transactions that became pending.
    - `options`: The `timeout` of the query and the `updated_at` value for the changed rows.

    ## Returns
    - `{count, nil}`, where `count` is the number of the changed rows.
  """
  @spec clear_receipt_values(Repo.t(), [Hash.Full.t()], %{
          required(:timeout) => timeout(),
          required(:updated_at) => DateTime.t()
        }) :: {non_neg_integer(), nil}
  def clear_receipt_values(_repo, [], _options), do: {0, nil}

  def clear_receipt_values(repo, transaction_hashes, %{timeout: timeout, updated_at: updated_at})
      when is_list(transaction_hashes) do
    rows_with_receipt_values =
      from(
        eip_8430_transaction in EIP8430Transaction,
        where: eip_8430_transaction.transaction_hash in ^transaction_hashes,
        where:
          not is_nil(eip_8430_transaction.resolved_payer_address_hash) or
            not is_nil(eip_8430_transaction.committed_phases_count),
        select: %{transaction_hash: eip_8430_transaction.transaction_hash},
        # Enforce EIP8430Transaction ShareLocks order (see docs: sharelocks.md)
        order_by: [asc: eip_8430_transaction.transaction_hash],
        lock: "FOR NO KEY UPDATE"
      )

    repo.update_all(
      from(
        eip_8430_transaction in EIP8430Transaction,
        join: locked_row in subquery(rows_with_receipt_values),
        on: eip_8430_transaction.transaction_hash == locked_row.transaction_hash
      ),
      [set: [resolved_payer_address_hash: nil, committed_phases_count: nil, updated_at: updated_at]],
      timeout: timeout
    )
  end

  @spec insert(Repo.t(), [map()], %{
          optional(:on_conflict) => Import.Runner.on_conflict(),
          required(:timeout) => timeout,
          required(:timestamps) => Import.timestamps()
        }) ::
          {:ok, [EIP8430Transaction.t()]}
          | {:error, [Changeset.t()]}
  defp insert(repo, changes_list, %{timeout: timeout, timestamps: timestamps} = options) when is_list(changes_list) do
    on_conflict = Map.get_lazy(options, :on_conflict, &default_on_conflict/0)

    # Enforce EIP8430Transaction ShareLocks order (see docs: sharelocks.md).
    # A node can return the same transaction twice in one block. Two rows with the same key in
    # one `INSERT ... ON CONFLICT DO UPDATE` make Postgres stop with an error.
    ordered_changes_list =
      changes_list
      |> Enum.sort_by(& &1.transaction_hash)
      |> Enum.uniq_by(& &1.transaction_hash)

    {:ok, _} =
      Import.insert_changes_list(
        repo,
        ordered_changes_list,
        for: EIP8430Transaction,
        on_conflict: on_conflict,
        conflict_target: [:transaction_hash],
        returning: true,
        timeout: timeout,
        timestamps: timestamps
      )
  end

  defp default_on_conflict do
    from(
      eip_8430_transaction in EIP8430Transaction,
      update: [
        set: [
          has_named_sender: fragment("EXCLUDED.has_named_sender"),
          nonce_key: fragment("EXCLUDED.nonce_key"),
          valid_after: fragment("EXCLUDED.valid_after"),
          valid_before: fragment("EXCLUDED.valid_before"),
          metadata: fragment("EXCLUDED.metadata"),
          payer_type: fragment("EXCLUDED.payer_type"),
          payer: fragment("EXCLUDED.payer"),
          sender_auth: fragment("EXCLUDED.sender_auth"),
          payer_auth: fragment("EXCLUDED.payer_auth"),
          account_changes: fragment("EXCLUDED.account_changes"),
          resolved_payer_address_hash: fragment("EXCLUDED.resolved_payer_address_hash"),
          committed_phases_count: fragment("EXCLUDED.committed_phases_count"),
          inserted_at: fragment("LEAST(?, EXCLUDED.inserted_at)", eip_8430_transaction.inserted_at),
          updated_at: fragment("GREATEST(?, EXCLUDED.updated_at)", eip_8430_transaction.updated_at)
        ]
      ],
      where:
        fragment(
          "(EXCLUDED.has_named_sender, EXCLUDED.nonce_key, EXCLUDED.valid_after, EXCLUDED.valid_before, EXCLUDED.metadata, EXCLUDED.payer_type, EXCLUDED.payer, EXCLUDED.sender_auth, EXCLUDED.payer_auth, EXCLUDED.account_changes, EXCLUDED.resolved_payer_address_hash, EXCLUDED.committed_phases_count) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
          eip_8430_transaction.has_named_sender,
          eip_8430_transaction.nonce_key,
          eip_8430_transaction.valid_after,
          eip_8430_transaction.valid_before,
          eip_8430_transaction.metadata,
          eip_8430_transaction.payer_type,
          eip_8430_transaction.payer,
          eip_8430_transaction.sender_auth,
          eip_8430_transaction.payer_auth,
          eip_8430_transaction.account_changes,
          eip_8430_transaction.resolved_payer_address_hash,
          eip_8430_transaction.committed_phases_count
        )
    )
  end
end
