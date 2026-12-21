# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.API.V2.AddressView do
  use BlockScoutWeb, :view
  use Utils.CompileTimeEnvHelper, chain_identity: [:explorer, :chain_identity]

  import BlockScoutWeb.Account.AuthController, only: [current_user: 1]

  alias BlockScoutWeb.{AddressContractView, AddressView}
  alias BlockScoutWeb.API.V2.{ApiView, Helper, InternalTransactionView, TokenView, TransactionView}
  alias Explorer.Account.WatchlistAddress
  alias Explorer.{Chain, Market}
  alias Explorer.Chain.Address
  alias Explorer.Chain.Address.{Activity, Counters}
  alias Explorer.Chain.Token.Instance
  alias Explorer.Chain.UserOperation

  @api_true [api?: true]

  def render("message.json", assigns) do
    ApiView.render("message.json", assigns)
  end

  def render("address.json", %{address: address, conn: conn}) do
    prepare_address(address, conn)
  end

  def render("token_balances.json", %{token_balances: token_balances}) do
    Enum.map(token_balances, &prepare_token_balance/1)
  end

  def render("coin_balance.json", %{coin_balance: coin_balance}) do
    prepare_coin_balance_history_entry(coin_balance)
  end

  def render("coin_balances.json", %{coin_balances: coin_balances, next_page_params: next_page_params}) do
    %{"items" => Enum.map(coin_balances, &prepare_coin_balance_history_entry/1), "next_page_params" => next_page_params}
  end

  def render("coin_balances_by_day.json", %{coin_balances_by_day: coin_balances_by_day}) do
    %{
      :items => Enum.map(coin_balances_by_day, &prepare_coin_balance_history_by_day_entry/1),
      :days =>
        Application.get_env(:block_scout_web, BlockScoutWeb.Chain.Address.CoinBalance)[:coin_balance_history_days]
    }
  end

  def render("tokens.json", %{tokens: tokens, next_page_params: next_page_params}) do
    %{"items" => Enum.map(tokens, &prepare_token_balance(&1, true)), "next_page_params" => next_page_params}
  end

  def render("addresses.json", %{
        addresses: addresses,
        next_page_params: next_page_params,
        exchange_rate: exchange_rate,
        total_supply: total_supply
      }) do
    %{
      items: Enum.map(addresses, &prepare_address_for_list/1),
      next_page_params: next_page_params,
      exchange_rate: exchange_rate.fiat_value,
      total_supply: total_supply && to_string(total_supply)
    }
  end

  def render("nft_list.json", %{token_instances: token_instances, token: token, next_page_params: next_page_params}) do
    %{
      "items" =>
        Enum.map(token_instances, fn nft ->
          nft
          |> prepare_nft(token)
          |> Map.delete("token")
        end),
      "next_page_params" => next_page_params
    }
  end

  def render("nft_list.json", %{token_instances: token_instances, next_page_params: next_page_params}) do
    %{"items" => Enum.map(token_instances, &prepare_nft(&1)), "next_page_params" => next_page_params}
  end

  def render("nft_collections.json", %{collections: nft_collections, next_page_params: next_page_params}) do
    %{"items" => Enum.map(nft_collections, &prepare_nft_collection(&1)), "next_page_params" => next_page_params}
  end

  def render("activity.json", %{
        items: items,
        nested_token_transfers: nested_token_transfers,
        summaries: summaries,
        next_page_params: next_page_params,
        conn: conn
      }) do
    {items, nested_token_transfers} =
      (items ++ nested_token_transfers)
      |> Activity.batch_map(
        [:transaction, :safe_transaction, :coin_transfer],
        &TransactionView.render("transactions.json", %{transactions: &1, conn: conn})
      )
      |> Activity.batch_map(
        [:token_transfer],
        &TransactionView.render("token_transfers.json", %{token_transfers: &1, conn: conn})
      )
      |> Activity.batch_map([:user_operation], &Enum.zip(&1, prepare_user_operations(&1)))
      |> Enum.split(Enum.count(items))

    nested_token_transfers =
      Enum.group_by(nested_token_transfers, fn {_type, token_transfer} -> token_transfer["transaction_hash"] end, fn
        {_type, token_transfer} -> token_transfer
      end)

    %{
      "items" => Enum.map(items, &prepare_activity_item(&1, summaries, nested_token_transfers)),
      "next_page_params" => next_page_params
    }
  end

  @doc """
  Prepares an address for display in the addresses list.

  ## Parameters
    - address: Address struct containing:
      - `:hash` - address hash
      - `:fetched_coin_balance` - current coin balance
      - `:transactions_count` - number of transactions

  ## Returns
    - Map containing:
      - `:hash` - address hash
      - `:coin_balance` - current coin balance value
      - `:transactions_count` - number of transactions as string
      - Additional address info fields from Helper.address_with_info/4
  """
  @spec prepare_address_for_list(Address.t()) :: map()
  def prepare_address_for_list(address) do
    nil
    |> Helper.address_with_info(address, address.hash, true)
    |> Map.put(:transactions_count, to_string(address.transactions_count))
    |> Map.put(:coin_balance, if(address.fetched_coin_balance, do: address.fetched_coin_balance.value))
  end

  @spec prepare_address(Address.t(), Plug.Conn.t()) :: map()
  defp prepare_address(address, conn) do
    base_info = Helper.address_with_info(conn, address, address.hash, true)

    balance = address.fetched_coin_balance && address.fetched_coin_balance.value
    exchange_rate = Market.get_coin_exchange_rate().fiat_value

    creation_transaction = Address.creation_transaction(address)
    creator_hash = creation_transaction && creation_transaction.from_address_hash
    creation_transaction_hash = creator_hash && AddressView.transaction_hash(address)
    token = address.token && TokenView.render("token.json", %{token: address.token})

    existence_checks = Counters.address_existence_checks(address.hash, @api_true)

    extended_info =
      Map.merge(base_info, %{
        "creator_address_hash" => creator_hash && Address.checksum(creator_hash),
        "creation_transaction_hash" => creation_transaction_hash,
        "creation_status" => creation_status(address),
        "token" => token,
        "coin_balance" => balance,
        "exchange_rate" => exchange_rate,
        "block_number_balance_updated_at" => address.fetched_coin_balance_block_number,
        "has_validated_blocks" => existence_checks.has_validated_blocks,
        "has_logs" => existence_checks.has_logs,
        "has_tokens" => existence_checks.has_tokens,
        "has_token_transfers" => existence_checks.has_token_transfers,
        "watchlist_address_id" => WatchlistAddress.select_watchlist_address_id(get_watchlist_id(conn), address.hash),
        "has_beacon_chain_withdrawals" => existence_checks.has_beacon_chain_withdrawals
      })

    extended_info
    |> chain_type_fields(%{
      address: address,
      creation_transaction_from_address: creation_transaction && creation_transaction.from_address
    })
  end

  @spec prepare_token_balance(Chain.Address.TokenBalance.t(), boolean()) :: map()
  defp prepare_token_balance(token_balance, fetch_token_instance? \\ false) do
    %{
      "value" => token_balance.value,
      "token" => TokenView.render("token.json", %{token: token_balance.token}),
      "token_id" => token_balance.token_id,
      "token_instance" =>
        if(fetch_token_instance? && token_balance.token_id,
          do:
            fetch_and_render_token_instance(
              token_balance.token_id,
              token_balance.token,
              token_balance.address_hash,
              token_balance
            )
        )
    }
  end

  def prepare_coin_balance_history_entry(coin_balance) do
    %{
      "transaction_hash" => coin_balance.transaction_hash,
      "block_number" => coin_balance.block_number,
      "delta" => coin_balance.delta,
      "value" => coin_balance.value,
      "block_timestamp" => coin_balance.block_timestamp
    }
  end

  def prepare_coin_balance_history_by_day_entry(coin_balance_by_day) do
    %{
      "date" => coin_balance_by_day.date,
      "value" => coin_balance_by_day.value
    }
  end

  def get_watchlist_id(conn) do
    case current_user(conn) do
      %{watchlist_id: wl_id} ->
        wl_id

      _ ->
        nil
    end
  end

  defp prepare_nft(nft) do
    prepare_nft(nft, nft.token)
  end

  defp prepare_nft(nft, token) do
    Map.merge(
      %{"token_type" => token.type, "value" => value(token.type, nft)},
      TokenView.prepare_token_instance(nft, token)
    )
  end

  defp prepare_nft_collection(collection) do
    %{
      "token" => TokenView.render("token.json", token: collection.token),
      "amount" => string_or_null(collection.distinct_token_instances_count || collection.value),
      "token_instances" =>
        Enum.map(collection.preloaded_token_instances, fn instance ->
          prepare_nft_for_collection(collection.token.type, instance)
        end)
    }
  end

  defp prepare_nft_for_collection(token_type, instance) do
    Map.merge(
      %{"token_type" => token_type, "value" => value(token_type, instance)},
      TokenView.prepare_token_instance(instance, nil)
    )
  end

  defp value("ERC-721", _), do: "1"
  defp value(_, nft), do: nft.current_token_balance && to_string(nft.current_token_balance.value)

  defp string_or_null(nil), do: nil
  defp string_or_null(other), do: to_string(other)

  defp prepare_activity_item({type, transaction}, summaries, nested_token_transfers)
       when type in [:transaction, :safe_transaction] do
    token_transfers = Map.get(nested_token_transfers, transaction["hash"], [])

    Map.merge(
      %{"type" => to_string(type), "transaction" => Map.merge(transaction, token_transfers_preview(token_transfers))},
      prepare_activity_summary(summaries, transaction["hash"])
    )
  end

  defp prepare_activity_item(
         {:user_operation, {user_operation, prepared_user_operation}},
         summaries,
         nested_token_transfers
       ) do
    log_indexes = UserOperation.log_indexes(user_operation)

    nested_token_transfers
    |> Map.get(user_operation.transaction_hash, [])
    |> Enum.filter(&(&1["log_index"] in log_indexes))
    |> token_transfers_preview()
    |> Map.merge(%{"type" => "user_operation", "user_operation" => prepared_user_operation})
    |> Map.merge(prepare_activity_summary(summaries, user_operation.hash))
  end

  defp prepare_activity_item({:coin_transfer, transaction}, _summaries, _nested_token_transfers) do
    %{"type" => "coin_transfer", "transaction" => transaction}
  end

  defp prepare_activity_item({:token_transfer, token_transfer}, _summaries, _nested_token_transfers) do
    %{"type" => "token_transfer", "token_transfer" => token_transfer}
  end

  defp prepare_activity_item({:internal_transaction, internal_transaction}, _summaries, _nested_token_transfers) do
    %{
      "type" => "internal_transaction",
      "internal_transaction" => InternalTransactionView.prepare_internal_transaction(internal_transaction)
    }
  end

  # The summary is `:timeout` when it couldn't be prepared or interpreted in
  # time, see `TransactionInterpretation.interpret_batch/1`.
  defp prepare_activity_summary(summaries, hash) do
    case Map.get(summaries, hash) do
      :timeout -> %{"summary" => nil, "summary_timed_out" => true}
      summary -> %{"summary" => summary, "summary_timed_out" => false}
    end
  end

  defp token_transfers_preview(token_transfers) do
    preview_count = Chain.get_token_transfers_per_transaction_preview_count()

    %{
      "token_transfers" => Enum.take(token_transfers, preview_count),
      "token_transfers_overflow" => Enum.count(token_transfers) > preview_count
    }
  end

  # The same format as of the items of `/api/v2/proxy/account-abstraction/operations`.
  defp prepare_user_operations(user_operations) do
    exchange_rate = Market.get_coin_exchange_rate().fiat_value
    historic_exchange_rates = user_operations |> Enum.map(& &1.timestamp) |> Helper.historic_exchange_rates()

    Enum.map(user_operations, &prepare_user_operation(&1, exchange_rate, historic_exchange_rates))
  end

  defp prepare_user_operation(user_operation, exchange_rate, historic_exchange_rates) do
    %{
      "hash" => user_operation.hash,
      "address" => Helper.address_with_info(user_operation.sender_address, user_operation.sender),
      "entry_point" => Helper.address_with_info(user_operation.entry_point_address, user_operation.entry_point),
      "entry_point_version" => user_operation.entry_point_version,
      "transaction_hash" => user_operation.transaction_hash,
      "block_number" => to_string(user_operation.block_number),
      "status" => user_operation.status,
      "fee" => user_operation.gas_price |> Decimal.mult(user_operation.gas_used) |> Decimal.to_string(:normal),
      "timestamp" => user_operation.timestamp,
      "exchange_rate" => exchange_rate,
      "historic_exchange_rate" => Helper.historic_exchange_rate(user_operation.timestamp, historic_exchange_rates)
    }
  end

  # TODO think about this approach mb refactor or mark deprecated for example.
  # Suggested solution: batch preload
  @spec fetch_and_render_token_instance(
          Decimal.t(),
          Ecto.Schema.belongs_to(Chain.Token.t()) | nil,
          Chain.Hash.Address.t(),
          Chain.Address.TokenBalance.t()
        ) :: map()
  def fetch_and_render_token_instance(token_id, token, address_hash, token_balance) do
    token_instance =
      case Instance.nft_instance_by_token_id_and_token_address(
             token_id,
             token.contract_address_hash,
             @api_true
           ) do
        # `%{hash: address_hash}` will match with `address_with_info(_, address_hash)` clause in `BlockScoutWeb.API.V2.Helper`
        {:ok, %Instance{} = token_instance} ->
          %Instance{
            token_instance
            | owner: %{hash: address_hash},
              owner_address_hash: address_hash,
              current_token_balance: token_balance
          }

        {:error, :not_found} ->
          %Instance{
            token_id: token_id,
            metadata: nil,
            owner: %Address{hash: address_hash},
            owner_address_hash: address_hash,
            current_token_balance: token_balance,
            token_contract_address_hash: token.contract_address_hash
          }
          |> Instance.put_is_unique(token, @api_true)
      end

    TokenView.render("token_instance.json", %{
      token_instance: token_instance,
      token: token
    })
  end

  @spec creation_status(Address.t()) :: :success | :failed | :selfdestructed | nil
  defp creation_status(address) do
    with true <- Address.smart_contract?(address),
         {status, _bytecode} <- AddressContractView.contract_creation_code(address) do
      case status do
        :ok -> :success
        :failed -> :failed
        :selfdestructed -> :selfdestructed
      end
    else
      _ -> nil
    end
  end

  @spec chain_type_fields(
          map(),
          %{address: Address.t(), creation_transaction_from_address: Address.t()}
        ) :: map()
  case @chain_identity do
    {:filecoin, nil} ->
      defp chain_type_fields(result, %{creation_transaction_from_address: creation_transaction_from_address}) do
        # credo:disable-for-next-line Credo.Check.Design.AliasUsage
        BlockScoutWeb.API.V2.FilecoinView.put_filecoin_robust_address(result, %{
          address: creation_transaction_from_address,
          field_prefix: "creator"
        })
      end

    {:optimism, :celo} ->
      defp chain_type_fields(result, %{address: address}) do
        # credo:disable-for-next-line Credo.Check.Design.AliasUsage
        BlockScoutWeb.API.V2.CeloView.extend_address_json_response(result, address)
      end

    {:zilliqa, nil} ->
      defp chain_type_fields(result, %{address: address}) do
        # credo:disable-for-next-line Credo.Check.Design.AliasUsage
        BlockScoutWeb.API.V2.ZilliqaView.extend_address_json_response(result, address)
      end

    _ ->
      defp chain_type_fields(result, _params) do
        result
      end
  end
end
