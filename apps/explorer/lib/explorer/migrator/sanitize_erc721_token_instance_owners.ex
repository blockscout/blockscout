# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeErc721TokenInstanceOwners do
  @moduledoc """
  Sets the owner of ERC-721 token instances to the recipient of their latest
  consensus transfer when the stored owner points to an older transfer.

  Such owners were left by block re-imports that wrote the owner of an instance
  with `NULL` owner from an old transfer, while newer transfers were already
  indexed, see https://github.com/blockscout/blockscout/issues/9188.
  """

  use Explorer.Migrator.FillingMigration

  import Ecto.Query

  alias Ecto.Multi
  alias Explorer.Chain.{Block, Hash, Import, Token, TokenTransfer}
  alias Explorer.Chain.Import.Runner.TokenInstances
  alias Explorer.Chain.Token.Instance
  alias Explorer.{Helper, Repo}
  alias Explorer.Migrator.{FillingMigration, TokenTransferBlockConsensus}

  @migration_name "sanitize_erc_721_token_instance_owners"
  # the latest transfer of an instance and the previous ones to fall back to when
  # its block has lost consensus
  @transfers_per_instance 10

  @impl FillingMigration
  def migration_name, do: @migration_name

  @impl FillingMigration
  def dependent_from_migrations, do: [TokenTransferBlockConsensus.migration_name()]

  @impl FillingMigration
  def unprocessed_data_query(state) do
    # `OFFSET 0` keeps the token a lookup by the instance: a plain join can be
    # planned to read all the tokens before the saved position or to sort all the
    # instances after it, and that would be repeated for every batch
    token_query =
      from(
        token in Token,
        where: token.contract_address_hash == parent_as(:instance).token_contract_address_hash,
        where: token.type == "ERC-721",
        offset: 0,
        select: %{type: token.type}
      )

    from(
      instance in Instance,
      as: :instance,
      inner_lateral_join: token in subquery(token_query),
      on: true,
      where: ^after_last_processed(state),
      order_by: [asc: instance.token_contract_address_hash, asc: instance.token_id],
      select: {instance.token_contract_address_hash, instance.token_id}
    )
  end

  @impl FillingMigration
  def last_unprocessed_identifiers(state) do
    limit = batch_size() * concurrency()

    identifiers =
      state
      |> unprocessed_data_query()
      |> limit(^limit)
      |> Repo.all(timeout: :infinity)

    new_state =
      case List.last(identifiers) do
        nil ->
          state

        {token_contract_address_hash, token_id} ->
          %{
            "token_contract_address_hash" => to_string(token_contract_address_hash),
            "token_id" => Decimal.to_string(token_id, :normal)
          }
      end

    {identifiers, new_state}
  end

  @impl FillingMigration
  def update_batch(identifiers) do
    {:ok, _} =
      Multi.new()
      |> Multi.run(:owners, fn repo, _ ->
        owners =
          identifiers
          |> newer_transfers_query()
          |> repo.all(timeout: :infinity)
          |> keep_consensus_transfers(repo)
          |> latest_transfers()

        {:ok, owners}
      end)
      # the owners are written in the same transaction as the blocks are locked,
      # so not by `Chain.import/1`, which runs its own transactions; the default
      # on_conflict of the token instances runner moves the owner forward only
      |> Multi.run(:token_instances, fn
        _repo, %{owners: []} ->
          {:ok, []}

        repo, %{owners: owners} ->
          TokenInstances.insert(repo, owners, %{timeout: :infinity, timestamps: Import.timestamps()})
      end)
      |> Repo.transaction(timeout: :infinity)

    # the checked instances are the processed elements, so the timeout between
    # batches applies to the batches without outdated owners as well
    Enum.count(identifiers)
  end

  @impl FillingMigration
  def update_cache, do: :ok

  defp after_last_processed(%{
         "token_contract_address_hash" => token_contract_address_hash_string,
         "token_id" => token_id
       }) do
    {:ok, token_contract_address_hash} = Hash.Address.cast(token_contract_address_hash_string)

    dynamic(
      [instance],
      fragment(
        "(?, ?) > (?, ?)",
        instance.token_contract_address_hash,
        instance.token_id,
        type(^token_contract_address_hash, Hash.Address),
        type(^Helper.string_to_decimal!(token_id), :decimal)
      )
    )
  end

  defp after_last_processed(_state), do: dynamic(true)

  # Locks the blocks of the selected transfers in the order of the blocks import
  # runner, which locks them `FOR NO KEY UPDATE` when they lose consensus, so a
  # reorg can't take the transfers out of consensus until the owners are written:
  # the transfers whose blocks have already lost consensus are skipped, and a
  # later reorg rolls the written owners back by itself.
  defp keep_consensus_transfers([], _repo), do: []

  defp keep_consensus_transfers(params, repo) do
    block_hashes = params |> Enum.map(& &1.block_hash) |> Enum.uniq()

    consensus_block_hashes =
      from(
        block in Block,
        where: block.hash in ^block_hashes and block.consensus,
        select: block.hash,
        # Enforce Block ShareLocks order (see docs: sharelocks.md)
        order_by: [asc: block.hash],
        lock: "FOR SHARE"
      )
      |> repo.all(timeout: :infinity)
      |> MapSet.new()

    params
    |> Enum.filter(&MapSet.member?(consensus_block_hashes, &1.block_hash))
    |> Enum.map(&Map.delete(&1, :block_hash))
  end

  defp latest_transfers(params) do
    params
    |> Enum.group_by(&{&1.token_contract_address_hash, &1.token_id})
    |> Enum.map(fn {_instance, instance_params} ->
      Enum.max_by(instance_params, &{&1.owner_updated_at_block, &1.owner_updated_at_log_index})
    end)
  end

  # Returns the latest consensus transfers of every given instance that are newer
  # than its owner (or just the latest ones when the owner is not set). Not only
  # one transfer: when its block loses consensus before it is locked, the owner
  # is moved to the latest of the remaining ones. Not all of them either: they
  # are loaded into memory and their blocks are locked.
  defp newer_transfers_query(identifiers) do
    {token_contract_address_hashes, token_ids} = Enum.unzip(identifiers)

    # `OFFSET 0` keeps the subquery from being pulled up into the outer query,
    # so it is planned as a lookup of a single (token, token id) pair, which is
    # served by the GIN index over (token_contract_address_hash, token_ids)
    transfers_query =
      from(
        token_transfer in TokenTransfer,
        where: token_transfer.block_consensus,
        where: token_transfer.token_contract_address_hash == parent_as(:pair).token_contract_address_hash,
        where: fragment("? @> ARRAY[?]", token_transfer.token_ids, parent_as(:pair).token_id),
        offset: 0,
        select: %{
          to_address_hash: token_transfer.to_address_hash,
          block_number: token_transfer.block_number,
          block_hash: token_transfer.block_hash,
          log_index: token_transfer.log_index
        }
      )

    # sorted outside the lookup: otherwise the planner could walk all the
    # transfers of the token by block number instead of using the GIN index
    latest_transfers_query =
      from(
        token_transfer in subquery(transfers_query),
        order_by: [desc: token_transfer.block_number, desc: token_transfer.log_index],
        limit: @transfers_per_instance
      )

    from(
      pair in fragment(
        "SELECT * FROM unnest(?, ?) AS pair(token_contract_address_hash, token_id)",
        type(^token_contract_address_hashes, {:array, Hash.Address}),
        type(^token_ids, {:array, :decimal})
      ),
      as: :pair,
      inner_lateral_join: token_transfer in subquery(latest_transfers_query),
      on: true,
      join: instance in Instance,
      on:
        instance.token_contract_address_hash == pair.token_contract_address_hash and
          instance.token_id == pair.token_id,
      where:
        is_nil(instance.owner_address_hash) or is_nil(instance.owner_updated_at_block) or
          fragment(
            "(?, ?) < (?, ?)",
            instance.owner_updated_at_block,
            instance.owner_updated_at_log_index,
            token_transfer.block_number,
            token_transfer.log_index
          ),
      select: %{
        token_contract_address_hash: instance.token_contract_address_hash,
        token_id: instance.token_id,
        owner_address_hash: token_transfer.to_address_hash,
        owner_updated_at_block: token_transfer.block_number,
        owner_updated_at_log_index: token_transfer.log_index,
        block_hash: token_transfer.block_hash
      }
    )
  end
end
