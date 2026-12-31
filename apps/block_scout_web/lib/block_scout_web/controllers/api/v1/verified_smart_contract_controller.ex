# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V1.VerifiedSmartContractController do
  use BlockScoutWeb, :controller

  alias Explorer.Chain.{Address, SmartContract}
  alias Explorer.Chain.Hash.Address, as: AddressHash
  alias Explorer.SmartContract.Solidity.Publisher
  alias Explorer.SmartContract.VerificationLimits

  plug(BlockScoutWeb.Plug.RateLimit, config_key: "smart-contract-verification")

  def create(conn, params) do
    with {:limits, :ok} <- {:limits, VerificationLimits.check_payload(params)},
         {:ok, hash} <- validate_address_hash(params["address_hash"]),
         :ok <- Address.check_address_exists(hash),
         {:contract, :not_found} <- {:contract, SmartContract.check_verified_smart_contract_exists(hash)} do
      external_libraries = fetch_external_libraries(params)

      case Publisher.publish(hash, params, external_libraries) do
        {:ok, _} ->
          send_resp(conn, :created, encode(%{status: :success}))

        {:error, changeset} ->
          send_resp(conn, :unprocessable_entity, encode(format_changeset_errors(changeset)))
      end
    else
      {:limits, {:error, reason}} ->
        send_resp(conn, :request_entity_too_large, encode(%{error: VerificationLimits.error_message(reason)}))

      :invalid_address ->
        send_resp(conn, :unprocessable_entity, encode(%{error: "address_hash is invalid"}))

      :not_found ->
        send_resp(conn, :unprocessable_entity, encode(%{error: "address is not found"}))

      {:contract, :ok} ->
        send_resp(
          conn,
          :unprocessable_entity,
          encode(%{error: "verified code already exists for this address"})
        )
    end
  end

  defp format_changeset_errors(changeset) do
    changeset.errors
    |> Enum.into(%{}, fn {field, {message, _}} ->
      {field, message}
    end)
  end

  defp validate_address_hash(address_hash) do
    case AddressHash.cast(address_hash) do
      {:ok, hash} -> {:ok, hash}
      :error -> :invalid_address
    end
  end

  defp encode(data) do
    Utils.JSON.encode!(data)
  end

  defp fetch_external_libraries(params) do
    keys =
      Enum.flat_map(1..Application.get_env(:block_scout_web, :contract)[:verification_max_libraries], fn i ->
        ["library#{i}_name", "library#{i}_address"]
      end)

    Map.take(params, keys)
  end
end
