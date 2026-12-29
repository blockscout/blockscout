# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.SanitizeSourcifyConstructorArguments do
  @moduledoc """
  Removes extra leading bytes from `constructor_arguments` of the smart contracts
  verified via Sourcify.

  Everything following the CBOR metadata in the creation bytecode used to be stored
  as constructor arguments, including the data used only by the constructor (e.g.
  long string literals), which the compiler places before the arguments.

  The arguments are parsed again with
  `Explorer.SmartContract.Solidity.Verifier.parse_constructor_arguments_for_sourcify_contract/3`
  and are replaced only if the result is a strictly shorter suffix of the stored
  value. The contracts whose sources came from eth-bytecode-db are processed too:
  Sourcify may return no arguments for them, in which case they were parsed on our
  side as well. The arguments which did come from Sourcify are canonically encoded, so they are
  kept: the parser takes the longest suffix which can be decoded, and returns nothing
  if that suffix isn't canonical, instead of looking for a shorter one.

  The migration goes through the `smart_contracts` table once in the order of `id`,
  and the last processed `id` is kept in the migration state.
  """

  use Explorer.Migrator.FillingMigration

  import Ecto.Query

  alias Explorer.Chain.{Address, Data, SmartContract}
  alias Explorer.Migrator.FillingMigration
  alias Explorer.Repo
  alias Explorer.SmartContract.Solidity.Verifier

  require Logger

  @migration_name "sanitize_sourcify_constructor_arguments"

  @impl FillingMigration
  def migration_name, do: @migration_name

  # Candidates are filtered in `update_batch/1`, so that the number of rows read by
  # this query doesn't depend on how rare they are.
  @impl FillingMigration
  def last_unprocessed_identifiers(state) do
    limit = batch_size() * concurrency()
    last_id = state["last_id"] || 0

    ids =
      SmartContract
      |> where([smart_contract], smart_contract.id > ^last_id)
      |> order_by([smart_contract], asc: smart_contract.id)
      |> select([smart_contract], smart_contract.id)
      |> limit(^limit)
      |> Repo.all(timeout: :infinity)

    {ids, Map.put(state, "last_id", List.last(ids) || last_id)}
  end

  @impl FillingMigration
  def unprocessed_data_query, do: nil

  @impl FillingMigration
  def update_batch(ids) do
    SmartContract
    |> join(:inner, [smart_contract], address in Address, on: address.hash == smart_contract.address_hash)
    |> where([smart_contract], smart_contract.id in ^ids)
    |> where([smart_contract], smart_contract.verified_via_sourcify == true)
    |> where([smart_contract], not is_nil(smart_contract.constructor_arguments))
    |> where([smart_contract], not is_nil(smart_contract.abi))
    |> select([smart_contract, address], %{
      id: smart_contract.id,
      address_hash: smart_contract.address_hash,
      abi: smart_contract.abi,
      constructor_arguments: smart_contract.constructor_arguments,
      contract_code: address.contract_code
    })
    |> Repo.all(timeout: :infinity)
    |> Enum.map(&sanitize/1)
    |> Enum.sum()
  end

  @impl FillingMigration
  def update_cache, do: :ok

  defp sanitize(%{constructor_arguments: %Data{bytes: stored}} = smart_contract) do
    with parsed when is_binary(parsed) <- parse(smart_contract),
         {:ok, %Data{bytes: arguments}} <- Data.cast("0x" <> parsed),
         true <- extra_leading_bytes?(stored, arguments) do
      replace_arguments(smart_contract, %Data{bytes: arguments})
    else
      _ -> 0
    end
  end

  # A contract with unexpected ABI or bytecode must not stop the migration
  defp parse(%{address_hash: address_hash, abi: abi, contract_code: contract_code}) do
    Verifier.parse_constructor_arguments_for_sourcify_contract(address_hash, abi, contract_code)
  rescue
    exception in [DBConnection.ConnectionError, Postgrex.Error] ->
      reraise exception, __STACKTRACE__

    exception ->
      Logger.warning(
        "Failed to parse constructor arguments of #{address_hash}: #{Exception.format(:error, exception, __STACKTRACE__)}"
      )

      nil
  end

  defp extra_leading_bytes?(stored, arguments) do
    extra_size = byte_size(stored) - byte_size(arguments)

    arguments != <<>> and extra_size > 0 and binary_part(stored, extra_size, byte_size(arguments)) == arguments
  end

  # The stored value is checked again in case the contract was re-verified in the meantime
  defp replace_arguments(%{id: id, address_hash: address_hash, constructor_arguments: stored}, arguments) do
    {count, _} =
      SmartContract
      |> where([smart_contract], smart_contract.id == ^id and smart_contract.constructor_arguments == ^stored)
      |> Repo.update_all([set: [constructor_arguments: arguments, updated_at: DateTime.utc_now()]], timeout: :infinity)

    if count > 0 do
      Logger.info("Constructor arguments of #{address_hash} are changed from #{stored} to #{arguments}")
    end

    count
  end
end
