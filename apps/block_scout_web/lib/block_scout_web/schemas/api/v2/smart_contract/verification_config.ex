# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.SmartContract.VerificationConfig.ChainTypeCustomizations do
  @moduledoc false
  alias BlockScoutWeb.Schemas.Helper
  alias OpenApiSpex.Schema

  @doc """
   Applies chain-specific field customizations to the given schema based on the configured chain type.

   ## Parameters
   - `schema`: The base schema map to be customized

   ## Returns
   - The schema map with chain-specific properties added based on the current chain type configuration
  """
  @spec chain_type_fields(map()) :: map()
  def chain_type_fields(schema) do
    case Application.get_env(:explorer, :chain_type) do
      :zksync ->
        schema
        |> Helper.extend_schema(
          properties: %{
            zk_compiler_versions: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "zksolc compiler versions available for verification."
            },
            zk_optimization_modes: %Schema{
              type: :array,
              description: "zksolc optimization modes accepted by verification requests.",
              items: %Schema{
                type: :string,
                # Enum values must be kept in sync with `@zk_optimization_modes` of `BlockScoutWeb.API.V2.VerificationController`.
                enum: ["0", "1", "2", "3", "s", "z"]
              }
            }
          },
          required: [:zk_compiler_versions, :zk_optimization_modes]
        )

      _ ->
        schema
    end
  end
end

defmodule BlockScoutWeb.Schemas.API.V2.SmartContract.VerificationConfig do
  @moduledoc """
  This module defines the schema for the response from /api/v2/smart-contracts/verification/config.
  """
  require OpenApiSpex

  alias BlockScoutWeb.Schemas.API.V2.SmartContract.VerificationConfig.ChainTypeCustomizations
  alias Explorer.Chain.SmartContract
  alias OpenApiSpex.Schema

  @license_types SmartContract.license_types_enum() |> Keyword.keys()

  OpenApiSpex.schema(
    %{
      title: "SmartContractVerificationConfig",
      description: "Options the instance accepts in smart-contract verification requests.",
      type: :object,
      properties: %{
        solidity_evm_versions: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "EVM versions accepted for Solidity contracts."
        },
        solidity_compiler_versions: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "Solidity compiler versions available for verification."
        },
        vyper_evm_versions: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "EVM versions accepted for Vyper contracts."
        },
        vyper_compiler_versions: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "Vyper compiler versions available for verification."
        },
        stylus_compiler_versions: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description:
            "Stylus compiler versions available for verification. Present only when Stylus verification is enabled on the instance."
        },
        verification_options: %Schema{
          type: :array,
          description:
            "Verification methods enabled on the instance. Each value is the last path segment of the matching `/v2/smart-contracts/{address_hash}/verification/via/{method}` endpoint.",
          items: %Schema{
            type: :string,
            # Enum values must be kept in sync with `get_verification_options/0` of `BlockScoutWeb.API.V2.VerificationController`.
            enum: [
              "flattened-code",
              "standard-input",
              "vyper-code",
              "sourcify",
              "multi-part",
              "vyper-multi-part",
              "vyper-standard-input",
              "stylus-github-repository"
            ]
          }
        },
        is_rust_verifier_microservice_enabled: %Schema{
          type: :boolean,
          description: "Whether verification goes through the smart-contract verifier microservice."
        },
        license_types: %Schema{
          type: :object,
          description:
            "Supported license types, mapping each license name to the numeric identifier accepted in verification requests.",
          properties: Map.new(@license_types, &{&1, %Schema{type: :integer}}),
          required: @license_types,
          additionalProperties: false
        }
      },
      required: [
        :solidity_evm_versions,
        :solidity_compiler_versions,
        :vyper_evm_versions,
        :vyper_compiler_versions,
        :verification_options,
        :is_rust_verifier_microservice_enabled,
        :license_types
      ],
      additionalProperties: false
    }
    |> ChainTypeCustomizations.chain_type_fields()
  )
end
