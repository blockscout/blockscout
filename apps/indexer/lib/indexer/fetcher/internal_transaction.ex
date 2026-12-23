# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.InternalTransaction do
  @moduledoc """
  Fetches and indexes `t:Explorer.Chain.InternalTransaction.t/0`.

  See `async_fetch/1` for details on configuring limits.

  When the internal transactions storage is disabled (see `Explorer.Chain.InternalTransaction.storage_disabled?/0`),
  traces are fetched and processed in the same way, but only the internal transactions creating contracts are stored.
  """

  use Indexer.Fetcher, restart: :permanent
  use Spandex.Decorators

  use Utils.RuntimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  require Logger

  import Indexer.Block.Fetcher,
    only: [
      async_import_coin_balances: 1,
      async_import_token_balances: 2,
      token_transfers_merge_token: 2
    ]

  alias EthereumJSONRPC.Utility.RangesHelper
  alias Explorer.Chain

  alias Explorer.Chain.{
    Block,
    Hash,
    PendingBlockOperation,
    PendingOperationsHelper,
    PendingTransactionOperation,
    Transaction
  }

  alias Explorer.Chain.Cache.{Accounts, Blocks}
  alias Indexer.{BufferedTask, Tracer}
  alias Indexer.Transform.{AddressCoinBalances, Addresses, AddressTokenBalances}
  alias Indexer.Transform.Celo.TransactionTokenTransfers, as: CeloTransactionTokenTransfers

  @behaviour BufferedTask

  @default_max_batch_size 10
  @default_max_concurrency 4
  @default_import_timeout :timer.minutes(4)

  # Cosmos SDK based nodes (e.g. Cronos) fail to replay some successfully mined transactions with
  # "rpc error: code = Internal desc = spendable balance 1basecro is smaller than 2basecro: insufficient funds"
  @untraceable_transaction_error ~r/spendable balance \S+ is smaller than \S+: insufficient funds/

  @doc """
  Asynchronously fetches internal transactions.

  ## Limiting Upstream Load

  Internal transactions are an expensive upstream operation. The number of
  results to fetch is configured by `@max_batch_size` and represents the number
  of transaction hashes to request internal transactions in a single JSONRPC
  request. Defaults to `#{@default_max_batch_size}`.

  The `@max_concurrency` attribute configures the  number of concurrent requests
  of `@max_batch_size` to allow against the JSONRPC. Defaults to `#{@default_max_concurrency}`.

  *Note*: The internal transactions for individual transactions cannot be paginated,
  so the total number of internal transactions that could be produced is unknown.
  """
  @spec async_fetch([Block.block_number()], [Transaction.t()], boolean(), integer()) :: :ok
  def async_fetch(block_numbers, transactions, realtime?, timeout \\ 5000)
      when is_list(block_numbers) do
    if disabled?() do
      :ok
    else
      data =
        block_numbers
        |> data_for_buffer(transactions)
        |> RangesHelper.filter_traceable_block_numbers()

      BufferedTask.buffer(__MODULE__, data, realtime?, timeout)
    end
  end

  defp data_for_buffer(block_numbers, transactions) do
    json_rpc_named_arguments = Application.get_env(:indexer, :json_rpc_named_arguments)

    case queue_data_type(json_rpc_named_arguments) do
      :block_number -> block_numbers
      :transaction_params -> Enum.map(transactions, &Map.take(&1, [:block_number, :hash, :index, :type]))
    end
  end

  @doc false
  def child_spec([init_options, gen_server_options]) do
    {state, mergeable_init_options} = Keyword.pop(init_options, :json_rpc_named_arguments)

    if !state do
      raise ArgumentError,
            ":json_rpc_named_arguments must be provided to '#{__MODULE__}.child_spec' " <>
              "to allow for json_rpc calls when running."
    end

    merged_init_opts =
      defaults()
      |> Keyword.merge(mergeable_init_options)
      |> Keyword.put(:state, state)

    Supervisor.child_spec({BufferedTask, [{__MODULE__, merged_init_opts}, gen_server_options]}, id: __MODULE__)
  end

  @impl BufferedTask
  def init(initial, reducer, json_rpc_named_arguments) do
    stream_reducer = RangesHelper.stream_reducer_traceable(reducer)

    if disabled?() do
      {:ok, final} =
        case queue_data_type(json_rpc_named_arguments) do
          :block_number ->
            PendingBlockOperation.stream_blocks_with_unfetched_internal_transactions(
              initial,
              stream_reducer,
              false,
              true
            )

          :transaction_params ->
            PendingTransactionOperation.stream_transactions_with_unfetched_internal_transactions(
              initial,
              stream_reducer,
              false,
              true
            )
        end

      final
    else
      {:ok, final} =
        case queue_data_type(json_rpc_named_arguments) do
          :block_number ->
            PendingBlockOperation.stream_blocks_with_unfetched_internal_transactions(initial, stream_reducer)

          :transaction_params ->
            PendingTransactionOperation.stream_transactions_with_unfetched_internal_transactions(
              initial,
              stream_reducer
            )
        end

      final
    end
  end

  defp params(%{block_number: block_number, hash: hash, index: index}) when is_integer(block_number) do
    %{block_number: block_number, hash_data: to_string(hash), transaction_index: index}
  end

  @impl BufferedTask
  @decorate trace(
              name: "fetch",
              resource: "Indexer.Fetcher.InternalTransaction.run/2",
              service: :indexer,
              tracer: Tracer
            )
  def run(block_numbers_or_transactions, json_rpc_named_arguments) do
    data_type = queue_data_type(json_rpc_named_arguments)
    filtered_data = filter_block_numbers(block_numbers_or_transactions, data_type, json_rpc_named_arguments)

    case fetch_internal_transactions(filtered_data, json_rpc_named_arguments, data_type) do
      {:ok, internal_transactions_params} ->
        safe_import_internal_transaction(internal_transactions_params, filtered_data, data_type)

      {:error, reason} ->
        case split_untraceable_transaction_errors(reason, data_type) do
          {[], _} ->
            handle_fetch_error(reason, filtered_data, data_type)

          {untraceable_errors, other_errors} ->
            filtered_data
            |> complete_untraceable_transactions(untraceable_errors)
            |> retry_traceable_transactions(other_errors, data_type)
        end

      {:error, reason, stacktrace} ->
        Logger.error(
          fn ->
            [
              "failed to fetch internal transactions for #{data_type} #{inspect(filtered_data)}: ",
              Exception.format(:error, reason, stacktrace)
            ]
          end,
          error_count: Enum.count(filtered_data)
        )

        handle_not_found_transaction(reason)

        # re-queue the de-duped entries
        {:retry, filtered_data}

      :ignore ->
        :ok
    end
  end

  defp handle_fetch_error(reason, data, data_type) do
    Logger.error(
      fn ->
        [
          "failed to fetch internal transactions for #{data_type} #{inspect(data)}: ",
          Exception.format(:error, reason)
        ]
      end,
      error_count: Enum.count(data)
    )

    handle_not_found_transaction(reason)

    # re-queue the de-duped entries
    {:retry, data}
  end

  # Only errors attributed to a transaction are considered, so a transaction is never completed because of
  # the error of another one.
  defp split_untraceable_transaction_errors(errors, :transaction_params) when is_list(errors) do
    Enum.split_with(errors, fn
      %{message: message, data: %{transaction_hash: _}} when is_binary(message) ->
        String.match?(message, @untraceable_transaction_error)

      _ ->
        false
    end)
  end

  defp split_untraceable_transaction_errors(reason, _data_type), do: {[], reason}

  # The node fails to trace these transactions the same way every time, so their internal transactions are
  # considered processed: the pending operations are deleted without importing anything. Returns the rest of
  # the batch.
  defp complete_untraceable_transactions(transactions, errors) do
    untraceable_hashes = MapSet.new(errors, & &1.data.transaction_hash)

    {untraceable_transactions, traceable_transactions} =
      Enum.split_with(transactions, &MapSet.member?(untraceable_hashes, to_string(&1.hash)))

    Logger.warning(fn ->
      "Node is not able to trace transactions, considering their internal transactions processed: #{inspect(errors)}"
    end)

    untraceable_transactions
    |> Enum.map(& &1.hash)
    |> PendingOperationsHelper.delete_related_transaction_operations()

    traceable_transactions
  end

  defp retry_traceable_transactions([], _errors, _data_type), do: :ok

  # The traces of the rest of the batch were discarded together with the errors, so they are requested again.
  defp retry_traceable_transactions(transactions, [], _data_type), do: {:retry, transactions}

  defp retry_traceable_transactions(transactions, errors, data_type),
    do: handle_fetch_error(errors, transactions, data_type)

  defp fetch_internal_transactions(block_numbers_or_transactions, json_rpc_named_arguments, data_type) do
    Logger.metadata(count: Enum.count(block_numbers_or_transactions))

    case data_type do
      :block_number ->
        Logger.debug("fetching internal transactions by blocks")

        block_numbers = check_and_filter_block_numbers(block_numbers_or_transactions)

        case EthereumJSONRPC.fetch_block_internal_transactions(block_numbers, json_rpc_named_arguments) do
          {:error, errors} = error ->
            # credo:disable-for-lines:2 Credo.Check.Refactor.Nesting
            if incorrect_top_level_calls_error?(errors) do
              handle_incorrect_top_level_calls(block_numbers, json_rpc_named_arguments)
            else
              error
            end

          result ->
            result
        end

      :transaction_params ->
        Logger.debug("fetching internal transactions by transactions")

        try do
          block_numbers_or_transactions
          |> check_and_filter_transactions()
          |> fetch_internal_transactions_by_transactions(json_rpc_named_arguments)
        rescue
          error ->
            {:error, error, __STACKTRACE__}
        end
    end
  end

  @default_block_traceable_variants [
    EthereumJSONRPC.Nethermind,
    EthereumJSONRPC.Erigon,
    EthereumJSONRPC.Besu,
    EthereumJSONRPC.RSK,
    EthereumJSONRPC.Filecoin
  ]
  @doc """
  Returns the list of JSON-RPC variants that support block-traceable internal transactions.
  """
  @spec block_traceable_variants() :: [module()]
  def block_traceable_variants do
    if Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)[:block_traceable?] do
      [EthereumJSONRPC.Geth, EthereumJSONRPC.Anvil | @default_block_traceable_variants]
    else
      @default_block_traceable_variants
    end
  end

  defp handle_incorrect_top_level_calls(block_numbers, json_rpc_named_arguments) do
    Logger.warning(
      "failed to fetch internal transactions by blocks due to incorrect number of top-level calls, " <>
        "retrying by transactions for blocks #{inspect(block_numbers)}"
    )

    block_numbers
    |> Transaction.get_transactions_of_block_numbers()
    |> Enum.reduce_while({:ok, []}, fn transaction, {:ok, acc} ->
      case fetch_internal_transactions_by_transactions([transaction], json_rpc_named_arguments) do
        {:ok, internal_transactions} ->
          {:cont, {:ok, acc ++ internal_transactions}}

        {:error, _reason, _stacktrace} = error ->
          {:halt, {:error, error}}

        {:error, errors} ->
          # credo:disable-for-lines:2 Credo.Check.Refactor.Nesting
          if incorrect_top_level_calls_error?(errors), do: {:cont, {:ok, acc}}, else: {:halt, {:error, errors}}
      end
    end)
  end

  defp drop_genesis(block_numbers, json_rpc_named_arguments) do
    first_block = Application.get_env(:indexer, :trace_first_block)

    if first_block in block_numbers do
      case EthereumJSONRPC.fetch_blocks_by_numbers([first_block], json_rpc_named_arguments) do
        {:ok, %{transactions_params: [_ | _]}} -> block_numbers
        _ -> block_numbers -- [first_block]
      end
    else
      block_numbers
    end
  end

  defp filter_block_numbers(block_numbers, :block_number, json_rpc_named_arguments) do
    block_numbers
    |> Enum.uniq()
    |> Block.filter_non_refetch_needed_block_numbers()
    |> RangesHelper.filter_traceable_block_numbers()
    |> drop_genesis(json_rpc_named_arguments)
  end

  defp filter_block_numbers(transactions_params, :transaction_params, _json_rpc_named_arguments),
    do: transactions_params

  defp check_and_filter_block_numbers(block_numbers) do
    Enum.reduce(block_numbers, [], fn number, acc ->
      if is_integer(number) do
        [number | acc]
      else
        Logger.error("InternalTransaction fetcher expected block number but got #{number}")
        acc
      end
    end)
  end

  defp check_and_filter_transactions(transactions) do
    Enum.reduce(transactions, [], fn transaction, acc ->
      case transaction do
        %{block_number: block_number, hash: _hash, index: _index} when is_integer(block_number) ->
          [transaction | acc]

        _ ->
          Logger.error("InternalTransaction fetcher expected transaction but got #{inspect(transaction)}")
          acc
      end
    end)
  end

  defp incorrect_top_level_calls_error?(errors) when is_list(errors) do
    Enum.any?(errors, &incorrect_top_level_calls_error?/1)
  end

  defp incorrect_top_level_calls_error?(%{message: "incorrect number of top-level calls"}), do: true
  defp incorrect_top_level_calls_error?(_), do: false

  defp fetch_internal_transactions_by_transactions(transactions, json_rpc_named_arguments) do
    transactions
    |> Transaction.filter_non_traceable_transactions()
    |> Enum.map(&params/1)
    |> case do
      [] ->
        {:ok, []}

      transactions ->
        try do
          EthereumJSONRPC.fetch_internal_transactions(transactions, json_rpc_named_arguments)
        catch
          :exit, error ->
            {:error, error, __STACKTRACE__}
        end
    end
  end

  @doc """
  Timeout of the DB transaction importing a batch of internal transactions.

  Configured by `INDEXER_INTERNAL_TRANSACTIONS_IMPORT_TIMEOUT` (`import_timeout` key of the fetcher config).
  It is applied both as the Ecto transaction timeout and as the server-side `statement_timeout`, so a batch
  stuck on row locks or slow I/O is rolled back and re-queued instead of holding a fetcher worker
  indefinitely. `0` disables the timeout.
  """
  @spec import_timeout() :: timeout()
  def import_timeout do
    case Application.get_env(:indexer, __MODULE__)[:import_timeout] do
      nil -> @default_import_timeout
      0 -> :infinity
      timeout when is_integer(timeout) and timeout > 0 -> timeout
    end
  end

  defp safe_import_internal_transaction(internal_transactions_params, block_numbers, data_type) do
    import_internal_transaction(internal_transactions_params, block_numbers, data_type)
  rescue
    exception in Postgrex.Error ->
      case exception do
        %Postgrex.Error{postgres: %{code: :query_canceled}} ->
          log_import_timeout(exception, block_numbers)

        _ ->
          Logger.error(
            "Error on internal transactions import: #{inspect(exception)}, block numbers: #{inspect(block_numbers)}"
          )
      end

      {:retry, block_numbers}

    exception in DBConnection.ConnectionError ->
      log_import_timeout(exception, block_numbers)

      {:retry, block_numbers}
  end

  # The cancel may come from the import transaction itself (`import_timeout/0`, in which case it was rolled back)
  # or from the post-commit export queue insert in `Chain.import/1` (the Repo default timeout, the internal
  # transactions are already committed). Either way the batch is re-queued; re-importing a committed block is a no-op.
  defp log_import_timeout(reason, block_numbers) do
    Logger.warning(fn ->
      [
        "Internal transactions import was interrupted by a DB timeout (import timeout: #{inspect(import_timeout())} ms), ",
        "retrying block numbers: #{inspect(block_numbers)}. Reason: #{inspect(reason)}"
      ]
    end)
  end

  defp import_internal_transaction(internal_transactions_params, transactions_params_or_unique_numbers, data_type) do
    internal_transactions_params_marked = mark_failed_transactions(internal_transactions_params)

    addresses_params =
      %{internal_transactions: internal_transactions_params_marked}
      |> Addresses.extract_addresses()
      |> drop_block_number_from_participant_addresses()

    address_coin_balances_params_set =
      AddressCoinBalances.params_set(%{internal_transactions_params: internal_transactions_params_marked})

    empty_block_numbers =
      case data_type do
        :block_number ->
          transactions_params_or_unique_numbers
          |> MapSet.new()
          |> MapSet.difference(MapSet.new(internal_transactions_params_marked, & &1.block_number))
          |> Enum.map(&%{block_number: &1})

        :transaction_params ->
          []
      end

    internal_transactions_and_empty_block_numbers = internal_transactions_params_marked ++ empty_block_numbers

    celo_token_transfers_params =
      %{token_transfers: celo_token_transfers, tokens: celo_tokens} =
      if chain_identity() == {:optimism, :celo} do
        block_number_to_block_hash =
          transactions_params_or_unique_numbers
          |> data_to_block_numbers(data_type)
          |> Block.block_hash_by_number()
          |> Map.new(fn
            {block_number, block_hash} ->
              {block_number, Hash.to_string(block_hash)}
          end)

        CeloTransactionTokenTransfers.parse_internal_transactions(
          internal_transactions_params_marked,
          block_number_to_block_hash
        )
      else
        %{token_transfers: [], tokens: []}
      end

    imports =
      Chain.import(%{
        token_transfers: %{params: celo_token_transfers},
        tokens: %{params: celo_tokens},
        addresses: %{params: addresses_params},
        address_coin_balances: %{params: address_coin_balances_params_set},
        internal_transactions: %{params: internal_transactions_and_empty_block_numbers, with: :blockless_changeset},
        timeout: import_timeout()
      })

    case imports do
      {:ok, imported} ->
        Accounts.drop(imported[:addresses])
        Blocks.drop_nonconsensus(imported[:remove_consensus_of_missing_transactions_blocks])

        async_import_coin_balances(imported)

        async_import_celo_token_balances(celo_token_transfers_params)

      {:error, :timeout} ->
        log_import_timeout(:timeout, transactions_params_or_unique_numbers)

        {:retry, transactions_params_or_unique_numbers}

      {:error, step, reason, _changes_so_far} ->
        Logger.error(
          fn ->
            [
              "failed to import internal transactions for #{data_type}: ",
              inspect(reason)
            ]
          end,
          step: step,
          error_count: Enum.count(transactions_params_or_unique_numbers)
        )

        # re-queue the de-duped entries
        {:retry, transactions_params_or_unique_numbers}
    end
  end

  # Internal transactions only reference their participants, they carry no balances. Bumping
  # `fetched_coin_balance_block_number` for every touched address made the `addresses` import
  # upsert (and row-lock) the same hot rows from every concurrent batch, serializing all importers
  # on them. Without the block number the `Addresses` runner's pre-filter skips existing
  # participants altogether, so only genuinely new addresses are inserted. Created contracts keep
  # it because their `contract_code` must land on the row even when the address already exists
  # (e.g. pre-funded CREATE2 wallets). Balance fetching is still driven by the
  # `address_coin_balances` rows this import writes for every participant.
  defp drop_block_number_from_participant_addresses(addresses_params) do
    Enum.map(addresses_params, fn
      %{contract_code: _} = created_contract_params -> created_contract_params
      participant_params -> Map.delete(participant_params, :fetched_coin_balance_block_number)
    end)
  end

  defp mark_failed_transactions(internal_transactions_params) do
    # we store reversed trace addresses for more efficient list head-tail decomposition in has_failed_parent?
    failed_parent_paths =
      internal_transactions_params
      |> Enum.filter(& &1[:error])
      |> Enum.map(&Enum.reverse([&1.transaction_hash | &1.trace_address]))
      |> MapSet.new()

    internal_transactions_params
    |> Enum.map(fn internal_transaction_param ->
      if has_failed_parent?(
           failed_parent_paths,
           internal_transaction_param.trace_address,
           [internal_transaction_param.transaction_hash]
         ) do
        # TODO: consider keeping these deleted fields in the reverted transactions
        internal_transaction_param
        |> Map.delete(:created_contract_address_hash)
        |> Map.delete(:created_contract_code)
        |> Map.delete(:gas_used)
        |> Map.delete(:output)
        |> Map.put(:error, internal_transaction_param[:error] || "Parent reverted")
      else
        internal_transaction_param
      end
    end)
  end

  defp has_failed_parent?(failed_parent_paths, [head | tail], reverse_path_acc) do
    MapSet.member?(failed_parent_paths, reverse_path_acc) or
      has_failed_parent?(failed_parent_paths, tail, [head | reverse_path_acc])
  end

  # don't count itself as a parent
  defp has_failed_parent?(_failed_parent_paths, [], _reverse_path_acc), do: false

  defp handle_not_found_transaction(errors) when is_list(errors) do
    Enum.each(errors, &handle_not_found_transaction/1)
  end

  defp handle_not_found_transaction(error) do
    case error do
      %{data: data, message: "historical backend error" <> _} -> invalidate_block_from_error(data)
      %{data: data, message: "genesis is not traceable"} -> invalidate_block_from_error(data)
      %{data: data, message: "transaction not found"} -> invalidate_block_from_error(data)
      _ -> :ok
    end
  end

  defp invalidate_block_from_error(%{"blockNumber" => block_number}),
    do: Block.set_refetch_needed([block_number])

  defp invalidate_block_from_error(%{block_number: block_number}),
    do: Block.set_refetch_needed([block_number])

  defp invalidate_block_from_error(_error_data), do: :ok

  defp queue_data_type(json_rpc_named_arguments) do
    variant = Keyword.fetch!(json_rpc_named_arguments, :variant)

    if variant in block_traceable_variants() do
      :block_number
    else
      :transaction_params
    end
  end

  defp data_to_block_numbers(block_numbers, :block_number), do: block_numbers

  defp data_to_block_numbers(transactions_params, :transaction_params) do
    transactions_params
    |> Enum.map(& &1.block_number)
    |> Enum.uniq()
  end

  def defaults do
    [
      poll: true,
      flush_interval: :timer.seconds(3),
      max_concurrency: Application.get_env(:indexer, __MODULE__)[:concurrency] || @default_max_concurrency,
      max_batch_size: Application.get_env(:indexer, __MODULE__)[:batch_size] || @default_max_batch_size,
      task_supervisor: Indexer.Fetcher.InternalTransaction.TaskSupervisor,
      metadata: [fetcher: :internal_transaction]
    ]
  end

  defp async_import_celo_token_balances(%{token_transfers: token_transfers, tokens: tokens}) do
    if chain_identity() == {:optimism, :celo} do
      token_transfers_with_token = token_transfers_merge_token(token_transfers, tokens)

      address_token_balances =
        %{token_transfers_params: token_transfers_with_token}
        |> AddressTokenBalances.params_set()
        |> Enum.map(&cast_address_hashes_for_token_balance/1)

      async_import_token_balances(%{address_token_balances: address_token_balances}, false)
    else
      :ok
    end
  end

  defp cast_address_hashes_for_token_balance(entry) do
    with {:ok, address_hash} <- Hash.Address.cast(entry.address_hash),
         {:ok, token_contract_address_hash} <- Hash.Address.cast(entry.token_contract_address_hash) do
      entry
      |> Map.put(:address_hash, address_hash)
      |> Map.put(:token_contract_address_hash, token_contract_address_hash)
    else
      error -> Logger.error("Failed to cast string to hash: #{inspect(error)}")
    end
  end

  @doc """
  Returns whether the internal transaction fetcher is disabled.

   This can be used to conditionally disable fetching internal transactions, for example, in a staging environment where the load on the JSON-RPC should be minimized.
  """
  @spec disabled? :: boolean()
  def disabled? do
    Application.get_env(:indexer, __MODULE__, [])[:disabled?] == true
  end
end
