# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.Blackfort.Counters do
  @moduledoc """
  This module defines the schema for the response from /api/v2/validators/blackfort/counters.
  """
  require OpenApiSpex

  alias BlockScoutWeb.Schemas.API.V2.General
  alias BlockScoutWeb.Schemas.Helper

  OpenApiSpex.schema(%{
    title: "BlackfortValidatorsCounters",
    description: "Aggregate counters describing the Blackfort chain validator set.",
    type: :object,
    properties: %{
      validators_count:
        Helper.describe_inline(
          General.NonNegativeIntegerString.schema(),
          "Total number of validators known on the Blackfort chain."
        ),
      new_validators_count_24h:
        Helper.describe_inline(
          General.NonNegativeIntegerString.schema(),
          "Number of validators that joined the set within the last 24 hours."
        )
    },
    required: [
      :validators_count,
      :new_validators_count_24h
    ],
    additionalProperties: false,
    example: %{
      validators_count: "9",
      new_validators_count_24h: "2"
    }
  })
end
