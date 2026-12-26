# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.MicroserviceInterfaces.TransactionInterpretation do
  @moduledoc """
    Module to interact with Transaction Interpretation Service
  """

  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  import BlockScoutWeb.Chain, only: [transaction_to_internal_transactions: 2]
  import Ecto.Query, only: [from: 2, select: 3]

  alias BlockScoutWeb.API.V2.{Helper, InternalTransactionView, TokenTransferView, TokenView, TransactionView}
  alias BlockScoutWeb.Models.GetAddressTags
  alias Ecto.Association.NotLoaded
  alias Ecto.Changeset
  alias Explorer.{Chain, HttpClient}

  alias Explorer.Chain.{
    Address,
    Data,
    Hash,
    InternalTransaction,
    MethodIdentifier,
    PendingOperationsHelper,
    Token,
    Transaction,
    UserOperation
  }

  alias Explorer.Chain.Cache.ContractMethods, as: ContractMethodsCache
  alias Explorer.Chain.Token.UIMultiplierChange
  alias Explorer.Helper, as: ExplorerHelper
  alias Explorer.Repo.LockTimeout
  alias Explorer.Utility.DeferredImportQueue

  import Explorer.Chain.Address.Reputation, only: [reputation_association: 0]

  import Explorer.Chain.SmartContract.Proxy.Models.Implementation,
    only: [proxy_implementations_association: 0, proxy_implementations_smart_contracts_association: 0]

  import Explorer.MicroserviceInterfaces.Metadata, only: [maybe_preload_metadata: 1]
  import Explorer.Utility.Microservice, only: [base_url: 2, check_enabled: 2]
  require Logger

  @post_timeout :timer.minutes(5)
  # The batch request blocks the address activity feed response, in which the
  # summaries are optional, so it must give up fast.
  @batch_post_timeout :timer.seconds(10)
  # Reading the cache is cheap, so it gets less time: without the cached
  # summaries, the transactions are interpreted instead.
  @batch_cache_timeout :timer.seconds(2)
  # Building the request bodies of a batch took up to 8 s on heavy pages of
  # eth mainnet (thousands of logs, tens of unknown method ids looked up in
  # Sig-provider one after another), and has no limit of its own.
  @batch_bodies_timeout :timer.seconds(15)
  @request_error_msg "Error while sending request to Transaction Interpretation Service"
  @lock_timeout_error_msg "Transaction data is temporarily unavailable"
  @api_true api?: true
  @items_limit 50

  case @chain_type do
    :filecoin ->
      @chain_type_token_necessity_by_association %{contract_address: :optional}

    _ ->
      @chain_type_token_necessity_by_association %{}
  end

  @token_options [
    api?: true,
    necessity_by_association:
      Map.merge(
        %{
          reputation_association() => :optional
        },
        @chain_type_token_necessity_by_association
      )
  ]

  @internal_transaction_address_preloads [
    address_preloads: [
      created_contract_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
      from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
      to_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]
    ]
  ]

  @doc """
  Interpret transaction or user operation

  OP Stack post-exec transactions are not executed, so there is nothing to interpret. An empty list of summaries is
  returned for them without a request to the service, which also skips the outdated summaries it may have cached.
  """
  @spec interpret(Transaction.t() | map(), (Transaction.t() -> any()) | (map() -> any())) ::
          {{:error, :disabled | binary()}, integer()}
          | {:error, term()}
          | {:ok, any()}
  def interpret(transaction_or_map, request_builder \\ &prepare_request_body/1) do
    with {:enabled, true} <- {:enabled, enabled?()},
         {:post_exec_transaction, false} <- {:post_exec_transaction, post_exec_transaction?(transaction_or_map)},
         {:success_transaction, true} <-
           {:success_transaction, success_transaction_or_user_op?(transaction_or_map)},
         {:cache, :no_cached_data} <-
           {:cache, try_get_cached_value(get_hash(transaction_or_map))} do
      case request_builder.(transaction_or_map) do
        {:ok, body} -> http_post_request(interpret_url(), body)
        {:error, :lock_timeout} -> {{:error, @lock_timeout_error_msg}, 503}
      end
    else
      {:cache, {:ok, _response} = result} -> result
      {:post_exec_transaction, true} -> {:ok, %{"success" => true, "data" => %{"summaries" => []}}}
      {:success_transaction, false} -> {:ok, nil}
      {:enabled, false} -> {{:error, :disabled}, 403}
    end
  end

  defp post_exec_transaction?(%Transaction{} = transaction),
    do: Transaction.op_stack_post_exec_transaction?(transaction)

  defp post_exec_transaction?(_user_operation), do: false

  @doc """
  Interprets successful transactions and user operations with one request to the
  batch endpoint of Transaction Interpretation Service, which accepts up to 50 of
  them.

  Returns a map from the hash of a transaction or a user operation to the
  interpretation in the same format as `interpret/1` returns it. The ones that
  are not successful, whose data can't be read or is not imported yet, that a
  reorg has moved to another block since they were read, or that the service
  failed to interpret are absent from the map, as well as OP Stack post-exec
  transactions, see `interpret/1`.
  Returns an empty map when the service is disabled.

  The summaries cached by the service are read with one request to its batch
  cache endpoint first; only the other transactions are sent for
  interpretation. If the cache request fails or times out, all the transactions
  are sent; if the interpretation request fails, only the cached summaries are
  returned. The request bodies are the same as
  `get_request_body/1` builds, except that their internal transactions have no
  zero-value calls, and as `get_user_op_request_body/1` builds for user
  operations, but the data for them is fetched for all the transactions and for
  all the user operations at once.

  If the request bodies are not built within 15 seconds, nothing is sent for
  interpretation, and all the transactions and user operations without a cached
  summary are mapped to `:timeout`. If the interpretation request times out, only
  the ones sent with it are. The cached summaries are returned in both cases.
  """
  @spec interpret_batch([Transaction.t() | UserOperation.t()]) :: %{Hash.Full.t() => map() | :timeout}
  def interpret_batch(transactions) do
    with true <- enabled?(),
         [_ | _] = transactions <-
           Enum.filter(transactions, &(success_transaction_or_user_op?(&1) and not post_exec_transaction?(&1))) do
      hashes = Enum.map(transactions, &to_string(&1.hash))

      # a failed cache read only costs the interpretation of all the transactions
      cached_results =
        case batch_successful_results(cache_batch_url(), transactions, hashes, @batch_cache_timeout, :warning) do
          {:ok, results} -> results
          {:error, :timeout} -> %{}
        end

      {user_operations, transactions} =
        transactions
        |> Enum.reject(&Map.has_key?(cached_results, &1.hash))
        |> Enum.split_with(&match?(%UserOperation{}, &1))

      {interpreted_results, timed_out} =
        case batch_request_bodies_in_time(transactions, user_operations) do
          {:ok, {requested_transactions, bodies}} -> interpret_request_bodies(requested_transactions, bodies)
          {:error, :timeout} -> {%{}, transactions ++ user_operations}
        end

      {transaction_hashes, results} = interpreted_results |> Map.merge(cached_results) |> Enum.unzip()

      transaction_hashes
      |> Enum.zip(preload_results_template_variables(results))
      |> Map.new()
      |> Map.merge(Map.new(timed_out, &{&1.hash, :timeout}))
    else
      _ -> %{}
    end
  end

  # Returns the results and the transactions the service didn't respond for in time.
  defp interpret_request_bodies(transactions, bodies) do
    post_timeout = batch_timeout(:batch_post_timeout, @batch_post_timeout)

    case batch_successful_results(interpret_batch_url(), transactions, bodies, post_timeout, :error) do
      {:ok, results} -> {results, []}
      {:error, :timeout} -> {%{}, transactions}
    end
  end

  # Sends `items`, one per transaction, to a batch endpoint of the service, which
  # responds with a result per item. Returns `{:ok, results}` with a map from
  # transaction hash to its result for the successful results, or
  # `{:error, :timeout}` when the service doesn't respond in time. Failures are
  # logged with `log_level`.
  defp batch_successful_results(_url, [], _items, _timeout, _log_level), do: {:ok, %{}}

  defp batch_successful_results(url, transactions, items, timeout, log_level) do
    with {:ok, results} when is_list(results) <- http_post_batch_request(url, items, timeout, log_level),
         {:same_length, true} <- {:same_length, length(results) == length(transactions)} do
      successful_results =
        transactions
        |> Enum.zip(results)
        |> Enum.flat_map(fn
          {transaction, %{"success" => true} = result} -> [{transaction.hash, result}]
          _ -> []
        end)
        |> Map.new()

      {:ok, successful_results}
    else
      {:same_length, false} ->
        Logger.log(
          log_level,
          "Transaction Interpretation Service batch response length doesn't match the request length: #{url}"
        )

        {:ok, %{}}

      {:error, :timeout} ->
        {:error, :timeout}

      _ ->
        {:ok, %{}}
    end
  end

  defp http_post_batch_request(url, items, timeout, log_level) do
    headers = [{"Content-Type", "application/json"}]

    case HttpClient.post(url, Utils.JSON.encode!(items), headers, recv_timeout: timeout) do
      {:ok, %{body: body, status_code: 200}} when is_binary(body) ->
        Utils.JSON.decode(body)

      error ->
        Logger.log(log_level, fn ->
          [
            "Error while sending request to microservice url: #{url}",
            inspect(error)
          ]
        end)

        error
    end
  end

  @doc """
  Interpret user operation
  """
  @spec interpret_user_operation(map()) ::
          {{:error, :disabled | binary()}, integer()}
          | {:error, term()}
          | {:ok, any()}
  def interpret_user_operation(user_operation) do
    interpret(user_operation, &prepare_request_body_from_user_op/1)
  end

  @doc """
  Build the request body as for the transaction interpreter POST request.

  Returns `{:error, :lock_timeout}` when the transaction logs can't be read
  because the `logs` table is locked, see `Explorer.Repo.LockTimeout`.
  """
  @spec get_request_body(Transaction.t()) :: {:ok, map()} | {:error, :lock_timeout}
  def get_request_body(transaction) do
    prepare_request_body(transaction)
  end

  @doc """
  Build the request body as for the transaction interpreter POST request.
  """
  @spec get_user_op_request_body(map()) :: map()
  def get_user_op_request_body(user_op) do
    {:ok, body} = prepare_request_body_from_user_op(user_op)
    body
  end

  defp http_post_request(url, body) do
    headers = [{"Content-Type", "application/json"}]

    case HttpClient.post(url, Utils.JSON.encode!(body), headers, recv_timeout: @post_timeout) do
      {:ok, %{body: body, status_code: 200}} ->
        body |> Utils.JSON.decode() |> preload_template_variables()

      error ->
        Logger.error(fn ->
          [
            "Error while sending request to microservice url: #{url}",
            inspect(error)
          ]
        end)

        Logger.debug(fn ->
          [
            "Error while sending request to microservice url: #{url}, body: #{inspect(body, limit: :infinity, printable_limit: :infinity)}: ",
            inspect(error)
          ]
        end)

        {{:error, @request_error_msg}, http_response_code(error)}
    end
  end

  defp try_get_cached_value(hash) do
    with {:ok, %{body: body, status_code: 200}} when is_binary(body) <- HttpClient.get(cache_url(hash)),
         {:ok, json} <- body |> Utils.JSON.decode() do
      {:ok, json} |> preload_template_variables()
    else
      _ ->
        :no_cached_data
    end
  end

  defp http_response_code({:ok, %{status_code: status_code}}), do: status_code
  defp http_response_code(_), do: 500

  def enabled?, do: check_enabled(:block_scout_web, __MODULE__) == :ok

  # The time limits of the batch summaries can be changed in the config of the module.
  defp batch_timeout(key, default), do: Application.get_env(:block_scout_web, __MODULE__)[key] || default

  defp interpret_url do
    base_url(:block_scout_web, __MODULE__) <> "/transactions/summary"
  end

  defp interpret_batch_url do
    base_url(:block_scout_web, __MODULE__) <> "/transactions/summary/batch"
  end

  defp cache_url(hash) do
    base_url(:block_scout_web, __MODULE__) <> "/cache/#{hash}"
  end

  defp cache_batch_url do
    base_url(:block_scout_web, __MODULE__) <> "/cache/batch"
  end

  defp prepare_request_body(transaction) do
    transaction = preload_request_body_associations(transaction)
    token_transfers = fetch_token_transfers(transaction)
    internal_transactions = fetch_internal_transactions(transaction)

    with {:ok, logs} <- fetch_logs(transaction) do
      [body] = build_request_bodies([{transaction, token_transfers, internal_transactions, logs}])
      {:ok, body}
    end
  end

  # Returns `{:ok, {requested_items, bodies}}` with the request bodies of the
  # transactions and the user operations, or `{:error, :timeout}` when they are
  # not built in time. The bodies are not sent half-built: the service caches
  # the summaries made from them. A query running when the time is out is not
  # cancelled in the database.
  defp batch_request_bodies_in_time(transactions, user_operations) do
    timeout = batch_timeout(:batch_bodies_timeout, @batch_bodies_timeout)

    task =
      Task.async(fn ->
        (batch_request_bodies(reject_pending(transactions)) ++
           batch_user_operation_request_bodies(reject_pending(user_operations)))
        |> reject_reorged()
        |> Enum.unzip()
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, requested_items_and_bodies} ->
        {:ok, requested_items_and_bodies}

      nil ->
        Logger.error(fn ->
          [
            "Request bodies of #{length(transactions)} transactions and #{length(user_operations)} user operations ",
            "for Transaction Interpretation Service were not built in #{timeout} ms, their summaries are skipped"
          ]
        end)

        {:error, :timeout}
    end
  end

  # Drops the transactions and the user operations whose logs or internal
  # transactions are not imported yet: the service would cache the summaries made
  # without them. It goes before the data is read: if it went after, it would let
  # through the ones whose import finished in between.
  #
  # The pending internal transactions matter for the user operations too, whose
  # bodies have none: the block import writes the transactions first, together with
  # the pending operations, and their logs and token transfers right after.
  defp reject_pending([]), do: []

  defp reject_pending(items) do
    block_numbers = items |> Enum.map(& &1.block_number) |> Enum.uniq()
    transaction_hashes = items |> Enum.map(&transaction_hash/1) |> Enum.uniq()

    pending_block_numbers =
      DeferredImportQueue.queued_block_numbers(:logs, block_numbers, @api_true) ++
        pending_operations(PendingOperationsHelper.block_number_in_query(block_numbers), :block_number)

    pending_transaction_hashes =
      pending_operations(PendingOperationsHelper.transaction_hash_in_query(transaction_hashes), :transaction_hash)

    Enum.reject(items, fn item ->
      item.block_number in pending_block_numbers or transaction_hash(item) in pending_transaction_hashes
    end)
  end

  # The block import adds the pending operations even when the fetcher of internal
  # transactions is disabled, and then nothing removes them, so they are ignored.
  defp pending_operations(query, field) do
    if Application.get_env(:indexer, Indexer.Fetcher.InternalTransaction)[:disabled?],
      do: [],
      else: query |> select([operation], field(operation, ^field)) |> Chain.select_repo(@api_true).all()
  end

  # Drops the transactions and the user operations that a reorg has moved to
  # another block since they were read: their bodies may mix the data of both
  # blocks, and the service would cache the summaries made from them. It goes after
  # the bodies are built, so that a reorg in the meantime is noticed too. The hash
  # of the block is enough: the indexes of its transactions and logs never change.
  defp reject_reorged([]), do: []

  defp reject_reorged(items_and_bodies) do
    transaction_hashes = items_and_bodies |> Enum.map(fn {item, _body} -> transaction_hash(item) end) |> Enum.uniq()

    query =
      from(transaction in Transaction,
        where: transaction.hash in ^transaction_hashes and transaction.block_consensus == true,
        select: {transaction.hash, transaction.block_hash}
      )

    block_hashes = query |> Chain.select_repo(@api_true).all() |> Map.new()

    Enum.filter(items_and_bodies, fn {item, _body} -> block_hashes[transaction_hash(item)] == item.block_hash end)
  end

  defp transaction_hash(%Transaction{hash: hash}), do: hash
  defp transaction_hash(%UserOperation{transaction_hash: hash}), do: hash

  # Same as `prepare_request_body/1` for each of the transactions, with their
  # token transfers, internal transactions and logs fetched for all of them at
  # once. Returns `{transaction, body}` tuples, or `[]` when the logs can't be
  # read.
  defp batch_request_bodies([]), do: []

  defp batch_request_bodies(transactions) do
    transactions = preload_request_body_associations(transactions)
    transaction_hashes = Enum.map(transactions, & &1.hash)
    token_transfers = batch_token_transfers(transaction_hashes, [])

    # The summaries don't use zero-value calls, so they are skipped. This keeps
    # the internal transactions in the database: the zero-value calls of old
    # blocks are deleted from it and would otherwise be fetched from the node.
    internal_transactions =
      InternalTransaction.transactions_to_internal_transactions(
        transactions,
        [include_zero_value: false] ++ internal_transaction_options()
      )

    case batch_logs(transactions) do
      {:ok, logs} ->
        entries =
          Enum.map(transactions, fn transaction ->
            {
              transaction,
              token_transfers
              |> Map.get(transaction.hash, [])
              |> Chain.flat_1155_batch_token_transfers()
              |> Enum.take(@items_limit),
              internal_transactions |> Map.get(transaction.hash, []) |> Enum.take(@items_limit),
              logs |> Map.get(transaction.hash, []) |> Enum.take(@items_limit)
            }
          end)

        Enum.zip(transactions, build_request_bodies(entries))

      {:error, :lock_timeout} ->
        []
    end
  end

  # Same as `batch_request_bodies/1` for user operations.
  defp batch_user_operation_request_bodies([]), do: []

  defp batch_user_operation_request_bodies(user_operations) do
    case LockTimeout.run(Chain.select_repo(@api_true), fn _repo -> user_operations_logs(user_operations) end) do
      {:ok, logs} ->
        bodies =
          user_operations |> UserOperation.preload_call_data(@api_true) |> build_user_operation_request_bodies(logs)

        Enum.zip(user_operations, bodies)

      {:error, :lock_timeout} ->
        []
    end
  end

  defp preload_request_body_associations(transaction_or_transactions) do
    Chain.select_repo(@api_true).preload(
      transaction_or_transactions,
      [
        :block,
        to_address: [:scam_badge, :names, :smart_contract],
        from_address: [:scam_badge, :names, :smart_contract],
        created_contract_address: [:scam_badge, :names, :token, :smart_contract]
      ] ++ chain_type_address_preloads()
    )
  end

  # Builds the request bodies of the `{transaction, token_transfers,
  # internal_transactions, logs}` entries, loading what the bodies need for all
  # the entries at once.
  defp build_request_bodies(entries) do
    decoded_inputs = entries |> Enum.map(&elem(&1, 0)) |> decode_inputs()
    entries_with_meta = preload_metadata(entries)

    token_transfers =
      entries_with_meta
      |> Enum.map(&elem(&1, 1))
      |> map_concatenated(&UIMultiplierChange.put_ui_multipliers(&1, @api_true))

    decoded_logs =
      entries_with_meta
      |> Enum.map(&elem(&1, 3))
      |> map_concatenated(&TransactionView.decode_logs(&1, false))

    address_tags = {:address_tags, entries_address_tags(entries_with_meta)}

    Enum.zip_with(
      [entries_with_meta, decoded_inputs, token_transfers, decoded_logs],
      fn [{transaction, _, internal_transactions, logs}, decoded_input, token_transfers, decoded_logs] ->
        build_request_body(
          transaction,
          decoded_input,
          token_transfers,
          internal_transactions,
          Enum.zip(logs, decoded_logs),
          address_tags
        )
      end
    )
  end

  defp build_request_body(transaction, decoded_input, token_transfers, internal_transactions, logs, address_tags) do
    %{
      data:
        %{
          to: Helper.address_with_info(nil, transaction.to_address, transaction.to_address_hash, true, address_tags),
          from:
            Helper.address_with_info(nil, transaction.from_address, transaction.from_address_hash, true, address_tags),
          hash: transaction.hash,
          type: transaction.type,
          value: transaction.value,
          method: Transaction.method_name(transaction, Transaction.format_decoded_input(decoded_input)),
          status: transaction.status,
          transaction_types: TransactionView.transaction_types(transaction),
          raw_input: transaction.input,
          decoded_input: decoded_input |> Transaction.format_decoded_input() |> TransactionView.decoded_input(),
          token_transfers: Enum.map(token_transfers, &TokenTransferView.prepare_token_transfer(&1, nil, decoded_input)),
          internal_transactions:
            Enum.map(
              internal_transactions,
              &InternalTransactionView.prepare_internal_transaction(&1, transaction.block)
            )
        }
        |> extend_data_with_chain_type_fields(transaction),
      logs_data: %{items: Enum.map(logs, &prepare_log(&1, transaction.hash, address_tags))},
      chain_id: chain_id()
    }
  end

  defp chain_id, do: :block_scout_web |> Application.get_env(:chain_id) |> ExplorerHelper.parse_integer()

  # The log address goes with its tags, as `TransactionView.prepare_log/4` puts
  # it with `tags_for_address_needed?`, but the tags are taken from the loaded ones.
  defp prepare_log({log, decoded_log}, transaction_hash, address_tags) do
    log
    |> TransactionView.prepare_log(transaction_hash, decoded_log, false)
    |> Map.put("address", Helper.address_with_info(nil, log.address, log.address_hash, true, address_tags))
  end

  # Decodes the inputs as `Transaction.decoded_input_data/3` does, looking up
  # the methods called on unverified contracts and the ABIs of verified
  # contracts once for all the transactions.
  defp decode_inputs(transactions) do
    methods_map = unverified_contracts_methods(transactions)
    smart_contract_full_abi_map = Transaction.combine_smart_contract_full_abi_map(transactions, @api_true)

    Enum.map(
      transactions,
      &Transaction.decoded_input_data(&1, false, @api_true, methods_map, smart_contract_full_abi_map)
    )
  end

  defp unverified_contracts_methods(transactions) do
    contract_methods(
      for %Transaction{to_address: %Address{smart_contract: nil}, input: input} <- transactions, do: input
    )
  end

  # The candidates for the methods called with the given inputs by the method id,
  # an empty list for a method id without them.
  defp contract_methods(inputs) do
    method_ids =
      inputs
      |> Enum.flat_map(fn
        %Data{bytes: <<method_id::binary-size(4), _::binary>>} ->
          {:ok, method_id} = MethodIdentifier.cast(method_id)
          [method_id]

        _ ->
          []
      end)
      |> Enum.uniq()

    method_ids
    |> ContractMethodsCache.find_contract_methods(@api_true)
    |> Enum.into(Map.new(method_ids, &{&1, []}), &{&1.identifier, [&1]})
  end

  # Preloads the metadata of all the entries with one request.
  defp preload_metadata(entries) do
    entries
    |> Enum.map(fn {transaction, token_transfers, internal_transactions, logs} ->
      [transaction | token_transfers ++ internal_transactions ++ logs]
    end)
    |> map_concatenated(&maybe_preload_metadata/1)
    |> Enum.zip_with(entries, fn [transaction | elements], {_, token_transfers, internal_transactions, _} ->
      {token_transfers_with_meta, elements} = Enum.split(elements, length(token_transfers))
      {internal_transactions_with_meta, logs_with_meta} = Enum.split(elements, length(internal_transactions))
      {transaction, token_transfers_with_meta, internal_transactions_with_meta, logs_with_meta}
    end)
  end

  defp entries_address_tags(entries) do
    entries
    |> Enum.flat_map(fn {transaction, _, _, logs} ->
      [transaction.to_address_hash, transaction.from_address_hash | Enum.map(logs, & &1.address_hash)]
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> GetAddressTags.get_address_tags_batch(nil, @api_true)
  end

  # Calls `fun` once on the concatenated lists and splits its result back into
  # lists of the same lengths. `fun` must keep the number and the order of the
  # elements.
  defp map_concatenated(lists, fun) do
    {mapped_lists, []} = Enum.map_reduce(lists, lists |> Enum.concat() |> fun.(), &Enum.split(&2, length(&1)))
    mapped_lists
  end

  @spec extend_data_with_chain_type_fields(map(), Transaction.t()) :: map()
  case @chain_type do
    :eden ->
      defp chain_type_address_preloads,
        do: [fee_payer_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]]

      defp extend_data_with_chain_type_fields(data, transaction) do
        # credo:disable-for-next-line Credo.Check.Design.AliasUsage
        BlockScoutWeb.API.V2.EdenView.extend_transaction_interpretation_request(data, transaction)
      end

    _ ->
      defp chain_type_address_preloads, do: []

      defp extend_data_with_chain_type_fields(data, _transaction), do: data
  end

  defp fetch_token_transfers(transaction) do
    transaction.hash
    |> Chain.transaction_to_token_transfers(token_transfer_options())
    |> Chain.flat_1155_batch_token_transfers()
    |> Enum.take(@items_limit)
  end

  # Returns the same token transfers as `Chain.transactions_to_token_transfers/2`.
  # Their addresses are loaded once for all of them, not joined to each token
  # transfer: a lookup of a popular address is slow, as it walks the dead versions
  # of its often updated row.
  defp batch_token_transfers(transaction_hashes, options) do
    {transaction_hashes, token_transfers} =
      transaction_hashes
      |> Chain.transactions_to_token_transfers(
        [necessity_by_association: %{[token: reputation_association()] => :optional}] ++ options ++ @api_true
      )
      |> Enum.unzip()

    token_transfers =
      map_concatenated(
        token_transfers,
        &Chain.preload_address_participants(
          &1,
          [{:from_address_hash, :from_address}, {:to_address_hash, :to_address}],
          address_necessity_by_association(),
          @api_true
        )
      )

    transaction_hashes |> Enum.zip(token_transfers) |> Map.new()
  end

  defp token_transfer_options do
    Keyword.merge(
      [
        necessity_by_association: %{
          [from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]] => :optional,
          [to_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]] => :optional,
          [token: reputation_association()] => :optional
        }
      ],
      @api_true
    )
  end

  defp fetch_internal_transactions(transaction) do
    transaction
    |> transaction_to_internal_transactions(internal_transaction_options())
    |> Enum.take(@items_limit)
  end

  defp internal_transaction_options, do: Keyword.merge(@internal_transaction_address_preloads, @api_true)

  # The `logs` table may be locked exclusively (e.g. by `VACUUM FULL`); the
  # summary request must fail fast in that case instead of hanging and keeping
  # a pool connection busy, see `Explorer.Repo.LockTimeout`.
  defp fetch_logs(transaction) do
    LockTimeout.run(Chain.select_repo(@api_true), fn _repo ->
      transaction.hash
      |> Chain.transaction_to_logs(log_options())
      |> Enum.take(@items_limit)
    end)
  end

  # Returns a map from a transaction hash to its logs, see `fetch_logs/1`.
  defp batch_logs(transactions) do
    LockTimeout.run(Chain.select_repo(@api_true), fn _repo ->
      Chain.transactions_to_logs(transactions, log_options())
    end)
  end

  defp log_options do
    Keyword.merge(
      [address_preloads: [:names, :smart_contract, proxy_implementations_smart_contracts_association()]],
      @api_true
    )
  end

  # Returns the first logs of each of the user operations.
  defp user_operations_logs(user_operations) do
    transactions = user_operations |> Enum.map(& &1.transaction_hash) |> Enum.uniq() |> bundle_transactions()

    {transactions, log_index_ranges} =
      Enum.unzip(
        for user_operation <- user_operations,
            transaction = transactions[user_operation.transaction_hash],
            do: {transaction, first_log_indexes(user_operation)}
      )

    logs = Chain.transactions_to_logs(transactions, [log_index_ranges: log_index_ranges] ++ log_options())

    Enum.map(user_operations, &of_user_operation(logs, &1, :index))
  end

  # A bundle transaction may have a large input, which is not needed here.
  defp bundle_transactions(transaction_hashes) do
    query =
      from(transaction in Transaction,
        where: transaction.hash in ^transaction_hashes,
        select: struct(transaction, [:hash, :block_hash, :block_number, :index]),
        preload: :block
      )

    query |> Chain.select_repo(@api_true).all() |> Map.new(&{&1.hash, &1})
  end

  # Returns the token transfers of the first logs of each of the user operations.
  defp user_operations_token_transfers(user_operations) do
    token_transfers =
      user_operations
      |> Enum.map(& &1.transaction_hash)
      |> batch_token_transfers(
        log_index_ranges: Enum.map(user_operations, &first_log_indexes/1),
        show_scam_tokens?: true
      )

    user_operations
    |> Enum.map(fn user_operation ->
      token_transfers
      |> of_user_operation(user_operation, :log_index)
      |> Chain.flat_1155_batch_token_transfers()
      |> Enum.take(@items_limit)
    end)
    |> map_concatenated(&UIMultiplierChange.put_ui_multipliers(&1, @api_true))
  end

  defp first_log_indexes(user_operation) do
    first..last//1 = UserOperation.log_indexes(user_operation)
    first..min(last, first + @items_limit - 1)//1
  end

  defp of_user_operation(entities_by_transaction_hash, user_operation, log_index_field) do
    log_indexes = first_log_indexes(user_operation)

    entities_by_transaction_hash
    |> Map.get(user_operation.transaction_hash, [])
    |> Enum.filter(&(Map.fetch!(&1, log_index_field) in log_indexes))
  end

  defp preload_template_variables({:ok, result}) do
    [result_with_preloads] = preload_results_template_variables([result])
    {:ok, result_with_preloads}
  end

  defp preload_template_variables(error), do: error

  # Preloads the tokens and the addresses of the summary template variables of
  # all the interpretation results at once.
  defp preload_results_template_variables(results) do
    variables =
      for %{"success" => true, "data" => %{"summaries" => summaries}} <- results,
          summary <- summaries,
          {_name, variable} <- summary_template_variables(summary),
          do: variable

    tokens = variables |> template_variables_hashes(:token) |> tokens_by_hashes()
    addresses = variables |> template_variables_hashes(:address) |> addresses_by_hashes()
    address_tags = {:address_tags, addresses |> Map.keys() |> GetAddressTags.get_address_tags_batch(nil, @api_true)}

    Enum.map(results, &preload_result_template_variables(&1, tokens, addresses, address_tags))
  end

  defp preload_result_template_variables(
         %{"success" => true, "data" => %{"summaries" => summaries} = data},
         tokens,
         addresses,
         address_tags
       ) do
    summaries_updated =
      Enum.map(summaries, fn summary ->
        summary_template_variables_preloaded =
          Map.new(summary_template_variables(summary), fn {key, value} ->
            {key, preload_template_variable(value, tokens, addresses, address_tags)}
          end)

        Map.put(summary, "summary_template_variables", summary_template_variables_preloaded)
      end)

    %{"success" => true, "data" => Map.put(data, "summaries", summaries_updated)}
  end

  defp preload_result_template_variables(result, _tokens, _addresses, _address_tags), do: result

  # The service may return a summary without the variables or with `null` instead of them.
  defp summary_template_variables(summary), do: summary["summary_template_variables"] || %{}

  defp preload_template_variable(variable, tokens, addresses, address_tags) do
    case template_variable_hash(variable) do
      {:token, address_hash_string} ->
        %{
          "type" => "token",
          "value" =>
            tokens |> get_by_hash_string(address_hash_string) |> token_from_db() |> Map.merge(variable["value"])
        }

      {:address, address_hash_string} ->
        %{
          "type" => "address",
          "value" =>
            addresses
            |> get_by_hash_string(address_hash_string)
            |> address_from_db(address_tags)
            |> Map.merge(variable["value"])
        }

      nil ->
        variable
    end
  end

  # TODO: remove the "address" key of a token once we have updated the transaction interpretation service
  defp template_variable_hash(%{"type" => "token", "value" => %{"address" => address_hash_string}}),
    do: {:token, address_hash_string}

  defp template_variable_hash(%{"type" => "token", "value" => %{"address_hash" => address_hash_string}}),
    do: {:token, address_hash_string}

  defp template_variable_hash(%{"type" => "address", "value" => %{"hash" => address_hash_string}}),
    do: {:address, address_hash_string}

  defp template_variable_hash(_variable), do: nil

  defp template_variables_hashes(variables, type) do
    for variable <- variables,
        {^type, address_hash_string} <- [template_variable_hash(variable)],
        {:ok, address_hash} <- [Hash.Address.cast(address_hash_string)],
        uniq: true,
        do: address_hash
  end

  defp get_by_hash_string(entities_by_hash, address_hash_string) do
    case Hash.Address.cast(address_hash_string) do
      {:ok, address_hash} -> Map.get(entities_by_hash, address_hash)
      :error -> nil
    end
  end

  defp tokens_by_hashes([]), do: %{}

  defp tokens_by_hashes(hashes) do
    hashes
    |> Token.get_by_contract_address_hashes(@token_options)
    |> Map.new(&{&1.contract_address_hash, &1})
  end

  defp addresses_by_hashes([]), do: %{}

  defp addresses_by_hashes(hashes) do
    hashes
    |> Chain.hashes_to_addresses(necessity_by_association: address_necessity_by_association(), api?: true)
    |> Map.new(&{&1.hash, &1})
  end

  defp address_necessity_by_association do
    %{
      :scam_badge => :optional,
      :names => :optional,
      :smart_contract => :optional,
      proxy_implementations_association() => :optional
    }
  end

  defp token_from_db(nil), do: %{}
  defp token_from_db(token), do: TokenView.render("token.json", %{token: token})

  defp address_from_db(nil, _address_tags), do: %{}

  defp address_from_db(address, address_tags),
    do: Helper.address_with_info(nil, address, address.hash, true, address_tags)

  # `user_op` is a response of the Account Abstraction microservice
  defp prepare_request_body_from_user_op(user_op) do
    user_operation =
      %UserOperation{}
      |> Changeset.cast(user_op, [
        :hash,
        :sender,
        :call_data,
        :transaction_hash,
        :user_logs_start_index,
        :user_logs_count,
        :status
      ])
      |> Changeset.apply_changes()

    [body] = build_user_operation_request_bodies([user_operation], user_operations_logs([user_operation]))

    {:ok, body}
  end

  # Builds the request bodies of the user operations with the given logs of each of
  # them, loading what the bodies need for all the user operations at once.
  defp build_user_operation_request_bodies(user_operations, logs) do
    # the call the account makes, or the one of the account itself
    calls = Enum.map(user_operations, &(UserOperation.execute_call(&1) || {&1.sender, &1.call_data}))
    methods_map = calls |> Enum.map(&elem(&1, 1)) |> contract_methods()

    call_address_hashes =
      Enum.flat_map(Enum.zip(user_operations, calls), fn {%{sender: sender}, {to, _}} -> [sender, to] end)

    addresses = call_address_hashes |> Enum.uniq() |> addresses_by_hashes()

    address_tags =
      logs
      |> Enum.concat()
      |> Enum.map(& &1.address_hash)
      |> Enum.concat(call_address_hashes)
      |> Enum.uniq()
      |> GetAddressTags.get_address_tags_batch(nil, @api_true)

    decoded_logs = map_concatenated(logs, &TransactionView.decode_logs(&1, false))

    Enum.zip_with(
      [user_operations, calls, user_operations_token_transfers(user_operations), logs, decoded_logs],
      fn [user_operation, call, token_transfers, logs, decoded_logs] ->
        build_user_operation_request_body(
          user_operation,
          call,
          token_transfers,
          Enum.zip(logs, decoded_logs),
          methods_map,
          addresses,
          {:address_tags, address_tags}
        )
      end
    )
  end

  defp build_user_operation_request_body(
         user_operation,
         {to_address_hash, call_data},
         token_transfers,
         logs,
         methods_map,
         addresses,
         address_tags
       ) do
    mock_transaction = %Transaction{to_address: %NotLoaded{}, input: call_data, hash: user_operation.hash}
    decoded_input = Transaction.decoded_input_data(mock_transaction, false, @api_true, methods_map)
    formatted_decoded_input = Transaction.format_decoded_input(decoded_input)
    address_with_info = &Helper.address_with_info(nil, addresses[&1], &1, true, address_tags)

    %{
      data: %{
        to: address_with_info.(to_address_hash),
        from: address_with_info.(user_operation.sender),
        hash: user_operation.hash,
        type: 0,
        value: "0",
        method: Transaction.method_name(mock_transaction, formatted_decoded_input, true),
        status: (user_operation.status && :ok) || :error,
        transaction_types: [],
        raw_input: call_data,
        decoded_input: TransactionView.decoded_input(formatted_decoded_input),
        token_transfers: Enum.map(token_transfers, &TokenTransferView.prepare_token_transfer(&1, nil, decoded_input)),
        internal_transactions: []
      },
      logs_data: %{items: Enum.map(logs, &prepare_log(&1, user_operation.transaction_hash, address_tags))},
      chain_id: chain_id()
    }
  end

  @doc """
  Decodes user_op["call_data"] and return {mock_transaction, decoded_input, decoded_input_json}
  """
  @spec decode_user_op_calldata(binary(), binary() | nil) :: {Transaction.t(), tuple(), map()} | {nil, nil, nil}
  def decode_user_op_calldata(_user_op_hash, nil), do: {nil, nil, nil}

  def decode_user_op_calldata(user_op_hash, call_data) do
    {:ok, input} = Data.cast(call_data)

    {:ok, op_hash} = Chain.string_to_full_hash(user_op_hash)

    mock_transaction = %Transaction{
      to_address: %NotLoaded{},
      input: input,
      hash: op_hash
    }

    skip_sig_provider? = false

    decoded_input = Transaction.decoded_input_data(mock_transaction, skip_sig_provider?, @api_true)

    {mock_transaction, decoded_input,
     decoded_input |> Transaction.format_decoded_input() |> TransactionView.decoded_input()}
  end

  defp get_hash(%{hash: hash}), do: hash
  defp get_hash(%{"hash" => hash}), do: hash

  defp success_transaction_or_user_op?(%Transaction{status: :ok}), do: true
  defp success_transaction_or_user_op?(%UserOperation{status: status}), do: status
  defp success_transaction_or_user_op?(%{"hash" => _hash}), do: true
  defp success_transaction_or_user_op?(_), do: false
end
