# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.Runner.TokenTransfers do
  @moduledoc """
  Bulk imports `t:Explorer.Chain.TokenTransfer.t/0`.
  """

  use Utils.RuntimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  require Ecto.Query

  import Ecto.Query, only: [dynamic: 1, dynamic: 2, from: 2]

  alias Ecto.{Changeset, Multi, Repo}
  alias Explorer.Chain.{Import, TokenTransfer}
  alias Explorer.Chain.Import.Runner.Helper
  alias Explorer.Chain.Token.Erc404
  alias Explorer.Prometheus.Instrumenter

  @behaviour Import.Runner

  # milliseconds
  @timeout 60_000

  @type imported :: [TokenTransfer.t()]

  @impl Import.Runner
  def ecto_schema_module, do: TokenTransfer

  @impl Import.Runner
  def option_key, do: :token_transfers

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

    Multi.run(multi, :token_transfers, fn repo, _ ->
      Instrumenter.block_import_stage_runner(
        fn ->
          # token transfers of a block that lost consensus after its import must not be inserted, see the helper docs
          consensus_changes_list =
            repo
            |> Helper.reject_changes_of_non_consensus_blocks(changes_list, insert_options, "token transfers")
            |> then(&Erc404.normalize_imported_token_transfers(repo, &1))

          insert(repo, consensus_changes_list, insert_options)
        end,
        :block_referencing,
        :token_transfers,
        :token_transfers
      )
    end)
  end

  @impl Import.Runner
  def timeout, do: @timeout

  @spec insert(Repo.t(), [map()], %{required(:timeout) => timeout(), required(:timestamps) => Import.timestamps()}) ::
          {:ok, [TokenTransfer.t()]}
          | {:error, [Changeset.t()]}
  def insert(repo, changes_list, %{timeout: timeout, timestamps: timestamps} = options) when is_list(changes_list) do
    on_conflict = Map.get_lazy(options, :on_conflict, &default_on_conflict/0)

    # Enforce TokenTransfer ShareLocks order (see docs: sharelocks.md)

    {ordered_changes_list, conflict_target} =
      case chain_identity() do
        {:optimism, :celo} ->
          {
            Enum.sort_by(changes_list, &{&1.block_hash, &1.log_index}),
            [:log_index, :block_hash]
          }

        _ ->
          {
            Enum.sort_by(changes_list, &{&1.transaction_hash, &1.block_hash, &1.log_index}),
            [:transaction_hash, :log_index, :block_hash]
          }
      end

    {:ok, inserted} =
      Import.insert_changes_list(
        repo,
        ordered_changes_list,
        conflict_target: conflict_target,
        on_conflict: on_conflict,
        for: TokenTransfer,
        returning: true,
        timeout: timeout,
        timestamps: timestamps
      )

    {:ok, inserted}
  end

  defp default_on_conflict do
    base_fields = [
      # Don't update `block_hash` and `log_index` as they are part of the composite primary key and used for the conflict target
      amount: dynamic(fragment("EXCLUDED.amount")),
      amounts: dynamic(fragment("EXCLUDED.amounts")),
      from_address_hash: dynamic(fragment("EXCLUDED.from_address_hash")),
      to_address_hash: dynamic(fragment("EXCLUDED.to_address_hash")),
      token_contract_address_hash: dynamic(fragment("EXCLUDED.token_contract_address_hash")),
      token_ids: dynamic(fragment("EXCLUDED.token_ids")),
      token_type: dynamic(fragment("EXCLUDED.token_type")),
      block_consensus: dynamic(fragment("EXCLUDED.block_consensus")),
      inserted_at: dynamic([token_transfer], fragment("LEAST(?, EXCLUDED.inserted_at)", token_transfer.inserted_at)),
      updated_at: dynamic([token_transfer], fragment("GREATEST(?, EXCLUDED.updated_at)", token_transfer.updated_at))
    ]

    base_condition =
      dynamic(
        [token_transfer],
        fragment(
          "(EXCLUDED.amount, EXCLUDED.amounts, EXCLUDED.from_address_hash, EXCLUDED.to_address_hash, EXCLUDED.token_contract_address_hash, EXCLUDED.token_ids, EXCLUDED.token_type, EXCLUDED.block_consensus) IS DISTINCT FROM (?, ?, ?, ?, ?, ?, ?, ?)",
          token_transfer.amount,
          token_transfer.amounts,
          token_transfer.from_address_hash,
          token_transfer.to_address_hash,
          token_transfer.token_contract_address_hash,
          token_transfer.token_ids,
          token_transfer.token_type,
          token_transfer.block_consensus
        )
      )

    {fields, condition} =
      case on_conflict_chain_identity_extension(chain_identity()) do
        {extension_fields, extension_condition} ->
          {base_fields ++ extension_fields, dynamic(^base_condition or ^extension_condition)}

        nil ->
          {base_fields, base_condition}
      end

    from(
      token_transfer in TokenTransfer,
      update: ^[set: fields],
      where: ^condition
    )
  end

  # On Celo `transaction_hash` is not a part of the conflict target (see `insert/3`), so it is
  # updated there. On the other chains it is, and it must not be updated.
  defp on_conflict_chain_identity_extension({:optimism, :celo}) do
    {
      [
        transaction_hash: dynamic(fragment("EXCLUDED.transaction_hash"))
      ],
      dynamic(
        [token_transfer],
        fragment("EXCLUDED.transaction_hash IS DISTINCT FROM ?", token_transfer.transaction_hash)
      )
    }
  end

  defp on_conflict_chain_identity_extension(_), do: nil
end
