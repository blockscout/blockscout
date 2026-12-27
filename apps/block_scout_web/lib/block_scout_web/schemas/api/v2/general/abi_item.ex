# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.General.ABIItem do
  @moduledoc false
  require OpenApiSpex
  alias BlockScoutWeb.Schemas.API.V2.General.ABIParameter
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    type: :object,
    properties: %{
      type: %Schema{type: :string, enum: ["function", "error", "event"]},
      name: %Schema{type: :string},
      inputs: %Schema{type: :array, items: ABIParameter}
    },
    required: [:type, :name, :inputs]
  })
end
