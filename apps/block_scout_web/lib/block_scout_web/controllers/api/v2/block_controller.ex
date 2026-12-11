# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.BlockController do
  use BlockScoutWeb, :controller

  use Utils.CompileTimeEnvHelper,
    chain_type: [:explorer, :chain_type],
    chain_identity: [:explorer, :chain_identity]

  use Utils.RuntimeEnvHelper, chain_type: [:explorer, :chain_type]
  use OpenApiSpex.ControllerSpecs

  import BlockScoutWeb.Chain,
    only: [
      paginate_list: 3,
      paginate_list: 4,
      paging_options: 1,
      param_to_block_number: 2,
      put_key_value_to_paging_options: 3,
      parse_block_hash_or_number_param: 1,
      block_to_internal_transactions: 2
    ]

  import BlockScoutWeb.PagingHelper,
    only: [
      select_block_type: 1,
      type_filter_options: 1,
      internal_transaction_type_options: 1,
      internal_transaction_call_type_options: 1
    ]

  import Explorer.Chain.Address.MetadataPreloader,
    only: [maybe_preload_ens_and_metadata: 1, maybe_preload_ens_and_metadata: 2]

  import Explorer.Chain.Address.Reputation, only: [reputation_association: 0]

  alias BlockScoutWeb.API.V2.{
    Ethereum.DepositController,
    Ethereum.DepositView,
    InternalTransactionsPendingStatusHelper,
    TransactionView,
    WithdrawalView
  }

  alias BlockScoutWeb.Schemas.API.V2.ErrorResponses.NotFoundResponse
  alias BlockScoutWeb.Schemas.API.V2.ErrorResponses.NotImplementedResponse
  alias Explorer.Chain
  alias Explorer.Chain.Arbitrum.Reader.API.Settlement, as: ArbitrumSettlementReader
  alias Explorer.Chain.Beacon.Deposit
  alias Explorer.Chain.{Block, InternalTransaction, Transaction}
  alias Explorer.Chain.Cache.{BlockNumber, Counters.AverageBlockTime}
  alias Explorer.Chain.Optimism.TransactionBatch, as: OptimismTransactionBatch
  alias Explorer.Chain.Scroll.Reader, as: ScrollReader
  alias Timex.Duration

  case @chain_type do
    :ethereum ->
      @chain_type_transaction_necessity_by_association %{
        :beacon_blob_transaction => :optional
      }
      @chain_type_block_necessity_by_association %{
        [transactions: :beacon_blob_transaction] => :optional,
        :beacon_deposits => :optional
      }

    :optimism ->
      if @chain_identity == {:optimism, :celo} do
        @chain_type_transaction_necessity_by_association %{
          [gas_token: reputation_association()] => :optional
        }
      else
        @chain_type_transaction_necessity_by_association %{}
      end

      @chain_type_block_necessity_by_association %{
        :op_frame_sequence => :optional
      }

    :zksync ->
      @chain_type_transaction_necessity_by_association %{}
      @chain_type_block_necessity_by_association %{
        :zksync_batch => :optional,
        :zksync_commit_transaction => :optional,
        :zksync_prove_transaction => :optional,
        :zksync_execute_transaction => :optional
      }

    :arbitrum ->
      @chain_type_transaction_necessity_by_association %{}
      @chain_type_block_necessity_by_association %{
        :arbitrum_batch => :optional,
        :arbitrum_commitment_transaction => :optional
      }

    :zilliqa ->
      @chain_type_transaction_necessity_by_association %{}
      @chain_type_block_necessity_by_association %{
        :zilliqa_quorum_certificate => :optional,
        :zilliqa_aggregate_quorum_certificate => :optional,
        [zilliqa_aggregate_quorum_certificate: [:nested_quorum_certificates]] => :optional
      }

    _ ->
      @chain_type_transaction_necessity_by_association %{}
      @chain_type_block_necessity_by_association %{}
  end

  @internal_transaction_address_preloads [
    address_preloads: [
      created_contract_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
      from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
      to_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]
    ]
  ]

  @api_true [api?: true]

  # The resolved payer of an EIP-8430 transaction. Its hash is a virtual field
  # that `Transaction.preload_eip_8430_transactions/2` fills, so
  # `necessity_by_association` cannot load the address.
  @resolved_payer_address_fields [{:resolved_payer_address_hash, :resolved_payer_address}]

  # The same address associations as `from_address` and `to_address` have in
  # `transaction_necessity_by_association/0`.
  @resolved_payer_necessity_by_association %{
    :scam_badge => :optional,
    :names => :optional,
    proxy_implementations_association() => :optional
  }

  @block_params [
    necessity_by_association:
      %{
        [miner: [:names, :smart_contract, proxy_implementations_association()]] => :optional,
        :uncles => :optional,
        :nephews => :optional,
        :rewards => :optional,
        :transactions => :optional,
        :withdrawals => :optional,
        :internal_transactions => :optional
      }
      |> Map.merge(@chain_type_block_necessity_by_association),
    api?: true
  ]

  action_fallback(BlockScoutWeb.API.V2.FallbackController)

  plug(OpenApiSpex.Plug.CastAndValidate, json_render_error_v2: true)

  tags(["blocks"])

  operation :block,
    summary: "Retrieves detailed information for a specific block identified by its number or hash.",
    description:
      "Retrieves detailed information for a specific block, including transactions, internal transactions, and metadata.",
    parameters: [block_hash_or_number_param() | base_params()],
    responses: [
      ok: {"Detailed information about the specified block.", "application/json", Schemas.Block.Response},
      unprocessable_entity: JsonErrorResponse.response(),
      not_found: NotFoundResponse.response()
    ]

  @doc """
  Function to handle GET requests to `/api/v2/blocks/:block_hash_or_number_param` endpoint.
  """
  @spec block(Plug.Conn.t(), map()) ::
          {:error, :not_found | {:invalid, :hash | :number}}
          | {:lost_consensus, {:error, :not_found} | {:ok, Explorer.Chain.Block.t()}}
          | Plug.Conn.t()
  def block(conn, %{block_hash_or_number_param: block_hash_or_number}) do
    with {:ok, block} <- block_param_to_block(block_hash_or_number, @block_params) do
      conn
      |> put_status(200)
      |> render(:block, %{block: with_chain_type_virtual_fields(block)})
    end
  end

  # Fills the virtual fields of the block that depend on the chain type.
  #
  # For Arbitrum, the field `arbitrum_confirmation_transaction` gets the parent
  # chain transaction that confirms the block. The confirmation is not an
  # association of the block, so the controller reads it after the main query.
  @spec with_chain_type_virtual_fields(Block.t()) :: Block.t()
  defp with_chain_type_virtual_fields(block) do
    do_with_chain_type_virtual_fields(block, chain_type())
  end

  defp do_with_chain_type_virtual_fields(%Block{number: number} = block, :arbitrum) do
    Map.put(
      block,
      :arbitrum_confirmation_transaction,
      ArbitrumSettlementReader.confirmation_transaction_for_rollup_block(number)
    )
  end

  defp do_with_chain_type_virtual_fields(block, _chain_type), do: block

  defp fetch_block(:hash, hash, params) do
    Chain.hash_to_block(hash, params)
  end

  defp fetch_block(:number, number, params) do
    case Chain.number_to_block(number, params) do
      {:ok, _block} = ok_response ->
        ok_response

      _ ->
        {:lost_consensus, Block.nonconsensus_block_by_number(number, @api_true)}
    end
  end

  operation :blocks,
    summary: "List blocks with optional filtering by block type",
    description: """
    Retrieves a paginated list of blocks ordered by descending block number.

    When the `type` query parameter is omitted, only main-chain consensus blocks
    (equivalent to `type=block`) are returned. Use `type=uncle` to list ommer
    blocks (valid but not in the main chain) and `type=reorg` to list blocks
    that lost consensus during a chain reorganization.

    Pagination is cursor-based: the response contains `next_page_params` with
    `block_number` — pass these back as query parameters on
    the next request to fetch the following page.
    """,
    parameters:
      base_params() ++
        [block_type_param()] ++
        define_paging_params(["block_number"]),
    responses: [
      ok:
        {"List of blocks with pagination information.", "application/json",
         paginated_response(
           items: Schemas.Block,
           next_page_params_example: %{
             "block_number" => 22_566_361
           }
         )},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
  Function to handle GET requests to `/api/v2/blocks` endpoint.
  """
  @spec blocks(Plug.Conn.t(), any()) :: Plug.Conn.t()
  def blocks(conn, params) do
    full_options = select_block_type(params)

    options =
      full_options
      |> Keyword.merge(paging_options(params))
      |> Keyword.merge(@api_true)

    blocks_plus_one = Chain.list_blocks(options)

    {blocks, next_page_params} = paginate_list(blocks_plus_one, params, options[:paging_options])

    conn
    |> put_status(200)
    |> render(:blocks, %{
      blocks: blocks |> maybe_preload_ens_and_metadata(:blocks),
      next_page_params: next_page_params
    })
  end

  operation :arbitrum_batch,
    summary: "List L2 blocks in an Arbitrum batch",
    description: "Retrieves L2 blocks that are bound to a specific Arbitrum batch number.",
    parameters:
      base_params() ++
        [batch_number_param()] ++
        define_paging_params(["block_number"]),
    responses: [
      ok:
        {"L2 blocks in the specified Arbitrum batch.", "application/json",
         paginated_response(
           items: Schemas.Block,
           next_page_params_example: %{
             "block_number" => 22_566_361
           }
         )},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/blocks/arbitrum-batch/:batch_number_param` endpoint.
    It renders the list of L2 blocks bound to the specified batch.
  """
  @spec arbitrum_batch(Plug.Conn.t(), any()) :: Plug.Conn.t()
  def arbitrum_batch(conn, %{batch_number_param: batch_number} = params) do
    # todo: remove select_block_type() as it is actually not processed in the endpoint
    full_options =
      params
      |> select_block_type()
      |> Keyword.merge(paging_options(params))

    {blocks, next_page_params} =
      batch_number
      |> ArbitrumSettlementReader.batch_blocks(full_options)
      |> paginate_list(params, full_options[:paging_options])

    conn
    |> put_status(200)
    |> render(:blocks, %{
      blocks: blocks |> maybe_preload_ens_and_metadata(:blocks),
      next_page_params: next_page_params
    })
  end

  operation :optimism_batch,
    summary: "List L2 blocks in an Optimism batch",
    description: "Retrieves L2 blocks that are bound to a specific Optimism batch number.",
    parameters:
      base_params() ++
        [batch_number_param()] ++
        define_paging_params(["block_number"]),
    responses: [
      ok:
        {"L2 blocks in the specified Optimism batch.", "application/json",
         paginated_response(
           items: Schemas.Block,
           next_page_params_example: %{
             "block_number" => 22_566_361
           }
         )},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/blocks/optimism-batch/:batch_number_param` endpoint.
    It renders the list of L2 blocks bound to the specified batch.
  """
  @spec optimism_batch(Plug.Conn.t(), any()) :: Plug.Conn.t()
  def optimism_batch(conn, %{batch_number_param: batch_number} = params) do
    # todo: remove select_block_type() as it is actually not processed in the endpoint
    full_options =
      params
      |> select_block_type()
      |> Keyword.merge(paging_options(params))
      |> Keyword.merge(@api_true)

    {blocks, next_page_params} =
      batch_number
      |> OptimismTransactionBatch.batch_blocks(full_options)
      |> paginate_list(params, full_options[:paging_options])

    conn
    |> put_status(200)
    |> render(:blocks, %{
      blocks: blocks |> maybe_preload_ens_and_metadata(:blocks),
      next_page_params: next_page_params
    })
  end

  operation :scroll_batch,
    summary: "List L2 blocks in a Scroll batch",
    description: "Retrieves L2 blocks that are bound to a specific Scroll batch number.",
    parameters:
      base_params() ++
        [batch_number_param()] ++
        define_paging_params(["block_number"]),
    responses: [
      ok:
        {"L2 blocks in the specified Scroll batch.", "application/json",
         paginated_response(
           items: Schemas.Block,
           next_page_params_example: %{
             "block_number" => 22_566_361
           }
         )},
      unprocessable_entity: JsonErrorResponse.response()
    ]

  @doc """
    Function to handle GET requests to `/api/v2/blocks/scroll-batch/:batch_number_param` endpoint.
    It renders the list of L2 blocks bound to the specified batch.
  """
  @spec scroll_batch(Plug.Conn.t(), any()) :: Plug.Conn.t()
  def scroll_batch(conn, %{batch_number_param: batch_number} = params) do
    # todo: remove select_block_type() as it is actually not processed in the endpoint
    full_options =
      params
      |> select_block_type()
      |> Keyword.merge(paging_options(params))
      |> Keyword.merge(@api_true)

    {blocks, next_page_params} =
      batch_number
      |> ScrollReader.batch_blocks(full_options)
      |> paginate_list(params, full_options[:paging_options])

    conn
    |> put_status(200)
    |> render(:blocks, %{
      blocks: blocks |> maybe_preload_ens_and_metadata(:blocks),
      next_page_params: next_page_params
    })
  end

  operation :transactions,
    summary: "List transactions and tx details included in a specific block",
    description: "Retrieves transactions included in a specific block, ordered by transaction index.",
    parameters:
      base_params() ++
        [block_hash_or_number_param(), block_transaction_type_param()] ++
        define_paging_params(["block_number", "index"]),
    responses: [
      ok:
        {"Transactions in the specified block, with pagination.", "application/json",
         paginated_response(
           items: Schemas.Transaction,
           next_page_params_example: %{
             "block_number" => 12_345_678,
             "index" => 103
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      not_found: NotFoundResponse.response()
    ]

  @doc """
  Function to handle GET requests to `/api/v2/blocks/:block_hash_or_number_param/transactions` endpoint.
  """
  @spec transactions(Plug.Conn.t(), map()) ::
          {:error, :not_found | {:invalid, :hash | :number}}
          | {:lost_consensus, {:error, :not_found} | {:ok, Explorer.Chain.Block.t()}}
          | Plug.Conn.t()
  def transactions(conn, %{block_hash_or_number_param: block_hash_or_number} = params) do
    with {:ok, block} <- block_param_to_block(block_hash_or_number) do
      full_options =
        transaction_necessity_by_association()
        |> Keyword.merge(put_key_value_to_paging_options(paging_options(params), :is_index_in_asc_order, true))
        |> Keyword.merge(type_filter_options(params))
        |> Keyword.merge(@api_true)

      transactions_plus_one = Chain.block_to_transactions(block.hash, full_options, false)

      {transactions, next_page_params} = paginate_list(transactions_plus_one, params, full_options[:paging_options])

      conn
      |> put_status(200)
      |> put_view(TransactionView)
      |> render(:transactions, %{
        transactions: transactions |> preload_resolved_payers() |> maybe_preload_ens_and_metadata(:transactions),
        next_page_params: next_page_params
      })
    end
  end

  operation :internal_transactions,
    summary: "List internal transactions in a specific block",
    description:
      "Retrieves internal transactions included in a specific block with optional filtering by type and call type.",
    parameters:
      base_params() ++
        [
          block_hash_or_number_param(),
          internal_transaction_type_param(),
          internal_transaction_call_type_param(),
          include_zero_value_param()
        ] ++
        define_paging_params(["transaction_index", "index"]),
    responses: [
      ok:
        {"Internal transactions in the specified block.", "application/json",
         paginated_response(
           items: Schemas.InternalTransaction,
           include_pending_status?: true,
           next_page_params_example: %{
             "transaction_index" => 3,
             "index" => 8
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      not_found: NotFoundResponse.response()
    ]

  @doc """
  Function to handle GET requests to `/api/v2/blocks/:block_hash_or_number_param/internal-transactions` endpoint.
  Query params:
   - `type` - Filters internal transactions by type. Possible values: (#{Explorer.Chain.InternalTransaction.Type.values()})
   - `call_type` - Filters internal transactions by call type. Possible values: (#{Explorer.Chain.InternalTransaction.CallType.values()})
  These two filters are mutually exclusive. If both are set, call_type takes priority, and type will be ignored.
  """
  @spec internal_transactions(Plug.Conn.t(), map()) ::
          {:error, :not_found | {:invalid, :hash | :number}}
          | {:lost_consensus, {:error, :not_found} | {:ok, Explorer.Chain.Block.t()}}
          | Plug.Conn.t()
  def internal_transactions(conn, %{block_hash_or_number_param: block_hash_or_number} = params) do
    with {:ok, block} <- block_param_to_block(block_hash_or_number) do
      full_options =
        @internal_transaction_address_preloads
        |> Keyword.merge(paging_options(params))
        |> Keyword.merge(@api_true)
        |> Keyword.merge(internal_transaction_type_options(params))
        |> Keyword.merge(internal_transaction_call_type_options(params))
        |> Keyword.put(:include_zero_value, Map.get(params, :include_zero_value, true))

      internal_transactions_plus_one = block_to_internal_transactions(block, full_options)

      {internal_transactions, next_page_params} =
        paginate_list(internal_transactions_plus_one, params, full_options[:paging_options],
          paging_function: &InternalTransaction.internal_transaction_to_block_paging_options/1
        )

      pending_status? =
        InternalTransactionsPendingStatusHelper.block_internal_transactions_pending?(
          internal_transactions,
          block.number
        )

      conn
      |> put_status(200)
      |> put_view(TransactionView)
      |> render(:internal_transactions, %{
        internal_transactions: internal_transactions,
        next_page_params: next_page_params,
        block: block,
        pending_status?: pending_status?
      })
    end
  end

  operation :withdrawals,
    summary: "List validator withdrawals including amounts, index and receiver details processed in a specific block",
    description: "Retrieves withdrawals processed in a specific block (typically for proof-of-stake networks).",
    parameters:
      base_params() ++
        [block_hash_or_number_param()] ++
        define_paging_params(Schemas.Withdrawal.ChainTypeCustomizations.paging_params_names()),
    responses: [
      ok:
        {"Withdrawals in the specified block, with pagination. Note that block_number and timestamp fields are not included in this endpoint.",
         "application/json",
         paginated_response(
           items: Schemas.Withdrawal,
           next_page_params_example: Schemas.Withdrawal.ChainTypeCustomizations.next_page_params_example()
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      not_found: NotFoundResponse.response()
    ]

  @doc """
  Function to handle GET requests to `/api/v2/blocks/:block_hash_or_number_param/withdrawals` endpoint.
  """
  @spec withdrawals(Plug.Conn.t(), map()) ::
          {:error, :not_found | {:invalid, :hash | :number}}
          | {:lost_consensus, {:error, :not_found} | {:ok, Explorer.Chain.Block.t()}}
          | Plug.Conn.t()
  def withdrawals(conn, %{block_hash_or_number_param: block_hash_or_number} = params) do
    with {:ok, block} <- block_param_to_block(block_hash_or_number) do
      full_options =
        [
          necessity_by_association: %{
            [address: [:names, :smart_contract, proxy_implementations_association()]] => :optional
          },
          api?: true
        ]
        |> Keyword.merge(paging_options(params))

      withdrawals_plus_one = Chain.block_to_withdrawals(block.hash, full_options)

      {withdrawals, next_page_params} = paginate_list(withdrawals_plus_one, params, full_options[:paging_options])

      conn
      |> put_status(200)
      |> put_view(WithdrawalView)
      |> render(:withdrawals, %{
        withdrawals: withdrawals |> maybe_preload_ens_and_metadata(),
        next_page_params: next_page_params
      })
    end
  end

  operation :block_countdown,
    summary: "Get countdown information for a target block number",
    description:
      "Calculates the estimated time remaining until a specified block number is reached based on current block and average block time.",
    parameters: [block_number_param() | base_params()],
    responses: [
      ok: {"Block countdown information.", "application/json", Schemas.Block.Countdown},
      unprocessable_entity: JsonErrorResponse.response(),
      not_found: NotFoundResponse.response(),
      not_implemented: NotImplementedResponse.response()
    ]

  @doc """
  Function to handle GET requests to `/api/v2/blocks/:block_number_param/countdown` endpoint.
  Calculates the estimated time remaining until a specified block number is reached
  based on the current block number and average block time.

  ## Parameters
  - `conn`: The connection struct
  - `params`: Map containing the target block number

  ## Returns
  - Renders countdown data with current block, target block, remaining blocks, and estimated time
  - Returns appropriate error responses via fallback controller for various failure cases
  """
  @spec block_countdown(Plug.Conn.t(), map()) ::
          Plug.Conn.t()
          | {:format, {:error, :invalid}}
          | {:max_block, nil}
          | {:average_block_time, {:error, :disabled}}
          | {:remaining_blocks, 0}
  def block_countdown(conn, %{block_number_param: block_number}) do
    with {:format, {:ok, target_block_number}} <- {:format, param_to_block_number(block_number, false)},
         {:max_block, current_block_number} when not is_nil(current_block_number) <-
           {:max_block, BlockNumber.get_max()},
         {:average_block_time, average_block_time} when is_struct(average_block_time) <-
           {:average_block_time, AverageBlockTime.average_block_time()},
         {:remaining_blocks, remaining_blocks} when remaining_blocks > 0 <-
           {:remaining_blocks, target_block_number - current_block_number} do
      estimated_time_in_sec = Float.round(remaining_blocks * Duration.to_seconds(average_block_time), 1)

      render(conn, :block_countdown,
        current_block: current_block_number,
        countdown_block: target_block_number,
        remaining_blocks: remaining_blocks,
        estimated_time_in_sec: estimated_time_in_sec
      )
    end
  end

  operation :beacon_deposits,
    summary: "List beacon deposits in a specific block",
    description: "Retrieves beacon deposits included in a specific block with pagination support.",
    parameters:
      base_params() ++
        [block_hash_or_number_param()] ++
        define_paging_params(["index"]),
    responses: [
      ok:
        {"Beacon deposits in the specified block.", "application/json",
         paginated_response(
           items: Schemas.Beacon.Deposit,
           next_page_params_example: %{
             "index" => 123
           }
         )},
      unprocessable_entity: JsonErrorResponse.response(),
      not_found: NotFoundResponse.response()
    ]

  @doc """
  Handles `api/v2/blocks/:block_hash_or_number_param/beacon/deposits` endpoint.
  Fetches beacon deposits included in a specific block with pagination support.

  This endpoint retrieves all beacon deposits that were included in the
  specified block. The block can be identified by either its hash or number.
  The results include preloaded associations for both the from_address and
  withdrawal_address, including scam badges, names, smart contracts, and proxy
  implementations. The response is paginated and may include ENS and metadata
  enrichment if those services are enabled.

  ## Parameters
  - `conn`: The Plug connection.
  - `params`: A map containing:
    - `"block_hash_or_number_param"`: The block identifier (hash or number) to fetch
      deposits from.
    - Optional pagination parameter:
      - `"index"`: non-negative integer, the starting index for pagination.

  ## Returns
  - `{:error, :not_found}` - If the block is not found.
  - `{:error, {:invalid, :hash | :number}}` - If the block identifier format is
    invalid.
  - `{:lost_consensus, {:error, :not_found} | {:ok, Explorer.Chain.Block.t()}}`
    - If the block has lost consensus in the blockchain.
  - `Plug.Conn.t()` - A 200 response with rendered deposits and pagination
    information when successful.
  """
  @spec beacon_deposits(Plug.Conn.t(), map()) ::
          {:error, :not_found | {:invalid, :hash | :number}}
          | {:lost_consensus, {:error, :not_found} | {:ok, Explorer.Chain.Block.t()}}
          | Plug.Conn.t()
  def beacon_deposits(conn, %{block_hash_or_number_param: block_hash_or_number} = params) do
    with {:ok, block} <- block_param_to_block(block_hash_or_number) do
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

      deposit_plus_one = Deposit.from_block_hash(block.hash, full_options)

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

  # Loads the rows of the EIP-8430 transactions with one query for the page,
  # and then the addresses of their resolved payers.
  #
  # Runs before `maybe_preload_ens_and_metadata/2`, which writes ENS and metadata
  # into the very address structs assigned here.
  @spec preload_resolved_payers([Transaction.t()]) :: [Transaction.t()]
  defp preload_resolved_payers(transactions) do
    transactions
    |> Transaction.preload_eip_8430_transactions(@api_true)
    |> Chain.preload_address_participants(
      @resolved_payer_address_fields,
      @resolved_payer_necessity_by_association,
      @api_true
    )
  end

  defp transaction_necessity_by_association do
    [
      necessity_by_association:
        Map.merge(
          %{
            [
              created_contract_address: [
                :scam_badge,
                :names,
                proxy_implementations_association()
              ]
            ] => :optional,
            [
              from_address: [
                :scam_badge,
                :names,
                proxy_implementations_association()
              ]
            ] => :optional,
            [
              to_address: [
                :scam_badge,
                :names,
                proxy_implementations_association()
              ]
            ] => :optional,
            :block => :optional
          },
          @chain_type_transaction_necessity_by_association
        )
    ]
  end

  defp block_param_to_block(block_hash_or_number, options \\ @api_true) do
    with {:ok, type, value} <- parse_block_hash_or_number_param(block_hash_or_number) do
      fetch_block(type, value, options)
    end
  end
end
