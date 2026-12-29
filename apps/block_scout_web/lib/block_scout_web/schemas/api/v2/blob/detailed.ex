# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.Blob.Detailed do
  @moduledoc """
  This module defines the schema for blob response from /api/v2/blobs/:blob_hash_param.

  Extends `Blob` with: transaction_hashes.
  """
  require OpenApiSpex

  alias BlockScoutWeb.Schemas.API.V2.{Blob, General}
  alias BlockScoutWeb.Schemas.Helper
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(
    Blob.schema()
    |> Helper.extend_schema(
      title: "BlobDetailed",
      description: "Blob with the transactions that carry it.",
      properties: %{
        transaction_hashes: %Schema{
          type: :array,
          description:
            "Transactions that carry the blob, at most 10. Transactions from canonical blocks come first, then the most recent ones.",
          items: %Schema{
            type: :object,
            properties: %{
              block_consensus: %Schema{
                type: :boolean,
                description: "Whether the block that includes the transaction is part of the canonical chain."
              },
              transaction_hash: General.FullHash
            },
            required: [:block_consensus, :transaction_hash],
            additionalProperties: false
          }
        }
      },
      required: [:transaction_hashes]
    )
  )
end
