# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.ValidatorController do
  use BlockScoutWeb, :controller
  use OpenApiSpex.ControllerSpecs

  import Explorer.PagingOptions, only: [default_paging_options: 0]

  alias Explorer.Chain
  alias Explorer.Chain.Blackfort.Validator, as: ValidatorBlackfort
  alias Explorer.Chain.Cache.Counters.{Blackfort, Stability}
  alias Explorer.Chain.Stability.Validator, as: ValidatorStability
  alias OpenApiSpex.Parameter

  import BlockScoutWeb.PagingHelper,
    only: [
      stability_validators_state_options: 1,
      validators_blackfort_sorting: 1,
      validators_stability_sorting: 1
    ]

  import BlockScoutWeb.Chain,
    only: [
      paginate_list: 4,
      paging_options: 1
    ]

  @api_true api?: true

  action_fallback(BlockScoutWeb.API.V2.FallbackController)

  plug(OpenApiSpex.Plug.CastAndValidate, json_render_error_v2: true)

  # Tags are set per operation: module-level `tags/1` calls accumulate, so a tag declared
  # for one chain would leak onto the operations of the chains declared after it.
  operation :stability_validators_list,
    tags: ["stability"],
    summary: "List Stability validators.",
    description:
      "Retrieves a paginated list of validators on the Stability chain, optionally filtered by state and sorted by state, address hash or number of blocks produced.",
    parameters:
      base_params() ++
        [
          %Parameter{
            name: :state_filter,
            in: :query,
            schema: %Schema{
              type: :string,
              pattern: ~r/^(active|probation|inactive)(,(active|probation|inactive))*$/
            },
            required: false,
            description:
              "Comma-separated list of validator states to keep. Allowed values: `active`, `probation`, `inactive` (case-sensitive)."
          },
          sort_param(["state", "address_hash", "blocks_validated"]),
          order_param(),
          # NOTE: this cursor parameter is intentionally NOT marked `nullable: true`, even though
          # the `StabilityValidator.state` response property is. HTTP query strings cannot carry
          # JSON `null` — a client can only send a string value, an empty string, or omit the
          # parameter — so `nullable: true` on a query parameter is meaningless and misleading.
          # If the previous page's last validator had `state == nil`, the client cannot echo that
          # null back; the cursor for that boundary is effectively non-resumable. This asymmetry
          # is a property of HTTP, not of the spec.
          %Parameter{
            name: :state,
            in: :query,
            schema: %Schema{
              type: :string,
              enum: ["active", "probation", "inactive"]
            },
            required: false,
            description: "Cursor field — validator state from the previous page's `next_page_params`."
          },
          %Parameter{
            name: :address_hash,
            in: :query,
            schema: Schemas.General.AddressHash,
            required: false,
            description: "Cursor field — validator address hash from the previous page's `next_page_params`."
          },
          %Parameter{
            name: :blocks_validated,
            in: :query,
            schema: %Schema{type: :integer, minimum: 0},
            required: false,
            description: "Cursor field — number of blocks validated from the previous page's `next_page_params`."
          }
        ],
    responses: [
      ok:
        {"List of Stability validators.", "application/json",
         paginated_response(
           items: Schemas.Stability.Validator,
           next_page_params_example: %{
             "state" => "active",
             "address_hash" => "0x0000000000000000000000000000000000000805",
             "blocks_validated" => 100
           }
         )},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/validators/stability` endpoint.
  """
  @spec stability_validators_list(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def stability_validators_list(conn, params) do
    options =
      [
        necessity_by_association: %{
          [address: [:names, :smart_contract, proxy_implementations_association()]] => :optional
        }
      ]
      |> Keyword.merge(@api_true)
      |> Keyword.merge(paging_options(params))
      |> Keyword.merge(validators_stability_sorting(params))
      |> Keyword.merge(stability_validators_state_options(params))

    {validators, next_page_params} =
      options
      |> ValidatorStability.get_paginated_validators()
      |> paginate_list(params, options[:paging_options], paging_function: &ValidatorStability.next_page_params/1)

    conn
    |> render(:stability_validators, %{validators: validators, next_page_params: next_page_params})
  end

  operation :stability_validators_counters,
    tags: ["stability"],
    summary: "Get Stability validators counters.",
    description: "Retrieves aggregate counters for the Stability chain validator set.",
    parameters: base_params(),
    responses: [
      ok: {"Stability validators counters.", "application/json", Schemas.Stability.Counters},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/validators/stability/counters` endpoint.
  """
  @spec stability_validators_counters(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def stability_validators_counters(conn, _params) do
    %{
      validators_counter: validators_counter,
      new_validators_counter: new_validators_counter,
      active_validators_counter: active_validators_counter
    } = Stability.ValidatorsCount.get_counters(@api_true)

    conn
    |> json(%{
      validators_count: validators_counter,
      new_validators_count_24h: new_validators_counter,
      active_validators_count: active_validators_counter,
      active_validators_percentage:
        calculate_active_validators_percentage(active_validators_counter, validators_counter)
    })
  end

  operation :blackfort_validators_list,
    tags: ["blackfort"],
    summary: "List Blackfort validators.",
    description:
      "Retrieves a paginated list of validators on the Blackfort chain, ordered by address hash ascending unless `sort` and `order` say otherwise.",
    parameters:
      base_params() ++
        [
          sort_param(["address_hash"]),
          order_param(),
          %Parameter{
            name: :address_hash,
            in: :query,
            schema: Schemas.General.AddressHash,
            required: false,
            description: "Cursor field — validator address hash from the previous page's `next_page_params`."
          }
        ],
    responses: [
      ok:
        {"List of Blackfort validators.", "application/json",
         paginated_response(
           items: Schemas.Blackfort.Validator,
           next_page_params_example: %{
             "address_hash" => "0x0000000000000000000000000000000000000805"
           }
         )},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/validators/blackfort` endpoint.
  """
  @spec blackfort_validators_list(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def blackfort_validators_list(conn, params) do
    paging_options =
      with {:ok, address_hash_string} <- Map.fetch(params, :address_hash),
           {:ok, address_hash} <- Chain.string_to_address_hash(address_hash_string) do
        %{default_paging_options() | key: %{address_hash: address_hash}}
      else
        _ -> default_paging_options()
      end

    options =
      [
        necessity_by_association: %{
          [address: [:names, :smart_contract, proxy_implementations_association()]] => :optional
        }
      ]
      |> Keyword.merge(@api_true)
      |> Keyword.merge(paging_options: paging_options)
      |> Keyword.merge(validators_blackfort_sorting(params))

    {validators, next_page_params} =
      options
      |> ValidatorBlackfort.get_paginated_validators()
      |> paginate_list(params, options[:paging_options], paging_function: &ValidatorBlackfort.next_page_params/1)

    conn
    |> render(:blackfort_validators, %{validators: validators, next_page_params: next_page_params})
  end

  operation :blackfort_validators_counters,
    tags: ["blackfort"],
    summary: "Get Blackfort validators counters.",
    description: "Retrieves aggregate counters for the Blackfort chain validator set.",
    parameters: base_params(),
    responses: [
      ok: {"Blackfort validators counters.", "application/json", Schemas.Blackfort.Counters},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/validators/blackfort/counters` endpoint.
  """
  @spec blackfort_validators_counters(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def blackfort_validators_counters(conn, _params) do
    %{
      validators_counter: validators_counter,
      new_validators_counter: new_validators_counter
    } = Blackfort.ValidatorsCount.get_counters(@api_true)

    conn
    |> json(%{
      validators_count: validators_counter,
      new_validators_count_24h: new_validators_counter
    })
  end

  defp calculate_active_validators_percentage(active_validators_counter, validators_counter) do
    if Decimal.compare(validators_counter, Decimal.new(0)) == :gt do
      active_validators_counter
      |> Decimal.div(validators_counter)
      |> Decimal.mult(100)
      |> Decimal.to_float()
      |> Float.floor(2)
    end
  end
end
