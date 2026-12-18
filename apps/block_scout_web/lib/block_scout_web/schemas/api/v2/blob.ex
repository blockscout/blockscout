# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.Blob do
  @moduledoc "OpenAPI schema for Blob responses."

  require OpenApiSpex
  alias BlockScoutWeb.Schemas.API.V2.General
  alias BlockScoutWeb.Schemas.Helper

  OpenApiSpex.schema(%{
    type: :object,
    properties: %{
      blob_data:
        Helper.describe_inline(
          General.HexDataNullable.schema(),
          "Blob content. Null when the blob is referenced by a transaction but its content has not been fetched yet."
        ),
      hash: General.FullHash,
      kzg_commitment:
        Helper.describe_inline(
          General.HexDataNullable.schema(),
          "KZG commitment of the blob. Null when the blob content has not been fetched yet."
        ),
      kzg_proof:
        Helper.describe_inline(
          General.HexDataNullable.schema(),
          "KZG proof of the blob. Null when the blob content has not been fetched yet or the source it was fetched from does not provide proofs."
        )
    },
    required: [:blob_data, :hash, :kzg_commitment, :kzg_proof],
    additionalProperties: false
  })
end
