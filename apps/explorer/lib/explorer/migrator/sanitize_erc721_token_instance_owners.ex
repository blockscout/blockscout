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

  alias Explorer.Chain
  alias Explorer.Chain.{Hash, Token, TokenTransfer}
  alias Explorer.Chain.Token.Instance
  alias Explorer.Migrator.{FillingMigration, TokenTransferBlockConsensus}
  alias Explorer.Repo

  @migration_name "sanitize_erc_721_token_instance_owners"

  @impl FillingMigration
  def migration_name, do: @migration_name

  @impl FillingMigration
  def dependent_from_migrations, do: [TokenTransferBlockConsensus.migration_name()]

  @impl FillingMigration
  def unprocessed_data_query(state) do
    from(
      instance in Instance,
      join: token in Token,
      on: token.contract_address_hash == instance.token_contract_address_hash,
      where: token.type == "ERC-721",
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
    params =
      identifiers
      |> outdated_owners_query()
      |> Repo.all(timeout: :infinity)

    if params != [] do
      # the default on_conflict of the token instances runner moves the owner forward only
      {:ok, _} = Chain.import(%{token_instances: %{params: params}, timeout: :infinity})
    end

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
        type(^Decimal.new(token_id), :decimal)
      )
    )
  end

  defp after_last_processed(_state), do: dynamic(true)

  # Returns the latest consensus transfer of every given instance whose owner
  # points to an older transfer (or is not set).
  defp outdated_owners_query(identifiers) do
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
          log_index: token_transfer.log_index
        }
      )

    from(
      pair in fragment(
        "SELECT * FROM unnest(?, ?) AS pair(token_contract_address_hash, token_id)",
        type(^token_contract_address_hashes, {:array, Hash.Address}),
        type(^token_ids, {:array, :decimal})
      ),
      as: :pair,
      inner_lateral_join: token_transfer in subquery(transfers_query),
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
      distinct: [instance.token_contract_address_hash, instance.token_id],
      order_by: [desc: token_transfer.block_number, desc: token_transfer.log_index],
      select: %{
        token_contract_address_hash: instance.token_contract_address_hash,
        token_id: instance.token_id,
        owner_address_hash: token_transfer.to_address_hash,
        owner_updated_at_block: token_transfer.block_number,
        owner_updated_at_log_index: token_transfer.log_index
      }
    )
  end
end
