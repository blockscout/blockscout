# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.Blackfort.Validator do
  @moduledoc """
  This module defines the schema for the Blackfort Validator struct.
  """
  require OpenApiSpex

  alias BlockScoutWeb.Schemas.API.V2.{Address, General}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "BlackfortValidator",
    description:
      "Validator on the Blackfort chain. The staking and slashing details are taken from the Blackfort validators service.",
    type: :object,
    properties: %{
      address: Address,
      name: %Schema{
        type: :string,
        nullable: true,
        description: "Display name of the validator."
      },
      commission: %Schema{
        type: :integer,
        minimum: 0,
        nullable: true,
        description: "Commission rate charged by the validator, in hundredths of a percent (`500` is 5%)."
      },
      self_bonded_amount: %Schema{
        type: :string,
        pattern: General.non_negative_integer_pattern(),
        nullable: true,
        description: "Amount staked by the validator itself, in the smallest unit of the native coin."
      },
      delegated_amount: %Schema{
        type: :string,
        pattern: General.non_negative_integer_pattern(),
        nullable: true,
        description: "Amount delegated to the validator by other accounts, in the smallest unit of the native coin."
      },
      slashing_status: %Schema{
        type: :object,
        description: "Slashing state of the validator.",
        properties: %{
          slashed: %Schema{type: :boolean, description: "Whether the validator has been slashed."},
          block_number: %Schema{
            type: :integer,
            minimum: 0,
            nullable: true,
            description: "Number of the block the validator was slashed at."
          },
          multiplier: %Schema{
            type: :integer,
            nullable: true,
            description: "Slashing multiplier applied to the validator."
          }
        },
        required: [:slashed, :block_number, :multiplier],
        additionalProperties: false
      }
    },
    required: [
      :address,
      :name,
      :commission,
      :self_bonded_amount,
      :delegated_amount,
      :slashing_status
    ],
    additionalProperties: false
  })
end
