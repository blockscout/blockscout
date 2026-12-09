# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Models.TransactionStateHelper do
  @moduledoc """
    Transaction state changes related functions
  """

  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  import Explorer.Chain.Address.Reputation, only: [reputation_association: 0]
  import Explorer.PagingOptions, only: [default_paging_options: 0]
  import Explorer.Chain.SmartContract, only: [burn_address_hash_string: 0]
  import Explorer.Chain.SmartContract.Proxy.Models.Implementation, only: [proxy_implementations_association: 0]

  alias Explorer.{Chain, PagingOptions, Repo}

  alias Explorer.Chain.{
    Address.CoinBalance,
    BlockNumberHelper,
    DenormalizationHelper,
    InternalTransaction,
    Transaction,
    Wei
  }

  alias Explorer.Chain.Cache.StateChanges
  alias Explorer.Chain.Transaction.StateChange
  alias Indexer.Fetcher.OnDemand.CoinBalance, as: CoinBalanceOnDemand
  alias Indexer.Fetcher.OnDemand.InternalTransaction, as: InternalTransactionOnDemand
  alias Indexer.Fetcher.OnDemand.TokenBalance, as: TokenBalanceOnDemand

  {:ok, burn_address_hash} = Chain.string_to_address_hash(burn_address_hash_string())
  @burn_address_hash burn_address_hash

  @doc """
  This function takes transaction, fetches all the transactions before this one from the same block
  together with internal transactions and token transfers and calculates native coin and token
  balances before and after this transaction.

  With the internal transactions storage disabled, the internal transactions of the block are traced on the node. When
  the block fails to be traced, `{:error, {:internal_transactions_trace_failed, block_number}}` is returned, since the
  coin balance changes would miss the value moved by the internal transactions.
  """
  @spec state_changes(Transaction.t(), [Chain.paging_options() | Chain.api?()]) ::
          {:ok, [StateChange.t()]} | {:error, {:internal_transactions_trace_failed, non_neg_integer()}}
  def state_changes(transaction, options \\ [])

  def state_changes(%Transaction{} = transaction, options) do
    paging_options = Keyword.get(options, :paging_options, default_paging_options())
    {offset} = paging_options.key || {0}

    cached_state_changes = if offset > 0, do: StateChanges.get(transaction.hash)

    with {:ok, state_changes} <- cached_or_new_state_changes(cached_state_changes, transaction, options) do
      {:ok, Enum.drop(state_changes, offset)}
    end
  end

  def state_changes(_transaction, _options), do: {:ok, []}

  defp cached_or_new_state_changes(%StateChanges{state_changes: state_changes}, _transaction, _options),
    do: {:ok, state_changes}

  defp cached_or_new_state_changes(_cached_state_changes, transaction, options),
    do: get_and_cache_state_changes(transaction, options)

  defp get_and_cache_state_changes(transaction, options) do
    with {:ok, state_changes} <- do_state_changes(transaction, options) do
      StateChanges.update(%StateChanges{
        transaction_hash: transaction.hash,
        state_changes: state_changes
      })

      {:ok, state_changes}
    end
  end

  defp do_state_changes(%Transaction{} = transaction, options) do
    block_transactions =
      transaction.block_hash
      |> Chain.block_to_transactions(
        paging_options: %PagingOptions{key: nil, page_size: nil},
        api?: Keyword.get(options, :api?, false)
      )
      |> Enum.filter(&(&1.index <= transaction.index))
      |> Repo.preload([:token_transfers])

    with {:ok, block_transactions} <- preload_internal_transactions(block_transactions, transaction, options) do
      {:ok, do_state_changes(transaction, block_transactions, options)}
    end
  end

  defp do_state_changes(transaction, block_transactions, options) do
    transaction =
      block_transactions
      |> Enum.find(&(&1.hash == transaction.hash))
      |> Repo.preload(
        [
          token_transfers: [
            token: reputation_association(),
            from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
            to_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]
          ],
          block: [miner: [:names, :smart_contract, proxy_implementations_association()]],
          from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
          to_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]
        ] ++ chain_type_address_preloads()
      )
      |> preload_internal_transactions_addresses(options)

    previous_block_number = BlockNumberHelper.previous_block_number(transaction.block_number)

    coin_balances_before_block = transaction_to_coin_balances(transaction, previous_block_number, options)

    coin_balances_before_transaction =
      StateChange.coin_balances_before(transaction, block_transactions, coin_balances_before_block)

    native_coin_entries = StateChange.native_coin_entries(transaction, coin_balances_before_transaction)

    token_balances_before =
      transaction.token_transfers
      |> Enum.reduce(%{}, &token_transfers_to_balances_reducer(&1, &2, previous_block_number, options))
      |> StateChange.token_balances_before(transaction, block_transactions)

    tokens_entries =
      transaction.token_transfers
      |> StateChange.token_entries(token_balances_before)
      |> StateChange.put_ui_multipliers(transaction, options)

    native_coin_entries ++ tokens_entries
  end

  @internal_transaction_address_preloads [:scam_badge, :names, :smart_contract, proxy_implementations_association()]

  # With the internal transactions storage disabled, the internal transactions of the block are traced on the node:
  # the value they move changes the coin balances. The zero-value calls deleted from the DB don't, so the DB is enough
  # with the storage on. Only the transactions up to this one are needed, so the later ones are not traced.
  defp preload_internal_transactions(
         block_transactions,
         %Transaction{block_number: block_number, index: transaction_index},
         options
       ) do
    if InternalTransaction.present_in_db?(block_number, false) do
      {:ok, Transaction.preload_internal_transactions(block_transactions)}
    else
      fetch_options = [to_transaction_index: transaction_index, api?: Keyword.get(options, :api?, false)]

      case InternalTransactionOnDemand.fetch_all_by_block(block_number, fetch_options) do
        {:ok, internal_transactions} ->
          internal_transactions_by_index = Enum.group_by(internal_transactions, & &1.transaction_index)

          {:ok,
           Enum.map(
             block_transactions,
             &%{&1 | internal_transactions: Map.get(internal_transactions_by_index, &1.index, [])}
           )}

        :error ->
          {:error, {:internal_transactions_trace_failed, block_number}}
      end
    end
  end

  defp preload_internal_transactions_addresses(%Transaction{block_number: block_number} = transaction, options) do
    if InternalTransaction.present_in_db?(block_number, false) do
      Transaction.preload_internal_transactions(transaction,
        from_address: @internal_transaction_address_preloads,
        to_address: @internal_transaction_address_preloads
      )
    else
      # the internal transactions traced on the node don't have their addresses preloaded
      Map.update!(
        transaction,
        :internal_transactions,
        &Chain.preload_address_participants(
          &1,
          [{:from_address_hash, :from_address}, {:to_address_hash, :to_address}],
          Map.new(@internal_transaction_address_preloads, fn association -> {association, :optional} end),
          options
        )
      )
    end
  end

  defp transaction_to_coin_balances(transaction, previous_block_number, options) do
    initial_coin_balances =
      %{
        transaction.from_address_hash =>
          {transaction.from_address, coin_balance(transaction.from_address_hash, previous_block_number, options)},
        transaction.to_address_hash =>
          {transaction.to_address, coin_balance(transaction.to_address_hash, previous_block_number, options)},
        transaction.block.miner_hash =>
          {transaction.block.miner, coin_balance(transaction.block.miner_hash, previous_block_number, options)}
      }
      |> put_fee_payer_coin_balance(transaction, previous_block_number, options)
      |> put_calls_recipients_coin_balances(transaction, previous_block_number, options)

    Enum.reduce(
      transaction.internal_transactions,
      initial_coin_balances,
      &internal_transaction_to_coin_balances(&1, previous_block_number, options, &2)
    )
  end

  if @chain_type == :eden do
    defp put_fee_payer_coin_balance(
           coin_balances,
           %Transaction{fee_payer_address_hash: fee_payer_address_hash} = transaction,
           previous_block_number,
           options
         )
         when not is_nil(fee_payer_address_hash) do
      Map.put_new_lazy(coin_balances, fee_payer_address_hash, fn ->
        {transaction.fee_payer_address, coin_balance(fee_payer_address_hash, previous_block_number, options)}
      end)
    end
  end

  defp put_fee_payer_coin_balance(coin_balances, _transaction, _previous_block_number, _options), do: coin_balances

  if @chain_type == :eden do
    alias Explorer.Chain.Address

    defp put_calls_recipients_coin_balances(coin_balances, transaction, previous_block_number, options) do
      transaction
      |> Transaction.calls_value_by_recipient()
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(coin_balances, &1))
      |> case do
        [] ->
          coin_balances

        address_hashes ->
          addresses = hashes_to_addresses(address_hashes, options)

          Enum.reduce(address_hashes, coin_balances, fn address_hash, acc ->
            Map.put(
              acc,
              address_hash,
              {addresses[address_hash] || %Address{hash: address_hash},
               coin_balance(address_hash, previous_block_number, options)}
            )
          end)
      end
    end

    defp hashes_to_addresses(address_hashes, options) do
      address_hashes
      |> Chain.hashes_to_addresses(options)
      |> Chain.select_repo(options).preload([
        :scam_badge,
        :names,
        :smart_contract,
        proxy_implementations_association()
      ])
      |> Map.new(&{&1.hash, &1})
    end
  else
    defp put_calls_recipients_coin_balances(coin_balances, _transaction, _previous_block_number, _options),
      do: coin_balances
  end

  if @chain_type == :eden do
    defp chain_type_address_preloads,
      do: [fee_payer_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]]
  else
    defp chain_type_address_preloads, do: []
  end

  defp internal_transaction_to_coin_balances(
         %InternalTransaction{call_type: call_type, call_type_enum: call_type_enum},
         _,
         _,
         acc
       )
       when :delegatecall in [call_type, call_type_enum],
       do: acc

  defp internal_transaction_to_coin_balances(internal_transaction, previous_block_number, options, acc) do
    if not is_nil(internal_transaction.value) and Decimal.positive?(Wei.to(internal_transaction.value, :wei)) do
      acc
      |> Map.put_new_lazy(internal_transaction.from_address_hash, fn ->
        {internal_transaction.from_address,
         coin_balance(internal_transaction.from_address_hash, previous_block_number, options)}
      end)
      |> Map.put_new_lazy(internal_transaction.to_address_hash, fn ->
        {internal_transaction.to_address,
         coin_balance(internal_transaction.to_address_hash, previous_block_number, options)}
      end)
    else
      acc
    end
  end

  defp coin_balance(address_hash, _block_number, _options) when is_nil(address_hash) do
    Wei.zero()
  end

  defp coin_balance(address_hash, block_number, options) do
    case CoinBalance.get_coin_balance(address_hash, block_number, options) do
      %{value: val} when not is_nil(val) ->
        val

      _ ->
        CoinBalanceOnDemand.trigger_historic_fetch(options[:ip], address_hash, block_number)
        Wei.zero()
    end
  end

  defp token_balances(address_hash, token_transfer, block_number, options) do
    token = token_transfer.token

    token_ids =
      if token.type == "ERC-1155" do
        token_transfer.token_ids
      else
        [nil]
      end

    Enum.into(token_ids, %{transfers: []}, &{&1, token_balance(address_hash, block_number, token, &1, options)})
  end

  defp token_balance(@burn_address_hash, _block_number, _token, _token_id, _options) do
    Decimal.new(0)
  end

  defp token_balance(address_hash, block_number, token, token_id, options) do
    case Chain.get_token_balance(address_hash, token.contract_address_hash, block_number, token_id, options) do
      %{value: val} when not is_nil(val) ->
        val

      _ ->
        TokenBalanceOnDemand.trigger_historic_fetch(
          options[:ip],
          address_hash,
          token.contract_address_hash,
          token.type,
          token_id,
          block_number
        )

        Decimal.new(0)
    end
  end

  defp token_transfers_to_balances_reducer(transfer, balances, prev_block, options) do
    token_type =
      if DenormalizationHelper.tt_denormalization_finished?() do
        transfer.token_type
      else
        transfer.token && transfer.token.type
      end

    # Skip ERC-7984 (confidential) transfers - we can't track encrypted balances
    if token_type == "ERC-7984" do
      balances
    else
      from = transfer.from_address
      to = transfer.to_address
      token_hash = transfer.token_contract_address_hash

      balances
      |> case do
        # from address already in the map
        %{^from => %{^token_hash => _}} = balances ->
          balances

        # we need to add from address into the map
        balances ->
          put_in(
            balances,
            Enum.map([from, token_hash], &Access.key(&1, %{})),
            token_balances(from.hash, transfer, prev_block, options)
          )
      end
      |> case do
        # to address already in the map
        %{^to => %{^token_hash => _}} = balances ->
          balances

        # we need to add to address into the map
        balances ->
          put_in(
            balances,
            Enum.map([to, token_hash], &Access.key(&1, %{})),
            token_balances(to.hash, transfer, prev_block, options)
          )
      end
    end
  end
end
