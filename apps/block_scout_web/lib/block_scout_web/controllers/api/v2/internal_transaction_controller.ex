# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.InternalTransactionController do
  use BlockScoutWeb, :controller
  use OpenApiSpex.ControllerSpecs

  alias BlockScoutWeb.API.V2.InternalTransactionsPendingStatusHelper
  alias Explorer.Chain

  alias Explorer.Chain.Cache.BackgroundMigrations

  import BlockScoutWeb.Chain,
    only: [
      paginate_list: 3,
      paging_options: 1,
      fetch_internal_transactions: 1,
      internal_transactions_next_page_params_from_block: 2
    ]

  action_fallback(BlockScoutWeb.API.V2.FallbackController)

  plug(OpenApiSpex.Plug.CastAndValidate, json_render_error_v2: true)

  tags(["internal-transactions"])

  @api_true [api?: true]

  operation :internal_transactions,
    summary: "List internal transactions generated during smart contract execution",
    description:
      "Retrieves a paginated list of internal transactions. Internal transactions are generated during contract execution and not directly recorded on the blockchain.",
    parameters:
      base_params() ++
        [query_transaction_hash_param(), include_zero_value_param()] ++
        define_paging_params(["index", "block_number", "transaction_index"]),
    responses: [
      ok:
        {"List of internal transactions with pagination information.", "application/json",
         paginated_response(
           items: Schemas.InternalTransaction,
           include_pending_status?: true,
           next_page_params_example: %{
             "index" => 50,
             "transaction_index" => 68,
             "block_number" => 22_133_247
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      internal_server_error: Schemas.ErrorResponses.InternalServerErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/internal-transactions` endpoint.
  """
  @spec internal_transactions(Plug.Conn.t(), map()) ::
          Plug.Conn.t() | {:error, {:internal_transactions_trace_failed, non_neg_integer()}}
  def internal_transactions(conn, params) do
    transaction_hash = transaction_hash_from_params(params)

    with true <-
           BackgroundMigrations.get_heavy_indexes_create_internal_transactions_block_number_desc_transaction_index_desc_index_desc_index_finished(),
         false <- transaction_hash == :invalid do
      paging_options = paging_options(params)

      options =
        options(paging_options, %{
          transaction_hash: transaction_hash,
          include_zero_value: Map.get(params, :include_zero_value, true)
        })

      case fetch_internal_transactions(options) do
        {:error, _reason} = error -> error
        result -> render_internal_transactions(conn, result, params, options, transaction_hash)
      end
    else
      _ ->
        empty_response(conn, if(transaction_hash == :invalid, do: nil, else: transaction_hash))
    end
  end

  defp render_internal_transactions(conn, result, params, options, transaction_hash) do
    {internal_transactions, next_page_params} =
      case result do
        {:ok, internal_transactions} ->
          paginate_list(internal_transactions, params, options[:paging_options])

        # fetched from the node, and the request stopped before `next_block_number`: the next page goes on with it
        {:incomplete, internal_transactions, next_block_number} ->
          {internal_transactions, internal_transactions_next_page_params_from_block(params, next_block_number)}
      end

    pending_status? = pending_status?(internal_transactions, transaction_hash, options[:paging_options])

    conn
    |> put_status(200)
    |> render(:internal_transactions, %{
      internal_transactions: internal_transactions,
      next_page_params: next_page_params,
      pending_status?: pending_status?
    })
  end

  defp empty_response(conn, transaction_hash) do
    pending_status? = pending_status?([], transaction_hash, nil)

    conn
    |> put_status(200)
    |> render(:internal_transactions, %{
      internal_transactions: [],
      next_page_params: nil,
      pending_status?: pending_status?
    })
  end

  defp options(paging_options, params) do
    paging_options
    |> Keyword.put(:transaction_hash, params.transaction_hash)
    |> Keyword.put(:exclude_origin_internal_transaction, true)
    |> Keyword.put(:include_zero_value, params.include_zero_value)
    |> Keyword.merge(@api_true)
  end

  defp transaction_hash_from_params(params) do
    with transaction_hash_string when not is_nil(transaction_hash_string) <- params[:transaction_hash],
         {:ok, transaction_hash} <- Chain.string_to_full_hash(transaction_hash_string) do
      transaction_hash
    else
      nil -> nil
      :error -> :invalid
    end
  end

  defp pending_status?(internal_transactions, transaction_hash, paging_options) do
    InternalTransactionsPendingStatusHelper.internal_transactions_pending?(
      internal_transactions,
      transaction_hash,
      paging_options
    )
  end
end
