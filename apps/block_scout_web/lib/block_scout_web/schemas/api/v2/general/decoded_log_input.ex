# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.General.DecodedLogInput do
  @moduledoc false
  require OpenApiSpex
  alias BlockScoutWeb.Schemas.API.V2.General.ABIItem
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    type: :object,
    properties: %{
      method_id: %Schema{type: :string, nullable: true},
      method_call: %Schema{type: :string, nullable: true},
      abi: %Schema{allOf: [ABIItem], nullable: true},
      parameters: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string, nullable: false},
            type: %Schema{type: :string, nullable: false},
            indexed: %Schema{type: :boolean, nullable: false},
            value: %Schema{
              anyOf: [
                %Schema{type: :object},
                %Schema{
                  type: :array,
                  items: %Schema{
                    anyOf: [
                      %Schema{type: :object},
                      %Schema{type: :array, items: %Schema{type: :string}},
                      %Schema{type: :string}
                    ]
                  }
                },
                %Schema{type: :string}
              ],
              nullable: false
            }
          },
          required: [:name, :type, :indexed, :value],
          nullable: false,
          additionalProperties: false
        },
        nullable: false
      }
    },
    required: [:method_id, :method_call, :parameters, :abi],
    nullable: false,
    additionalProperties: false
  })
end
