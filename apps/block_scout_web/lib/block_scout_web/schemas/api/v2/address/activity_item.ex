# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.Address.ActivityItem do
  @moduledoc """
  This module defines the schema for an item of the address activity feed.
  """
  require OpenApiSpex

  alias BlockScoutWeb.Schemas.API.V2.{InternalTransaction, TokenTransfer, Transaction}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AddressActivityItem",
    description: "Item of the address activity feed. Structure varies by `type`.",
    type: :object,
    oneOf: [
      %Schema{
        type: :object,
        description:
          "Transaction sent by the address, successful or failed. Its `token_transfers` has the first token transfers from or to the address only.",
        properties: %{
          type: %Schema{type: :string, enum: ["transaction"]},
          transaction: Transaction,
          summary: %Schema{
            allOf: [Transaction.Summary],
            nullable: true,
            description:
              "Human-readable summary of the transaction from the transaction interpreter, in the same format as `/api/v2/transactions/{transaction_hash_param}/summary` returns. Null when the transaction is not successful, or the interpreter is disabled or failed."
          }
        },
        required: [:type, :transaction, :summary],
        additionalProperties: false
      },
      %Schema{
        type: :object,
        description:
          "Successful call of `execTransaction` to the Safe account, sent by its owner or by another account on behalf of the owners. The call made by the Safe account may still have failed. Its `token_transfers` has the first token transfers from or to the Safe account only. Internal transactions of the Safe account are returned as separate items, while a native coin value the call sends to it is not.",
        properties: %{
          type: %Schema{type: :string, enum: ["safe_transaction"]},
          transaction: Transaction,
          summary: %Schema{
            allOf: [Transaction.Summary],
            nullable: true,
            description:
              "Human-readable summary of the transaction from the transaction interpreter, in the same format as `/api/v2/transactions/{transaction_hash_param}/summary` returns. Null when the interpreter is disabled or failed."
          }
        },
        required: [:type, :transaction, :summary],
        additionalProperties: false
      },
      %Schema{
        type: :object,
        description: "Successful transaction with a positive native coin value received by the address.",
        properties: %{
          type: %Schema{type: :string, enum: ["coin_transfer"]},
          transaction: Transaction
        },
        required: [:type, :transaction],
        additionalProperties: false
      },
      %Schema{
        type: :object,
        description: "Token transfer from or to the address.",
        properties: %{
          type: %Schema{type: :string, enum: ["token_transfer"]},
          token_transfer: TokenTransfer
        },
        required: [:type, :token_transfer],
        additionalProperties: false
      },
      %Schema{
        type: :object,
        description:
          "Successful internal transaction with a positive native coin value from or to the address, in a successful transaction.",
        properties: %{
          type: %Schema{type: :string, enum: ["internal_transaction"]},
          internal_transaction: InternalTransaction
        },
        required: [:type, :internal_transaction],
        additionalProperties: false
      }
    ]
  })
end
