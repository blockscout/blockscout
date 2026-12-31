# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.AddressController do
  use BlockScoutWeb, :controller
  use Utils.CompileTimeEnvHelper, chain_identity: [:explorer, :chain_identity], chain_type: [:explorer, :chain_type]
  use Utils.RuntimeEnvHelper, chain_type: [:explorer, :chain_type]
  use OpenApiSpex.ControllerSpecs

  import BlockScoutWeb.Chain,
    only: [
      paginate_list: 3,
      paginate_list: 4,
      token_transfers_next_page_params: 3,
      paging_options: 1,
      maybe_override_page_size: 2,
      current_filter: 1,
      paging_params_with_fiat_value: 1,
      fetch_scam_token_toggle: 2,
      address_to_internal_transactions: 2,
      internal_transactions_next_page_params_from_block: 2
    ]

  import BlockScoutWeb.PagingHelper,
    only: [
      addresses_sorting: 1,
      token_transfers_types_options: 1,
      address_transactions_sorting: 1,
      delete_parameters_from_next_page_params: 1,
      nft_types_options: 1
    ]

  import Explorer.Helper, only: [safe_parse_non_negative_integer: 1]

  import Explorer.MicroserviceInterfaces.BENS, only: [maybe_preload_ens_to_address: 1]

  import Explorer.Chain.Address.MetadataPreloader,
    only: [maybe_preload_ens_and_metadata: 1, maybe_preload_ens_and_metadata: 2]

  import Explorer.Chain.Address.Reputation, only: [reputation_association: 0]

  alias BlockScoutWeb.AccessHelper

  alias BlockScoutWeb.API.V2.{
    BlockView,
    Ethereum.DepositController,
    Ethereum.DepositView,
    InternalTransactionsPendingStatusHelper,
    LogsPendingStatusHelper,
    TransactionView,
    WithdrawalView
  }

  alias BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation, as: TransactionInterpretationService
  alias BlockScoutWeb.Schemas.API.V2.ErrorResponses.NotFoundResponse
  alias BlockScoutWeb.Schemas.Helper, as: SchemasHelper
  alias Explorer.{Chain, Market, PagingOptions}
  alias Explorer.Chain.{Address, Beacon.Deposit, Block, Hash, Token, Transaction}
  alias Explorer.Chain.Address.{Activity, CoinBalance, Counters}
  alias Explorer.Chain.Cache.Counters.AddressCounters
  alias Explorer.Chain.SmartContract.Proxy.MasterCopy

  alias Explorer.Chain.Token.FiatValue
  alias Explorer.Chain.Token.Instance
  alias Explorer.SmartContract.Helper, as: SmartContractHelper

  alias BlockScoutWeb.API.V2.CeloView
  alias Explorer.Chain.Celo.ElectionReward, as: CeloElectionReward

  alias Indexer.Fetcher.OnDemand.CoinBalance, as: CoinBalanceOnDemand
  alias Indexer.Fetcher.OnDemand.ContractCode, as: ContractCodeOnDemand
  alias Indexer.Fetcher.OnDemand.TokenBalance, as: TokenBalanceOnDemand

  case @chain_identity do
    {:optimism, :celo} ->
      @chain_type_transaction_necessity_by_association %{
        [gas_token: reputation_association()] => :optional
      }

    _ ->
      @chain_type_transaction_necessity_by_association %{}
  end

  @token_transfer_necessity_by_association [
    necessity_by_association: %{
      :block => :optional,
      :transaction => :optional,
      [token: reputation_association()] => :optional
    },
    api?: true
  ]

  # Address-info associations shared by every participant role of a list item.
  # Loaded once for the whole page by `Chain.preload_address_participants/4`
  # rather than per role through `necessity_by_association`.
  @transaction_participant_necessity_by_association %{
    :scam_badge => :optional,
    :names => :optional,
    proxy_implementations_association() => :optional
  }

  @token_transfer_participant_necessity_by_association %{
    :scam_badge => :optional,
    :names => :optional,
    :smart_contract => :optional,
    proxy_implementations_association() => :optional
  }

  @transaction_address_fields [
    {:from_address_hash, :from_address},
    {:to_address_hash, :to_address},
    {:created_contract_address_hash, :created_contract_address}
  ]

  @token_transfer_address_fields [
    {:from_address_hash, :from_address},
    {:to_address_hash, :to_address}
  ]

  @user_operation_participant_necessity_by_association %{
    :scam_badge => :optional,
    :names => :optional,
    :smart_contract => :optional,
    proxy_implementations_association() => :optional
  }

  @user_operation_address_fields [
    {:sender, :sender_address},
    {:entry_point, :entry_point_address}
  ]

  @internal_transaction_participant_necessity_by_association %{
    :scam_badge => :optional,
    :names => :optional,
    :smart_contract => :optional,
    proxy_implementations_association() => :optional
  }

  @internal_transaction_address_fields [
    {:from_address_hash, :from_address},
    {:to_address_hash, :to_address},
    {:created_contract_address_hash, :created_contract_address}
  ]

  case @chain_identity do
    {:optimism, :celo} ->
      @chain_type_address_necessity_by_association %{
        [
          celo_account: [
            :vote_signer_address,
            :validator_signer_address,
            :attestation_signer_address
          ]
        ] => :optional
      }

    _ ->
      @chain_type_address_necessity_by_association %{}
  end

  @address_options [
    necessity_by_association:
      %{
        :names => :optional,
        :scam_badge => :optional,
        :signed_authorization => :optional,
        :smart_contract => :optional,
        [token: reputation_association()] => :optional
      }
      |> Map.merge(@chain_type_address_necessity_by_association),
    api?: true
  ]

  @nft_necessity_by_association [
    necessity_by_association: %{
      [token: reputation_association()] => :optional
    }
  ]

  @api_true [api?: true]

  @celo_election_rewards_options [
    necessity_by_association: %{
      [
        account_address: [
          :names,
          :smart_contract,
          proxy_implementations_association()
        ]
      ] => :optional,
      [
        associated_account_address: [
          :names,
          :smart_contract,
          proxy_implementations_association()
        ]
      ] => :optional,
      [epoch: [:end_processing_block]] => :optional
    },
    api?: true
  ]

  @token_preload_options [
    necessity_by_association: %{
      [token: reputation_association()] => :optional
    }
  ]

  @base_counter_name_to_json_field_name %{
    validations: :validations_count,
    transactions: :transactions_count,
    token_transfers: :token_transfers_count,
    token_balances: :token_balances_count,
    logs: :logs_count,
    withdrawals: :withdrawals_count,
    internal_transactions: :internal_transactions_count,
    non_zero_value_internal_transactions: :non_zero_value_internal_transactions_count
  }

  case @chain_identity do
    {:optimism, :celo} ->
      @chain_identity_counter_name_to_json_field_name %{celo_election_rewards: :celo_election_rewards_count}

    _ ->
      @chain_identity_counter_name_to_json_field_name %{}
  end

  case @chain_type do
    :ethereum ->
      @chain_type_counter_name_to_json_field_name %{beacon_deposits: :beacon_deposits_count}

    _ ->
      @chain_type_counter_name_to_json_field_name %{}
  end

  @counter_name_to_json_field_name @base_counter_name_to_json_field_name
                                   |> Map.merge(@chain_identity_counter_name_to_json_field_name)
                                   |> Map.merge(@chain_type_counter_name_to_json_field_name)

  @spec contract_address_preloads() :: [keyword()]
  defp contract_address_preloads do
    chain_type_associations =
      case chain_type() do
        :filecoin -> [Address.contract_creation_transaction_with_from_address_association()]
        _ -> [Address.contract_creation_transaction_association()]
      end

    [:smart_contract | chain_type_associations]
  end

  action_fallback(BlockScoutWeb.API.V2.FallbackController)

  plug(OpenApiSpex.Plug.CastAndValidate, json_render_error_v2: true)

  tags ["addresses"]

  operation :address,
    summary: "Retrieve detailed information about a specific address or contract",
    description:
      "Retrieves detailed information for a specific address, including balance, transaction count, and metadata.",
    parameters: [address_hash_param() | base_params()],
    responses: [
      ok: {"Detailed information about the specified address.", "application/json", Schemas.Address.Response},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Function to handle GET requests to `/api/v2/addresses/:address_hash_param` endpoint.
  Returns 200 on any valid address_hash, even if the address is not found in the database.
  """
  @spec address(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def address(conn, %{address_hash_param: address_hash_string} = params) do
    ip = AccessHelper.conn_to_ip_string(conn)

    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Chain.hash_to_address(address_hash, @address_options) do
        {:ok, address} ->
          %Address{} =
            fully_preloaded_address =
            Address.maybe_preload_smart_contract_associations(address, contract_address_preloads(), @api_true)

          implementations = SmartContractHelper.pre_fetch_implementations(fully_preloaded_address)

          CoinBalanceOnDemand.trigger_fetch(ip, address)
          ContractCodeOnDemand.trigger_fetch(ip, fully_preloaded_address)

          conn
          |> put_status(200)
          |> render(:address, %{
            address:
              %Address{fully_preloaded_address | proxy_implementations: implementations}
              |> maybe_preload_ens_to_address()
          })

        _ ->
          address =
            %Address{
              hash: address_hash,
              names: [],
              scam_badge: nil,
              token: nil,
              signed_authorization: nil,
              smart_contract: nil
            }
            |> maybe_preload_ens_to_address()

          CoinBalanceOnDemand.trigger_fetch(ip, address)
          ContractCodeOnDemand.trigger_fetch(ip, address)

          conn
          |> put_status(200)
          |> render(:address, %{address: address})
      end
    end
  end

  operation :counters,
    summary: "Get activity count stats for a specific address",
    description:
      "Retrieves count statistics for an address, including transactions, token transfers, gas usage, and validations.",
    parameters: [address_hash_param() | base_params()],
    responses: [
      ok: {"Count statistics for the specified address.", "application/json", Schemas.Address.Counters},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/counters` endpoint.

  ## Parameters
  - conn: The connection struct (Plug.Conn.t()).
  - params: A map of parameters.

  ## Returns
  - `{:format, :error}` if provided address_hash is invalid.
  - `{:restricted_access, true}` if access is restricted.
  - `Plug.Conn.t()` if the operation is successful.
  """
  @spec counters(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def counters(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Chain.hash_to_address(address_hash, Keyword.merge(@api_true, necessity_by_association: %{})) do
        {:ok, address} ->
          validation_count = Counters.address_to_validation_count(address.hash, @api_true)

          %{
            transactions_count: transactions_count,
            token_transfers_count: token_transfers_count,
            gas_used: gas_used
          } = AddressCounters.fetch(address)

          json(conn, %{
            transactions_count: to_string(transactions_count),
            token_transfers_count: to_string(token_transfers_count),
            gas_usage_count: to_string(gas_used),
            validations_count: to_string(validation_count)
          })

        _ ->
          json(conn, %{
            transactions_count: to_string(0),
            token_transfers_count: to_string(0),
            gas_usage_count: to_string(0),
            validations_count: to_string(0)
          })
      end
    end
  end

  @token_balances_operation_description "Retrieves all token balances held by a specific address, including ERC-20, ERC-721, ERC-1155, ERC-404, and ERC-8056 tokens."

  operation :token_balances,
    summary: "List all token balances held by a specific address",
    description: @token_balances_operation_description,
    parameters: [address_hash_param() | base_params()],
    responses: [
      ok:
        {"All token balances for the specified address.", "application/json",
         %Schema{type: :array, items: Schemas.Address.TokenBalance}},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/token-balances` endpoint (retrieves the token balances for a given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the request parameters.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec token_balances(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def token_balances(conn, %{address_hash_param: address_hash_string} = params) do
    ip = AccessHelper.conn_to_ip_string(conn)

    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          token_balances =
            address_hash
            |> Chain.fetch_last_token_balances(
              @api_true
              |> fetch_scam_token_toggle(conn)
              |> Keyword.merge(@token_preload_options)
            )

          TokenBalanceOnDemand.trigger_fetch(ip, address_hash)

          conn
          |> put_status(200)
          |> render(:token_balances, %{token_balances: token_balances})

        _ ->
          conn
          |> put_status(200)
          |> render(:token_balances, %{token_balances: []})
      end
    end
  end

  operation :transactions,
    summary: "List transactions involving a specific address with to-from filtering",
    description:
      "Retrieves transactions involving a specific address, with optional filtering for transactions sent from or to the address.",
    parameters:
      base_params() ++
        [
          address_hash_param(),
          direction_filter_param(),
          sort_param(["block_number", "value", "fee"]),
          order_param()
        ] ++
        define_paging_params([
          "block_number_nullable",
          "index_nullable",
          "inserted_at",
          "hash",
          "value",
          "fee"
        ]),
    responses: [
      ok:
        {"All transactions for the specified address.", "application/json",
         paginated_response(
           items: Schemas.Transaction,
           next_page_params_example: %{
             "block_number" => 22_566_361,
             "fee" => "19206937428000",
             "hash" => "0xe38d616dade747097354b0731b5560f581536dacf22121feb4bb4a0b776018aa",
             "index" => 103,
             "inserted_at" => "2025-05-26T10:26:51.474448Z",
             "value" => "24741049597737"
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/transactions` endpoint (retrieves transactions for a given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec transactions(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def transactions(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          options =
            [necessity_by_association: address_transactions_necessity_by_association()]
            |> Keyword.merge(@api_true)
            |> Keyword.merge(paging_options(params))
            |> Keyword.merge(current_filter(params))
            |> Keyword.merge(address_transactions_sorting(params))

          results_plus_one = Transaction.address_to_transactions_without_rewards(address_hash, options, false)

          {transactions, next_page_params} =
            paginate_list(results_plus_one, params, options[:paging_options],
              paging_function: &Transaction.address_transactions_next_page_params/1
            )

          conn
          |> put_status(200)
          |> put_view(TransactionView)
          |> render(:transactions, %{
            transactions:
              transactions
              |> Chain.preload_address_participants(
                @transaction_address_fields,
                @transaction_participant_necessity_by_association,
                @api_true
              )
              |> maybe_preload_ens_and_metadata(:transactions),
            next_page_params: next_page_params
          })

        _ ->
          conn
          |> put_status(200)
          |> put_view(TransactionView)
          |> render(:transactions, %{
            transactions: [],
            next_page_params: nil
          })
      end
    end
  end

  # Address participants are loaded separately by
  # `Chain.preload_address_participants/4`, which shares one query pass between
  # `from`/`to`/`created_contract` instead of repeating it per role.
  defp address_transactions_necessity_by_association do
    %{:block => :optional}
    |> Map.merge(@chain_type_transaction_necessity_by_association)
  end

  operation :token_transfers,
    summary: "List token transfers involving a specific address with filtering options",
    description:
      "Retrieves token transfers involving a specific address, with optional filtering by token type, direction, and specific token.",
    parameters:
      base_params() ++
        [address_hash_param(), direction_filter_param(), token_type_param(), token_filter_param()] ++
        define_paging_params([
          "block_number",
          "index",
          "batch_log_index",
          "batch_block_hash",
          "batch_transaction_hash",
          "index_in_batch"
        ]),
    responses: [
      ok:
        {"All token transfers for the specified address.", "application/json",
         paginated_response(
           items: Schemas.TokenTransfer,
           next_page_params_example: %{
             "block_number" => 12_345_678,
             "index" => 0
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/token-transfers` endpoint (retrieves token transfers for a given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `{:not_found, {:error, :not_found}}` if token with provided address hash is not found.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec token_transfers(Plug.Conn.t(), map()) ::
          {:format, :error}
          | {:not_found, {:error, :not_found}}
          | {:restricted_access, true}
          | Plug.Conn.t()
  def token_transfers(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params),
         {:ok, token_address_hash} <- validate_optional_address_hash(params[:token], params),
         token_address_exists <- (token_address_hash && Token.check_token_exists(token_address_hash)) || :ok do
      case {Address.check_address_exists(address_hash, @api_true), token_address_exists} do
        {:ok, :ok} ->
          paging_options = paging_options(params)

          options =
            @token_transfer_necessity_by_association
            |> Keyword.merge(paging_options)
            |> Keyword.merge(current_filter(params))
            |> Keyword.merge(token_transfers_types_options(params))
            |> Keyword.merge(token_address_hash: token_address_hash)
            |> fetch_scam_token_toggle(conn)

          results =
            address_hash
            |> Chain.address_hash_to_token_transfers_new(options)
            |> Chain.flat_1155_batch_token_transfers()
            |> Chain.paginate_1155_batch_token_transfers(paging_options)

          {token_transfers, next_page_params} =
            token_transfers_next_page_params(results, params, options[:paging_options])

          conn
          |> put_status(200)
          |> put_view(TransactionView)
          |> render(:token_transfers, %{
            token_transfers:
              token_transfers
              |> Chain.preload_address_participants(
                @token_transfer_address_fields,
                @token_transfer_participant_necessity_by_association,
                @api_true
              )
              |> Instance.preload_nft(@api_true)
              |> maybe_preload_ens_and_metadata(:token_transfers),
            next_page_params: next_page_params
          })

        _ ->
          conn
          |> put_status(200)
          |> put_view(TransactionView)
          |> render(:token_transfers, %{
            token_transfers: [],
            next_page_params: nil
          })
      end
    end
  end

  operation :internal_transactions,
    summary: "List all internal transactions involving a specific address",
    description:
      "Retrieves all internal transactions involving a specific address, with optional filtering for internal transactions sent from or to the address.",
    parameters:
      base_params() ++
        [address_hash_param(), direction_filter_param(), include_zero_value_param()] ++
        define_paging_params(["block_number", "index", "transaction_index"]),
    responses: [
      ok:
        {"All internal transactions for the specified address.", "application/json",
         paginated_response(
           items: Schemas.InternalTransaction,
           include_pending_status?: true,
           next_page_params_example: %{
             "block_number" => 22_530_770,
             "index" => 8,
             "transaction_index" => 8
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response(),
      internal_server_error: Schemas.ErrorResponses.InternalServerErrorResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/internal-transactions` endpoint (retrieves internal transactions for a given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `{:error, {:internal_transactions_trace_failed, block_number}}` if the node fails to trace a block, and no
      internal transactions are found before it.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec internal_transactions(Plug.Conn.t(), map()) ::
          {:format, :error}
          | {:restricted_access, true}
          | {:error, {:internal_transactions_trace_failed, non_neg_integer()}}
          | Plug.Conn.t()
  def internal_transactions(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          # Nested address-info preloads are intentionally absent from
          # `:address_preloads`: `address_to_internal_transactions/2` resolves the
          # bare addresses and aligns the `*_address_hash` fields for both the
          # hash-based and the address-id-based schema, after which
          # `Chain.preload_address_participants/4` loads the info for all three
          # roles in a single pass instead of one per role.
          full_options =
            params
            |> paging_options()
            |> Keyword.merge(current_filter(params))
            |> Keyword.merge(@api_true)
            |> Keyword.put(:include_zero_value, Map.get(params, :include_zero_value, true))

          address_hash
          |> address_to_internal_transactions(full_options)
          |> render_internal_transactions(conn, params, full_options)

        _ ->
          pending_status? = InternalTransactionsPendingStatusHelper.address_internal_transactions_pending?([], nil)

          conn
          |> put_status(200)
          |> put_view(TransactionView)
          |> render(:internal_transactions, %{
            internal_transactions: [],
            next_page_params: nil,
            pending_status?: pending_status?
          })
      end
    end
  end

  defp render_internal_transactions({:error, _reason} = error, _conn, _params, _full_options), do: error

  defp render_internal_transactions(result, conn, params, full_options) do
    {internal_transactions, next_page_params} =
      paginate_internal_transactions(result, params, full_options[:paging_options])

    pending_status? =
      InternalTransactionsPendingStatusHelper.address_internal_transactions_pending?(
        internal_transactions,
        full_options[:paging_options]
      )

    conn
    |> put_status(200)
    |> put_view(TransactionView)
    |> render(:internal_transactions, %{
      internal_transactions:
        internal_transactions
        |> Chain.preload_address_participants(
          @internal_transaction_address_fields,
          @internal_transaction_participant_necessity_by_association,
          @api_true
        )
        |> maybe_preload_ens_and_metadata(),
      next_page_params: next_page_params,
      pending_status?: pending_status?
    })
  end

  defp paginate_internal_transactions({:ok, results_plus_one}, params, paging_options),
    do: paginate_list(results_plus_one, params, paging_options)

  # fetched from the node, and the request stopped before `next_block_number`: the next page goes on with it
  defp paginate_internal_transactions({:incomplete, internal_transactions, next_block_number}, params, _paging_options),
    do: {internal_transactions, internal_transactions_next_page_params_from_block(params, next_block_number)}

  # the batch endpoint of Transaction Interpretation Service accepts up to 50 items
  @activity_max_items_count 50

  @activity_paging_params [
    :block_number,
    :transaction_index,
    :bundle_index,
    :user_operation_index,
    :log_index,
    :index_in_batch,
    :index
  ]

  operation :activity,
    summary: "List activity of a specific address",
    description:
      "Retrieves the activity feed of a specific address, newest first: transactions sent by the address with their summaries, user operations (ERC-4337) sent by the address with their summaries, native coin transfers received by the address, successful calls of `execTransaction` to the address with their summaries if it is a Safe account, token transfers, and native coin transfers via internal transactions. Token transfers from or to the address in a transaction sent by it, in a Safe transaction or made by its user operation are not listed separately, but inside the item. Internal transactions of a transaction sent by the address are not listed. Available only for EOAs, including the ones with an EIP-7702 delegation, Safe accounts and ERC-4337 accounts, the smart contracts that have sent user operations. A request scans a limited number of the address's transactions, internal transactions, and token transfers, so a page may have fewer items than the page size, even none, while `next_page_params` points to the rest of the feed.",
    parameters:
      base_params() ++
        [address_hash_param()] ++
        define_paging_params([
          "block_number",
          "transaction_index",
          "bundle_index",
          "user_operation_index",
          "log_index",
          "index_in_batch",
          "index"
        ]),
    responses: [
      ok:
        {"Activity of the specified address.", "application/json",
         paginated_response(
           items: Schemas.Address.ActivityItem,
           next_page_params_example: %{
             "block_number" => 22_566_361,
             "transaction_index" => 103,
             "log_index" => 12
           }
         )},
      not_found:
        {"The address is a smart contract other than a Safe or an ERC-4337 account, and the activity feed is not available for it.",
         "application/json", NotFoundResponse},
      service_unavailable:
        {"The database aborted a feed query of the address that took too long.", "application/json",
         %Schema{
           type: :object,
           properties: %{message: %Schema{type: :string, example: "Database query timed out"}},
           required: [:message],
           additionalProperties: false
         }},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/activity` endpoint (retrieves the activity feed of a given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `{:activity_available, false}` if the address is a smart contract other than a Safe or an ERC-4337 account.
    - `{:error, :statement_timeout}` if the database aborted a feed query that took too long.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec activity(Plug.Conn.t(), map()) ::
          {:format, :error}
          | {:restricted_access, true}
          | {:activity_available, false}
          | {:error, :statement_timeout}
          | Plug.Conn.t()
  def activity(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Chain.hash_to_address(address_hash, Keyword.merge(@api_true, necessity_by_association: %{})) do
        {:ok, address} ->
          render_activity(conn, address, params)

        # the address may have user operations before it gets into the database
        _ ->
          render_activity(conn, %Address{hash: address_hash}, params)
      end
    end
  end

  defp render_activity(conn, address, params) do
    options =
      [paging_options: activity_paging_options(params), safe_account?: MasterCopy.safe_proxy?(address)]
      |> Keyword.merge(@api_true)
      |> fetch_scam_token_toggle(conn)
      |> maybe_override_page_size(Map.replace_lazy(params, :items_count, &min(&1, @activity_max_items_count)))

    paging_options = Keyword.fetch!(options, :paging_options)

    with {:ok, activity_available?} <- Activity.available?(address, @api_true),
         {:activity_available, true} <- {:activity_available, activity_available?},
         {:ok, user_operations} <- Activity.user_operations(address.hash, options),
         options = Keyword.put(options, :user_operations, user_operations),
         {:ok, results_plus_one, continuation} <- Activity.address_to_activity(address.hash, options) do
      other_params = Map.drop(params, @activity_paging_params)

      {items, next_page_params} =
        paginate_list(results_plus_one, other_params, paging_options, paging_function: &Activity.paging_params/1)

      # the feed stopped scanning before the page got full
      next_page_params = next_page_params || continuation_page_params(continuation, other_params)

      # the nested token transfers go along with the items, so that their addresses
      # and tokens are loaded together with the ones of the other token transfers
      items_with_nested =
        preload_activity_participants(items ++ Activity.nested_token_transfers(address.hash, items, options))

      # requested before the ENS names and metadata of the feed are added, which
      # the request bodies of the single transaction summary don't have either
      summaries = summaries(items_with_nested)

      {items, nested_token_transfers} = items_with_nested |> preload_activity_meta() |> Enum.split(Enum.count(items))

      conn
      |> put_status(200)
      |> render(:activity, %{
        items: items,
        nested_token_transfers: nested_token_transfers,
        summaries: summaries,
        next_page_params: next_page_params
      })
    end
  end

  defp activity_paging_options(%{block_number: block_number, transaction_index: transaction_index} = params) do
    %PagingOptions{
      PagingOptions.default_paging_options()
      | key: %{
          block_number: block_number,
          transaction_index: transaction_index,
          bundle_index: params[:bundle_index],
          user_operation_index: params[:user_operation_index],
          log_index: params[:log_index],
          index_in_batch: params[:index_in_batch],
          index: params[:index]
        }
    }
  end

  defp activity_paging_options(_params), do: PagingOptions.default_paging_options()

  defp continuation_page_params(nil, _params), do: nil

  defp continuation_page_params(continuation, params) do
    params
    |> delete_parameters_from_next_page_params()
    |> Map.merge(continuation)
  end

  defp summaries(items) do
    items_with_summary = for {type, item} <- items, type in [:transaction, :safe_transaction, :user_operation], do: item
    TransactionInterpretationService.interpret_batch(items_with_summary)
  end

  # Address participants are loaded per entity type, keeping the feed order.
  defp preload_activity_participants(items) do
    items
    |> Activity.batch_map([:transaction, :safe_transaction, :coin_transfer], fn transactions ->
      transactions
      |> Chain.select_repo(@api_true).preload(Map.keys(address_transactions_necessity_by_association()))
      |> Chain.preload_address_participants(
        @transaction_address_fields,
        @transaction_participant_necessity_by_association,
        @api_true
      )
    end)
    |> Activity.batch_map([:token_transfer], fn token_transfers ->
      token_transfers
      |> Chain.select_repo(@api_true).preload(token: reputation_association())
      |> Chain.preload_address_participants(
        @token_transfer_address_fields,
        @token_transfer_participant_necessity_by_association,
        @api_true
      )
      |> Instance.preload_nft(@api_true)
    end)
    |> Activity.batch_map([:user_operation], fn user_operations ->
      Chain.preload_address_participants(
        user_operations,
        @user_operation_address_fields,
        @user_operation_participant_necessity_by_association,
        @api_true
      )
    end)
    |> Activity.batch_map([:internal_transaction], fn internal_transactions ->
      Chain.preload_address_participants(
        internal_transactions,
        @internal_transaction_address_fields,
        @internal_transaction_participant_necessity_by_association,
        @api_true
      )
    end)
  end

  # ENS names and metadata of the address participants, per entity type.
  defp preload_activity_meta(items) do
    items
    |> Activity.batch_map(
      [:transaction, :safe_transaction, :coin_transfer],
      &maybe_preload_ens_and_metadata(&1, :transactions)
    )
    |> Activity.batch_map([:token_transfer], &maybe_preload_ens_and_metadata(&1, :token_transfers))
    |> Activity.batch_map([:internal_transaction], &maybe_preload_ens_and_metadata/1)
  end

  operation :logs,
    summary: "List event logs emitted by or involving a specific address",
    description: "Retrieves event logs emitted by or involving a specific address.",
    parameters:
      base_params() ++
        [address_hash_param(), topic_param()] ++ define_paging_params(["block_number", "index"]),
    responses: [
      ok:
        {"Event logs for the specified address, with pagination.", "application/json",
         paginated_response(
           items: Schemas.Log,
           include_pending_status?: true,
           next_page_params_example: %{"block_number" => 22_546_398, "index" => 268}
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/logs` endpoint (retrieves logs for a given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec logs(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def logs(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params),
         {:ok, topic} <- validate_optional_topic(params[:topic]) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          options =
            params
            |> paging_options()
            |> Keyword.merge(
              address_preloads: [:names, :smart_contract, proxy_implementations_smart_contracts_association()],
              transaction_preloads: [to_address: [:smart_contract, proxy_implementations_smart_contracts_association()]]
            )
            |> Keyword.merge(@api_true)
            |> Keyword.put(:topic, topic)

          highest_pending_block_number = LogsPendingStatusHelper.highest_pending_block_number(options[:paging_options])

          results_plus_one =
            Chain.address_to_logs(
              address_hash,
              false,
              Keyword.put(options, :exclude_queued_heights?, not is_nil(highest_pending_block_number))
            )

          {logs, next_page_params} = paginate_list(results_plus_one, params, options[:paging_options])

          conn
          |> put_status(200)
          |> put_view(TransactionView)
          |> render(:logs, %{
            logs: logs |> maybe_preload_ens_and_metadata(),
            next_page_params: next_page_params,
            pending_status?:
              LogsPendingStatusHelper.address_logs_pending?(highest_pending_block_number, logs, next_page_params)
          })

        _ ->
          conn
          |> put_status(200)
          |> put_view(TransactionView)
          |> render(:logs, %{
            logs: [],
            next_page_params: nil,
            pending_status?: false
          })
      end
    end
  end

  operation :blocks_validated,
    summary: "List blocks validated (mined) by a specific validator/miner address",
    description:
      "Retrieves blocks that were validated (mined) by a specific address. Useful for tracking validator/miner performance.",
    parameters: base_params() ++ [address_hash_param()] ++ define_paging_params(["block_number"]),
    responses: [
      ok:
        {"Blocks validated by the specified address, with pagination.", "application/json",
         paginated_response(
           items: Schemas.Block,
           next_page_params_example: %{"block_number" => 22_546_398}
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/blocks-validated` endpoint (retrieves validated by a given address blocks)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec blocks_validated(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def blocks_validated(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          full_options =
            [
              necessity_by_association: %{
                [miner: proxy_implementations_association()] => :optional,
                miner: :required,
                nephews: :optional,
                transactions: :optional,
                rewards: :optional
              }
            ]
            |> Keyword.merge(paging_options(params))
            |> Keyword.merge(@api_true)

          results_plus_one = Block.get_blocks_validated_by_address(full_options, address_hash)

          {blocks, next_page_params} = paginate_list(results_plus_one, params, full_options[:paging_options])

          conn
          |> put_status(200)
          |> put_view(BlockView)
          |> render(:blocks, %{blocks: blocks, next_page_params: next_page_params})

        _ ->
          conn
          |> put_status(200)
          |> put_view(BlockView)
          |> render(:blocks, %{blocks: [], next_page_params: nil})
      end
    end
  end

  operation :coin_balance_history,
    summary: "Get native coin balance history for an address showing all balance changes",
    description:
      "Retrieves historical native coin balance changes for a specific address, tracking how an address's balance has changed over time.",
    parameters: base_params() ++ [address_hash_param()] ++ define_paging_params(["block_number"]),
    responses: [
      ok:
        {"Historical coin balance changes for the specified address, with pagination.", "application/json",
         paginated_response(
           items: Schemas.CoinBalance,
           next_page_params_example: %{"block_number" => 22_546_398}
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/coin-balance-history` endpoint (retrieves coin balance history for given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec coin_balance_history(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def coin_balance_history(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          full_options = params |> paging_options() |> Keyword.merge(@api_true)

          results_plus_one = CoinBalance.address_hash_to_coin_balances(address_hash, full_options)

          {coin_balances, next_page_params} = paginate_list(results_plus_one, params, full_options[:paging_options])

          conn
          |> put_status(200)
          |> render(:coin_balances, %{coin_balances: coin_balances, next_page_params: next_page_params})

        _ ->
          conn
          |> put_status(200)
          |> render(:coin_balances, %{coin_balances: [], next_page_params: nil})
      end
    end
  end

  operation :coin_balance_history_by_day,
    summary: "Get daily native coin balance snapshots for an address from previous 10 days",
    description:
      "Retrieves daily snapshots of native coin balance for a specific address. Useful for generating balance-over-time charts.",
    parameters: [address_hash_param() | base_params()],
    responses: [
      ok:
        {"Daily coin balance history for the specified address.", "application/json",
         %Schema{
           type: :object,
           properties: %{
             days: %Schema{type: :integer, nullable: false},
             items: %Schema{type: :array, items: Schemas.CoinBalanceByDay}
           },
           nullable: false,
           additionalProperties: false
         }},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/coin-balance-history-by-day` endpoint (retrieves coin balance history by day for given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec coin_balance_history_by_day(Plug.Conn.t(), map()) ::
          {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def coin_balance_history_by_day(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          balances_by_day =
            address_hash
            |> Chain.address_to_balances_by_day(@api_true)

          conn
          |> put_status(200)
          |> render(:coin_balances_by_day, %{coin_balances_by_day: balances_by_day})

        _ ->
          conn
          |> put_status(200)
          |> render(:coin_balances_by_day, %{coin_balances_by_day: []})
      end
    end
  end

  operation :tokens,
    summary: "List token balances for an address with pagination and type filtering",
    description:
      "Retrieves token balances for a specific address with pagination and filtering by token type. Useful for displaying large token portfolios.",
    parameters:
      base_params() ++
        [address_hash_param(), token_type_param()] ++
        define_paging_params(["fiat_value_nullable", "id", "value"]),
    responses: [
      ok:
        {"Token balances for the specified address with pagination.", "application/json",
         paginated_response(
           items: Schemas.Address.TokenBalance,
           next_page_params_example: %{
             "fiat_value" => nil,
             "id" => 12_519_063_346,
             "value" => "3750000000000000000000"
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/tokens` endpoint (retrieves token balances for given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec tokens(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def tokens(conn, %{address_hash_param: address_hash_string} = params) do
    ip = AccessHelper.conn_to_ip_string(conn)

    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          results_plus_one =
            address_hash
            |> Chain.fetch_paginated_last_token_balances(
              params
              |> paging_options()
              |> Keyword.merge(token_transfers_types_options(params))
              |> Keyword.merge(@api_true)
              |> Keyword.merge(@token_preload_options)
              |> fetch_scam_token_toggle(conn)
            )

          TokenBalanceOnDemand.trigger_fetch(ip, address_hash)

          paging_opts =
            params
            |> paging_options()

          {tokens, next_page_params} =
            paginate_list(results_plus_one, params, paging_opts[:paging_options],
              paging_function: &paging_params_with_fiat_value/1
            )

          conn
          |> put_status(200)
          |> render(:tokens, %{tokens: tokens, next_page_params: next_page_params})

        _ ->
          conn
          |> put_status(200)
          |> render(:tokens, %{tokens: [], next_page_params: nil})
      end
    end
  end

  operation :withdrawals,
    summary: "List validator withdrawals involving a specific address",
    description:
      "Retrieves withdrawals involving a specific address, typically for proof-of-stake networks supporting validator withdrawals.",
    parameters:
      base_params() ++
        [address_hash_param()] ++
        define_paging_params(Schemas.Withdrawal.ChainTypeCustomizations.paging_params_names()),
    responses: [
      ok:
        {"Withdrawals for the specified address, with pagination. Note that receiver field is not included in this endpoint.",
         "application/json",
         paginated_response(
           items: Schemas.Withdrawal,
           next_page_params_example: Schemas.Withdrawal.ChainTypeCustomizations.next_page_params_example()
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/withdrawals` endpoint (retrieves withdrawals for given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec withdrawals(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def withdrawals(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          options = @api_true |> Keyword.merge(paging_options(params))
          withdrawals_plus_one = address_hash |> Chain.address_hash_to_withdrawals(options)

          {withdrawals, next_page_params} = paginate_list(withdrawals_plus_one, params, options[:paging_options])

          conn
          |> put_status(200)
          |> put_view(WithdrawalView)
          |> render(:withdrawals, %{
            withdrawals: withdrawals |> maybe_preload_ens_and_metadata(),
            next_page_params: next_page_params
          })

        _ ->
          conn
          |> put_status(200)
          |> put_view(WithdrawalView)
          |> render(:withdrawals, %{
            withdrawals: [],
            next_page_params: nil
          })
      end
    end
  end

  operation :addresses_list,
    summary: "List addresses holding native coins sorted by balance - top accounts",
    description: "Retrieves a paginated list of addresses holding the native coin, sorted by balance.",
    parameters:
      base_params() ++
        [sort_param(["balance", "transactions_count"]), order_param()] ++
        define_paging_params(["fetched_coin_balance", "address_hash", "transactions_count"]),
    responses: [
      ok:
        {"List of native coin holders with their balances, with pagination.", "application/json",
         SchemasHelper.extend_schema(
           paginated_response(
             items: Schemas.Address.TopAddress,
             next_page_params_example: %{
               "fetched_coin_balance" => "124355417998347240251800",
               "hash" => "0x59708733fbbf64378d9293ec56b977c011a08fd2",
               "transactions_count" => nil
             }
           ),
           properties: %{
             exchange_rate: Schemas.General.FloatStringNullable,
             total_supply: Schemas.General.FloatStringNullable
           },
           required: [:exchange_rate, :total_supply]
         )},
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses` endpoint (retrieves addresses list)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `Plug.Conn.t()` if the request is successful.
  """
  @spec addresses_list(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def addresses_list(conn, params) do
    options =
      params
      |> paging_options()
      |> Keyword.merge(@api_true)
      |> Keyword.merge(addresses_sorting(params))

    results_plus_one = Address.list_top_addresses(options)

    {addresses, next_page_params} = paginate_list(results_plus_one, params, options[:paging_options])

    exchange_rate = Market.get_coin_exchange_rate()
    total_supply = Chain.total_supply()

    conn
    |> put_status(200)
    |> render(:addresses, %{
      addresses: addresses |> maybe_preload_ens_and_metadata(),
      next_page_params: next_page_params,
      exchange_rate: exchange_rate,
      total_supply: total_supply
    })
  end

  operation :tabs_counters,
    summary: "Get counters for address tabs",
    description:
      "Retrieves counters for various address-related entities (max counter value is 51). `internal_transactions_count` covers all internal transactions, `non_zero_value_internal_transactions_count` leaves out zero-value calls, matching the internal transactions list requested with `include_zero_value=false`.",
    parameters: [address_hash_param() | base_params()],
    responses: [
      ok: {"Counters for address tabs.", "application/json", Schemas.Address.TabsCounters},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/tabs-counters` endpoint (retrieves counter for each entity (max counter value is 51) for given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec tabs_counters(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def tabs_counters(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          counters_json =
            address_hash
            |> Counters.address_limited_counters(@api_true |> fetch_scam_token_toggle(conn))
            |> Enum.reduce(%{}, fn {counter_name, counter_value}, acc ->
              @counter_name_to_json_field_name
              |> Map.fetch(counter_name)
              # credo:disable-for-next-line
              |> case do
                {:ok, json_field_name} ->
                  Map.put(acc, json_field_name, counter_value)

                :error ->
                  acc
              end
            end)

          conn
          |> put_status(200)
          |> json(counters_json)

        _ ->
          counters_json =
            @counter_name_to_json_field_name
            |> Enum.reduce(%{}, fn {_counter_type, json_field}, acc ->
              Map.put(acc, json_field, 0)
            end)

          conn
          |> put_status(200)
          |> json(counters_json)
      end
    end
  end

  operation :nft_list,
    summary: "List NFTs owned by a specific address with optional type filtering",
    description:
      "Retrieves a list of NFTs (non-fungible tokens) owned by a specific address, with optional filtering by token type.",
    parameters:
      base_params() ++
        [address_hash_param(), nft_token_type_param()] ++
        define_paging_params(["token_contract_address_hash", "token_id", "token_type"]),
    responses: [
      ok:
        {"NFTs owned by the specified address, with pagination.", "application/json",
         paginated_response(
           items: Schemas.TokenInstanceInList,
           next_page_params_example: %{
             "token_contract_address_hash" => "0x1ffe11b9fb7f6ff1b153ab8608cf403ecaf9d44a",
             "token_id" => "24950",
             "token_type" => "ERC-721"
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/nft` endpoint (retrieves NFTs for given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec nft_list(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def nft_list(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          results_plus_one =
            Instance.nft_list(
              address_hash,
              params
              |> paging_options()
              |> Keyword.merge(nft_types_options(params))
              |> Keyword.merge(@api_true)
              |> Keyword.merge(@nft_necessity_by_association)
              |> fetch_scam_token_toggle(conn)
            )

          nft_paging_opts = paging_options(params)

          {nfts, next_page_params} =
            paginate_list(results_plus_one, params, nft_paging_opts[:paging_options],
              paging_function: &Instance.nft_list_next_page_params/1
            )

          conn
          |> put_status(200)
          |> render(:nft_list, %{token_instances: nfts, next_page_params: next_page_params})

        _ ->
          conn
          |> put_status(200)
          |> render(:nft_list, %{token_instances: [], next_page_params: nil})
      end
    end
  end

  operation :nft_collections,
    summary: "List NFTs owned by an address grouped by collection/project",
    description:
      "Retrieves NFTs owned by a specific address, organized by collection. Useful for displaying an address's NFT portfolio grouped by project.",
    parameters:
      base_params() ++
        [address_hash_param(), nft_token_type_param()] ++
        define_paging_params(["token_contract_address_hash", "token_type"]),
    responses: [
      ok:
        {"NFTs owned by the specified address, grouped by collection, with pagination.", "application/json",
         paginated_response(
           items: Schemas.NFTCollection,
           next_page_params_example: %{
             "token_contract_address_hash" => "0x1ffe11b9fb7f6ff1b153ab8608cf403ecaf9d44a",
             "token_type" => "ERC-721"
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/nft/collections` endpoint (retrieves NFTs grouped by collections for given address)

  ## Parameters

    - conn: The connection struct.
    - params: A map containing the parameters for the request.

  ## Returns

    - `{:format, :error}` if provided address_hash is invalid.
    - `{:restricted_access, true}` if access is restricted.
    - `Plug.Conn.t()` if the request is successful.
  """
  @spec nft_collections(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def nft_collections(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params) do
      case Address.check_address_exists(address_hash, @api_true) do
        :ok ->
          results_plus_one =
            Instance.nft_collections(
              address_hash,
              params
              |> paging_options()
              |> Keyword.merge(nft_types_options(params))
              |> Keyword.merge(@api_true)
              |> Keyword.merge(@nft_necessity_by_association)
              |> fetch_scam_token_toggle(conn)
            )

          collections_paging_opts = paging_options(params)

          {collections, next_page_params} =
            paginate_list(results_plus_one, params, collections_paging_opts[:paging_options],
              paging_function: &Instance.nft_collections_next_page_params/1
            )

          conn
          |> put_status(200)
          |> render(:nft_collections, %{collections: collections, next_page_params: next_page_params})

        _ ->
          conn
          |> put_status(200)
          |> render(:nft_collections, %{collections: [], next_page_params: nil})
      end
    end
  end

  operation :celo_election_rewards,
    summary: "List Celo election rewards for a specific address",
    description: "Retrieves Celo election rewards for a specific address.",
    parameters:
      base_params() ++
        [address_hash_param()] ++
        define_paging_params(["epoch_number", "amount", "associated_account_address_hash", "type"]),
    responses: [
      ok:
        {"Celo election rewards for the specified address.", "application/json",
         paginated_response(
           items: Schemas.Celo.ElectionReward,
           next_page_params_example: %{
             "epoch_number" => 100,
             "amount" => "1000000000000000000",
             "associated_account_address_hash" => "0x1234567890123456789012345678901234567890",
             "type" => "validator"
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles GET requests to `/api/v2/addresses/:address_hash_param/celo/election-rewards` endpoint.
  """
  @spec celo_election_rewards(Plug.Conn.t(), map()) :: {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def celo_election_rewards(conn, %{address_hash_param: address_hash_string} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_string, params),
         :ok <- Address.check_address_exists(address_hash, api?: true) do
      full_options =
        @celo_election_rewards_options
        |> Keyword.put(
          :paging_options,
          celo_election_rewards_paging_options(params)
        )
        |> maybe_override_page_size(params)

      results_plus_one = CeloElectionReward.address_hash_to_rewards(address_hash, full_options)

      filtered_params =
        params
        |> Map.drop([
          "epoch_number",
          "amount",
          "associated_account_address_hash",
          "type"
        ])

      {rewards, next_page_params} =
        paginate_list(results_plus_one, filtered_params, full_options[:paging_options],
          paging_function:
            &%{
              epoch_number: &1.epoch_number,
              amount: &1.amount,
              associated_account_address_hash: &1.associated_account_address_hash,
              type: &1.type
            }
        )

      conn
      |> put_status(200)
      |> put_view(CeloView)
      |> render(:celo_address_election_rewards, %{
        rewards: rewards,
        next_page_params: next_page_params
      })
    end
  end

  @spec celo_election_rewards_paging_options(map()) :: PagingOptions.t()
  defp celo_election_rewards_paging_options(params) do
    with {:ok, epoch_number_string} <- fetch_key(params, ["epoch_number", :epoch_number]),
         {:ok, amount_string} <- fetch_key(params, ["amount", :amount]),
         {:ok, associated_account_address_hash_string} <-
           fetch_key(params, ["associated_account_address_hash", :associated_account_address_hash]),
         {:ok, type_string} <- fetch_key(params, ["type", :type]),
         {:ok, epoch_number} <- parse_non_negative_integer_string(epoch_number_string),
         {:ok, amount} <- FiatValue.cast(amount_string),
         {:ok, associated_account_address_hash} <- Hash.Address.cast(associated_account_address_hash_string),
         {:ok, type} <- parse_celo_reward_type_string(type_string) do
      %{
        PagingOptions.default_paging_options()
        | key: %{
            epoch_number: epoch_number,
            amount: amount,
            associated_account_address_hash: associated_account_address_hash,
            type: type
          }
      }
    else
      _ ->
        PagingOptions.default_paging_options()
    end
  end

  defp fetch_key(map, keys) when is_list(keys) do
    Enum.find_value(keys, :error, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} -> {:ok, value}
        :error -> nil
      end
    end)
  end

  @spec parse_non_negative_integer_string(String.t()) :: {:ok, non_neg_integer()} | :error
  defp parse_non_negative_integer_string(value) when is_binary(value),
    do: safe_parse_non_negative_integer(value)

  defp parse_non_negative_integer_string(_), do: :error

  @spec parse_celo_reward_type_string(String.t() | atom()) :: {:ok, CeloElectionReward.type()} | :error
  defp parse_celo_reward_type_string(value) when is_atom(value) do
    if value in CeloElectionReward.types(), do: {:ok, value}, else: :error
  end

  defp parse_celo_reward_type_string(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> String.replace("-", "_")
    |> CeloElectionReward.type_from_string()
  end

  defp parse_celo_reward_type_string(_), do: :error

  operation :beacon_deposits,
    summary: "List Beacon Deposits for a specific address",
    description: "Retrieves Beacon deposits for a specific address.",
    parameters:
      base_params() ++
        [address_hash_param()] ++
        define_paging_params(["deposit_index"]),
    responses: [
      ok:
        {"Beacon deposits for the specified address.", "application/json",
         paginated_response(
           items: Schemas.Beacon.Deposit,
           next_page_params_example: %{
             "index" => 123
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      forbidden: ForbiddenResponse.response()
    ]

  @doc """
  Handles `api/v2/addresses/:address_hash_param/beacon/deposits` endpoint.
  Fetches beacon deposits for a given address with pagination support.

  This endpoint retrieves all beacon deposits originating from the specified
  address. The results include preloaded associations for both the from_address
  and withdrawal_address, including scam badges, names, smart contracts, and
  proxy implementations. The response is paginated and may include ENS and
  metadata enrichment if those services are enabled.

  ## Parameters
  - `conn`: The Plug connection.
  - `params`: A map containing:
    - `address_hash_param`: The address hash string to fetch deposits for.
    - Optional pagination parameter:
      - `index`: non-negative integer, the starting index for pagination.

  ## Returns
  - `{:format, :error}` - If the address hash format is invalid.
  - `{:restricted_access, true}` - If the address is restricted from access.
  - `Plug.Conn.t()` - A 200 response with rendered deposits and pagination
    information when successful.
  """
  @spec beacon_deposits(Plug.Conn.t(), map()) ::
          {:format, :error} | {:restricted_access, true} | Plug.Conn.t()
  def beacon_deposits(conn, %{address_hash_param: address_hash_param} = params) do
    with {:ok, address_hash} <- validate_address_hash(address_hash_param, params) do
      full_options =
        [
          necessity_by_association: %{
            [from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]] => :optional,
            [withdrawal_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]] =>
              :optional
          },
          api?: true
        ]
        |> Keyword.merge(DepositController.paging_options(params))

      deposit_plus_one = Deposit.from_address_hash(address_hash, full_options)

      {deposits, next_page_params} =
        paginate_list(deposit_plus_one, params, full_options[:paging_options],
          paging_function: DepositController.paging_function()
        )

      conn
      |> put_status(200)
      |> put_view(DepositView)
      |> render(:deposits, %{
        deposits: deposits |> maybe_preload_ens_and_metadata(),
        next_page_params: next_page_params
      })
    end
  end

  # Checks if this address hash string is valid, and this address is not prohibited.
  # Returns the `{:ok, address_hash}` if address hash passed all the checks.
  # Returns {:ok, _} response even if the address is not present in the database.
  @spec validate_address_hash(String.t(), any()) ::
          {:format, :error}
          | {:restricted_access, true}
          | {:ok, Hash.t()}
  defp validate_address_hash(address_hash_string, params) do
    with {:format, {:ok, address_hash}} <- {:format, Chain.string_to_address_hash(address_hash_string)},
         {:ok, false} <- AccessHelper.restricted_access?(address_hash_string, params) do
      {:ok, address_hash}
    end
  end

  # Checks if this address hash string is valid, and this address is not prohibited.
  # Returns the `{:ok, nil}` if first argument is `nil`.
  # Returns the `{:ok, address_hash}` if address hash passed all the checks.
  # Returns {:ok, _} response even if the address is not present in the database.
  @spec validate_optional_address_hash(nil | String.t(), any()) ::
          {:format, :error}
          | {:restricted_access, true}
          | {:ok, nil | Hash.t()}
  defp validate_optional_address_hash(address_hash_string, params) do
    case address_hash_string do
      nil ->
        {:ok, nil}

      _ ->
        validate_address_hash(address_hash_string, params)
    end
  end

  @spec validate_optional_topic(nil | String.t()) :: {:ok, nil | Hash.Full.t()} | {:format, :error}
  defp validate_optional_topic(topic) do
    topic = if is_binary(topic), do: String.trim(topic), else: topic

    case topic do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      "null" ->
        {:ok, nil}

      _ ->
        with {:format, {:ok, topic}} <- {:format, Chain.string_to_full_hash(topic)} do
          {:ok, topic}
        end
    end
  end
end
