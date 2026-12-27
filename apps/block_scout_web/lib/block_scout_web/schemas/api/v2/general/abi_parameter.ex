# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.General.ABIParameter do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    type: :object,
    properties: %{
      name: %Schema{type: :string},
      type: %Schema{type: :string},
      internalType: %Schema{type: :string},
      indexed: %Schema{type: :boolean},
      components: %Schema{type: :array, items: __MODULE__}
    },
    required: [:type]
  })
end
