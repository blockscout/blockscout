# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.General.DecodedRevertReason do
  @moduledoc false
  require OpenApiSpex
  alias BlockScoutWeb.Schemas.API.V2.General.DecodedInput
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    type: :object,
    properties: Map.put(DecodedInput.schema().properties, :raw_data, %Schema{type: :string}),
    required: [:raw_data | DecodedInput.schema().required],
    additionalProperties: false
  })
end
