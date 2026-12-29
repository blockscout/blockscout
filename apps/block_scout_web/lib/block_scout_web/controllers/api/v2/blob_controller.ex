# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.BlobController do
  use BlockScoutWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias BlockScoutWeb.Schemas.API.V2.ErrorResponses.NotFoundResponse
  alias Explorer.Chain
  alias Explorer.Chain.Beacon.{Blob, Reader}
  alias OpenApiSpex.Parameter

  action_fallback(BlockScoutWeb.API.V2.FallbackController)

  plug(OpenApiSpex.Plug.CastAndValidate, json_render_error_v2: true)

  tags(["blobs"])

  operation :blob,
    summary: "Get a blob by its versioned hash",
    description:
      "Retrieves an EIP-4844 blob together with the transactions that carry it (Ethereum only). " <>
        "A blob that is referenced by a transaction but whose content has not been fetched yet is returned with null content fields.",
    parameters: [
      %Parameter{
        name: :blob_hash_param,
        in: :path,
        schema: Schemas.General.FullHash,
        required: true,
        description: "Blob versioned hash in the path"
      }
      | base_params()
    ],
    responses: [
      ok: {"Blob with the transactions that carry it.", "application/json", Schemas.Blob.Detailed},
      not_found: NotFoundResponse.response(),
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/blobs/:blob_hash_param` endpoint.
  """
  @spec blob(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def blob(conn, %{blob_hash_param: blob_hash_string} = _params) do
    with {:format, {:ok, blob_hash}} <- {:format, Chain.string_to_full_hash(blob_hash_string)} do
      transaction_hashes = Reader.blob_hash_to_transactions(blob_hash, api?: true)

      {status, blob} =
        case Reader.blob(blob_hash, true, api?: true) do
          {:ok, blob} -> {:ok, blob}
          {:error, :not_found} -> {:pending, %Blob{hash: blob_hash}}
        end

      if Enum.empty?(transaction_hashes) and status == :pending do
        {:error, :not_found}
      else
        conn
        |> put_status(200)
        |> render(:blob, %{blob: blob, transaction_hashes: transaction_hashes})
      end
    end
  end
end
