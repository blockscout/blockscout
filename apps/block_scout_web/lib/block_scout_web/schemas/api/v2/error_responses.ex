# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Schemas.API.V2.ErrorResponses do
  @moduledoc """
  This module contains the schemas for the error responses.
  """
  require OpenApiSpex

  alias OpenApiSpex.Schema

  defmodule ForbiddenResponse do
    @moduledoc false
    OpenApiSpex.schema(%{
      title: "ForbiddenResponse",
      description: "Response returned when the user is forbidden to access the resource",
      type: :object,
      properties: %{
        message: %Schema{
          type: :string,
          description: "Error message indicating the user is forbidden to access the resource",
          example: "Unverified email"
        }
      }
    })

    @spec response() :: {String.t(), String.t(), module()}
    def response do
      {"Forbidden", "application/json", __MODULE__}
    end
  end

  defmodule NotFoundResponse do
    @moduledoc false
    OpenApiSpex.schema(%{
      title: "NotFoundResponse",
      description: "Response returned when the requested resource is not found",
      type: :object,
      properties: %{
        message: %Schema{
          type: :string,
          description: "Error message indicating the requested resource was not found",
          example: "Resource not found"
        }
      }
    })

    @spec response() :: {String.t(), String.t(), module()}
    def response do
      {"Not Found", "application/json", __MODULE__}
    end
  end

  defmodule UnauthorizedResponse do
    @moduledoc false
    OpenApiSpex.schema(%{
      title: "UnauthorizedResponse",
      description: "Response returned when the user is not authorized to access the resource",
      type: :object,
      properties: %{
        message: %Schema{
          type: :string,
          description: "Error message indicating the user is not authorized to access the resource",
          example: "Unauthorized"
        }
      }
    })

    @spec response() :: {String.t(), String.t(), module()}
    def response do
      {"Unauthorized", "application/json", __MODULE__}
    end
  end

  defmodule BadRequestResponse do
    @moduledoc false
    OpenApiSpex.schema(%{
      title: "BadRequestResponse",
      description: "Response returned when the request is invalid",
      type: :object,
      properties: %{
        message: %Schema{
          type: :string,
          description: "Error message indicating the request is invalid",
          example: "Invalid request"
        }
      }
    })

    @spec response() :: {String.t(), String.t(), module()}
    def response do
      {"Bad Request", "application/json", __MODULE__}
    end
  end

  defmodule NotImplementedResponse do
    @moduledoc false
    OpenApiSpex.schema(%{
      title: "NotImplementedResponse",
      description: "Response returned when the feature is not implemented",
      type: :object,
      properties: %{
        message: %Schema{
          type: :string,
          description: "Error message indicating the feature is not implemented",
          example: "Feature not implemented"
        }
      }
    })

    @spec response() :: {String.t(), String.t(), module()}
    def response do
      {"Not Implemented", "application/json", __MODULE__}
    end
  end

  defmodule InternalServerErrorResponse do
    @moduledoc false
    OpenApiSpex.schema(%{
      title: "InternalServerErrorResponse",
      description: "Response returned when the request fails on the server, e.g. when the node fails to give the data",
      type: :object,
      properties: %{
        message: %Schema{
          type: :string,
          description: "Error message indicating why the request failed",
          example: "Failed to fetch internal transactions of block 22133247 from the node"
        }
      }
    })

    @spec response() :: {String.t(), String.t(), module()}
    def response do
      {"Internal Server Error", "application/json", __MODULE__}
    end
  end
end
