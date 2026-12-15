# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Chain do
  @moduledoc """
  Converts the `param` to the corresponding resource that uses that format of param.
  """
  use Utils.CompileTimeEnvHelper, chain_type: [:explorer, :chain_type]

  import Explorer.Chain,
    only: [
      hash_to_block: 1,
      hash_to_transaction: 1,
      number_to_block: 1,
      string_to_address_hash: 1,
      string_to_full_hash: 1
    ]

  import Explorer.Chain.SmartContract.Proxy.Models.Implementation, only: [proxy_implementations_association: 0]

  import Explorer.PagingOptions, only: [default_paging_options: 0]

  import BlockScoutWeb.PagingHelper, only: [delete_parameters_from_next_page_params: 1]

  import Explorer.Helper, only: [parse_boolean: 1, parse_decimal: 1, parse_integer: 1]

  alias BlockScoutWeb.PagingHelper
  alias Ecto.Association.NotLoaded
  alias Explorer.Account.{TagAddress, TagTransaction, WatchlistAddress}
  alias Explorer.Chain.Beacon.Reader, as: BeaconReader

  alias Explorer.Chain.{
    Address,
    Address.CoinBalance,
    Address.CurrentTokenBalance,
    Beacon.Blob,
    Block,
    Block.Reward,
    Hash,
    InternalTransaction,
    Log,
    Search,
    SmartContract,
    Token,
    Token.Instance,
    TokenTransfer,
    Transaction,
    UserOperation,
    Wei
  }

  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.Chain.Optimism.FrameSequence, as: OptimismFrameSequence
  alias Explorer.Chain.Optimism.OutputRoot, as: OptimismOutputRoot
  alias Explorer.Chain.Scroll.Batch, as: ScrollBatch
  alias Explorer.Chain.Scroll.Bridge, as: ScrollBridge
  alias Explorer.{Etherscan, PagingOptions}
  alias Explorer.Migrator.DeleteZeroValueInternalTransactions
  alias Indexer.Fetcher.OnDemand.InternalTransaction, as: InternalTransactionOnDemand
  alias Plug.Conn

  @default_paging_options default_paging_options()
  @address_hash_len 40
  @full_hash_len 64

  def current_filter(%{paging_options: paging_options} = params) do
    params
    |> (&(Map.get(&1, "filter") || Map.get(&1, :filter))).()
    |> case do
      "to" -> [direction: :to, paging_options: paging_options]
      "from" -> [direction: :from, paging_options: paging_options]
      _ -> [paging_options: paging_options]
    end
  end

  def current_filter(params) do
    params
    |> (&(Map.get(&1, "filter") || Map.get(&1, :filter))).()
    |> case do
      "to" -> [direction: :to]
      "from" -> [direction: :from]
      _ -> []
    end
  end

  @spec from_param(String.t()) ::
          {:ok, Address.t() | Block.t() | Transaction.t() | UserOperation.t() | Blob.t()} | {:error, :not_found}
  def from_param(param)

  def from_param("0x" <> number_string = param) when byte_size(number_string) == @address_hash_len,
    do: address_from_param(param)

  def from_param("0x" <> number_string = param) when byte_size(number_string) == @full_hash_len,
    do: block_or_transaction_or_operation_or_blob_from_param(param)

  def from_param(param) when byte_size(param) == @address_hash_len,
    do: address_from_param("0x" <> param)

  def from_param(param) when byte_size(param) == @full_hash_len,
    do: block_or_transaction_or_operation_or_blob_from_param("0x" <> param)

  if @chain_type == :filecoin do
    def from_param(string) when is_binary(string) do
      case param_to_block_number(string) do
        {:ok, number} ->
          number_to_block(number)

        _ ->
          case Search.maybe_parse_filecoin_address(string) do
            {:ok, filecoin_address} ->
              result =
                filecoin_address
                |> Search.address_by_filecoin_id_or_robust()
                # credo:disable-for-next-line Credo.Check.Design.AliasUsage
                |> Explorer.Chain.select_repo(api?: true).one()

              (result && {:ok, result}) || {:error, :not_found}

            _ ->
              search_ens_domain(string)
          end
      end
    end
  else
    def from_param(string) when is_binary(string) do
      case param_to_block_number(string) do
        {:ok, number} ->
          number_to_block(number)

        _ ->
          search_ens_domain(string)
      end
    end
  end

  @spec next_page_params_for_state_changes(list(), map(), PagingOptions.t()) :: {list(), map() | nil}
  def next_page_params_for_state_changes(list_plus_one, params, %PagingOptions{page_size: page_size}) do
    actual_page_size = page_size - 1
    {items, next_page} = Enum.split(list_plus_one, actual_page_size)

    next_page_params =
      case next_page do
        [] ->
          nil

        _ ->
          current_count = params[:state_changes_count] || parse_integer(params["state_changes_count"]) || 0
          %{state_changes_count: current_count + Enum.count(items)}
      end

    {items, next_page_params}
  end

  @doc """
    Makes Explorer.PagingOptions map. Overloaded by different params in the input map
    for different modules using this function.
  """
  @spec paging_options(any) :: [{:paging_options, Explorer.PagingOptions.t()}, ...]
  def paging_options(params) do
    params
    |> do_paging_options()
    |> maybe_override_page_size(params)
  end

  # todo: function clause for the old UI, to be removed later
  defp do_paging_options(%{
         "hash" => hash_string,
         "fetched_coin_balance" => fetched_coin_balance_string,
         "transactions_count" => transactions_count_string
       })
       when is_binary(hash_string) do
    case string_to_address_hash(hash_string) do
      {:ok, address_hash} ->
        [
          paging_options: %{
            @default_paging_options
            | key: %{
                fetched_coin_balance: decimal_parse(fetched_coin_balance_string),
                hash: address_hash,
                transactions_count: parse_integer(transactions_count_string)
              }
          }
        ]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{
         hash: hash_string,
         fetched_coin_balance: fetched_coin_balance_string,
         transactions_count: transactions_count_string
       })
       when is_binary(hash_string) do
    case string_to_address_hash(hash_string) do
      {:ok, address_hash} ->
        [
          paging_options: %{
            @default_paging_options
            | key: %{
                fetched_coin_balance: decimal_parse(fetched_coin_balance_string),
                hash: address_hash,
                transactions_count: parse_integer(transactions_count_string)
              }
          }
        ]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{
         fee: fee_string,
         value: value_string,
         block_number: block_number_string,
         index: index_string,
         inserted_at: inserted_at,
         hash: hash_string
       }) do
    case string_to_full_hash(hash_string) do
      {:ok, hash} ->
        [
          paging_options: %{
            @default_paging_options
            | key: %{
                fee: decimal_parse(fee_string),
                value: decimal_parse(value_string),
                block_number: parse_integer(block_number_string),
                index: parse_integer(index_string),
                inserted_at: inserted_at,
                hash: hash
              }
          }
        ]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(
         %{
           "market_cap" => market_cap_string,
           "holders_count" => holders_count_string,
           "name" => name_string,
           "contract_address_hash" => contract_address_hash_string,
           "is_name_null" => is_name_null
         } = params
       )
       when is_binary(market_cap_string) and is_binary(holders_count_string) and is_binary(name_string) and
              is_binary(contract_address_hash_string) do
    market_cap_decimal = decimal_parse(market_cap_string)

    fiat_value_decimal = decimal_parse(params["fiat_value"])

    holders_count = parse_integer(holders_count_string)
    token_name = if is_name_null, do: nil, else: name_string

    case Hash.Address.cast(contract_address_hash_string) do
      {:ok, contract_address_hash} ->
        [
          paging_options: %{
            @default_paging_options
            | key: %{
                fiat_value: fiat_value_decimal,
                circulating_market_cap: market_cap_decimal,
                holder_count: holders_count,
                name: token_name,
                contract_address_hash: contract_address_hash
              }
          }
        ]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(
         %{
           market_cap: market_cap_string,
           holders_count: holders_count_string,
           name: name_string,
           contract_address_hash: contract_address_hash_string,
           is_name_null: is_name_null
         } = params
       )
       when is_binary(market_cap_string) and is_binary(holders_count_string) and is_binary(name_string) and
              is_binary(contract_address_hash_string) do
    market_cap_decimal = decimal_parse(market_cap_string)

    fiat_value_decimal = decimal_parse(params[:fiat_value])

    holders_count = parse_integer(holders_count_string)
    token_name = if is_name_null, do: nil, else: name_string

    case Hash.Address.cast(contract_address_hash_string) do
      {:ok, contract_address_hash} ->
        [
          paging_options: %{
            @default_paging_options
            | key: %{
                fiat_value: fiat_value_decimal,
                circulating_market_cap: market_cap_decimal,
                holder_count: holders_count,
                name: token_name,
                contract_address_hash: contract_address_hash
              }
          }
        ]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{
         "block_number" => block_number_string,
         "transaction_index" => transaction_index_string,
         "index" => index_string
       })
       when is_binary(block_number_string) and is_binary(transaction_index_string) and is_binary(index_string) do
    with {block_number, ""} <- Integer.parse(block_number_string),
         {transaction_index, ""} <- Integer.parse(transaction_index_string),
         {index, ""} <- Integer.parse(index_string) do
      [paging_options: %{@default_paging_options | key: {block_number, transaction_index, index}}]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{
         block_number: block_number,
         transaction_index: transaction_index,
         index: index
       }) do
    [paging_options: %{@default_paging_options | key: {block_number, transaction_index, index}}]
  end

  defp do_paging_options(%{
         "block_number" => block_number_string,
         "index" => index_string,
         "batch_log_index" => batch_log_index_string,
         "batch_block_hash" => batch_block_hash_string,
         "batch_transaction_hash" => batch_transaction_hash_string,
         "index_in_batch" => index_in_batch_string
       })
       when is_binary(block_number_string) and is_binary(index_string) and is_binary(batch_log_index_string) and
              is_binary(batch_block_hash_string) and is_binary(batch_transaction_hash_string) and
              is_binary(index_in_batch_string) do
    with {block_number, ""} <- Integer.parse(block_number_string),
         {index, ""} <- Integer.parse(index_string),
         {index_in_batch, ""} <- Integer.parse(index_in_batch_string),
         {:ok, batch_transaction_hash} <- string_to_full_hash(batch_transaction_hash_string),
         {:ok, batch_block_hash} <- string_to_full_hash(batch_block_hash_string),
         {batch_log_index, ""} <- Integer.parse(batch_log_index_string) do
      [
        paging_options: %{
          @default_paging_options
          | key: {block_number, index},
            batch_key: {batch_block_hash, batch_transaction_hash, batch_log_index, index_in_batch}
        }
      ]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{
         "batch_log_index" => batch_log_index_string,
         "batch_block_hash" => batch_block_hash_string,
         "batch_transaction_hash" => batch_transaction_hash_string,
         "index_in_batch" => index_in_batch_string
       })
       when is_binary(batch_log_index_string) and is_binary(batch_block_hash_string) and
              is_binary(batch_transaction_hash_string) and is_binary(index_in_batch_string) do
    with {index_in_batch, ""} <- Integer.parse(index_in_batch_string),
         {:ok, batch_transaction_hash} <- string_to_full_hash(batch_transaction_hash_string),
         {:ok, batch_block_hash} <- string_to_full_hash(batch_block_hash_string),
         {batch_log_index, ""} <- Integer.parse(batch_log_index_string) do
      [
        paging_options: %{
          @default_paging_options
          | batch_key: {batch_block_hash, batch_transaction_hash, batch_log_index, index_in_batch}
        }
      ]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{
         block_number: block_number,
         index: index,
         batch_log_index: batch_log_index,
         batch_block_hash: batch_block_hash_string,
         batch_transaction_hash: batch_transaction_hash_string,
         index_in_batch: index_in_batch
       })
       when is_binary(batch_transaction_hash_string) and is_binary(batch_block_hash_string) do
    with {:ok, batch_transaction_hash} <- string_to_full_hash(batch_transaction_hash_string),
         {:ok, batch_block_hash} <- string_to_full_hash(batch_block_hash_string) do
      [
        paging_options: %{
          @default_paging_options
          | key: {block_number, index},
            batch_key: {batch_block_hash, batch_transaction_hash, batch_log_index, index_in_batch}
        }
      ]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{
         batch_log_index: batch_log_index,
         batch_block_hash: batch_block_hash_string,
         batch_transaction_hash: batch_transaction_hash_string,
         index_in_batch: index_in_batch
       })
       when is_binary(batch_block_hash_string) and
              is_binary(batch_transaction_hash_string) do
    with {:ok, batch_transaction_hash} <- string_to_full_hash(batch_transaction_hash_string),
         {:ok, batch_block_hash} <- string_to_full_hash(batch_block_hash_string) do
      [
        paging_options: %{
          @default_paging_options
          | batch_key: {batch_block_hash, batch_transaction_hash, batch_log_index, index_in_batch}
        }
      ]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{"block_number" => block_number_string, "index" => index_string})
       when is_binary(block_number_string) and is_binary(index_string) do
    with {block_number, ""} <- Integer.parse(block_number_string),
         {index, ""} <- Integer.parse(index_string) do
      [paging_options: %{@default_paging_options | key: {block_number, index}}]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{block_number: block_number, index: index}) do
    [paging_options: %{@default_paging_options | key: {block_number, index}}]
  end

  defp do_paging_options(%{block_number: block_number, log_index: log_index}) do
    [paging_options: %{@default_paging_options | key: {block_number, log_index}}]
  end

  defp do_paging_options(%{"block_number" => block_number_string}) when is_binary(block_number_string) do
    case Integer.parse(block_number_string) do
      {block_number, ""} ->
        [paging_options: %{@default_paging_options | key: {block_number}}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{block_number: block_number}) do
    [paging_options: %{@default_paging_options | key: {block_number}}]
  end

  defp do_paging_options(%{"transaction_index" => transaction_index_string, "index" => index_string})
       when is_binary(transaction_index_string) and is_binary(index_string) do
    with {transaction_index, ""} <- Integer.parse(transaction_index_string),
         {index, ""} <- Integer.parse(index_string) do
      [paging_options: %{@default_paging_options | key: %{transaction_index: transaction_index, index: index}}]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{"transaction_index" => transaction_index, "index" => index})
       when is_integer(transaction_index) and is_integer(index) do
    [paging_options: %{@default_paging_options | key: %{transaction_index: transaction_index, index: index}}]
  end

  defp do_paging_options(%{transaction_index: transaction_index, index: index}) do
    [paging_options: %{@default_paging_options | key: %{transaction_index: transaction_index, index: index}}]
  end

  defp do_paging_options(%{"index" => index_string}) when is_binary(index_string) do
    case Integer.parse(index_string) do
      {index, ""} ->
        [paging_options: %{@default_paging_options | key: {index}}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{"index" => index}) when is_integer(index) do
    [paging_options: %{@default_paging_options | key: {index}}]
  end

  defp do_paging_options(%{index: index}) do
    [paging_options: %{@default_paging_options | key: {index}}]
  end

  defp do_paging_options(%{"nonce" => nonce}) when is_binary(nonce) or is_integer(nonce),
    do: nonce_paging_options(nonce)

  defp do_paging_options(%{nonce: nonce}), do: nonce_paging_options(nonce)

  defp do_paging_options(%{"number" => number_string}) when is_binary(number_string) do
    case Integer.parse(number_string) do
      {number, ""} ->
        [paging_options: %{@default_paging_options | key: {number}}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{"number" => number}) when is_integer(number) do
    [paging_options: %{@default_paging_options | key: {number}}]
  end

  defp do_paging_options(%{number: number}) do
    [paging_options: %{@default_paging_options | key: {number}}]
  end

  defp do_paging_options(%{"inserted_at" => inserted_at_string, "hash" => hash_string})
       when is_binary(inserted_at_string) and is_binary(hash_string) do
    with {:ok, inserted_at, _} <- DateTime.from_iso8601(inserted_at_string),
         {:ok, hash} <- string_to_full_hash(hash_string) do
      [paging_options: %{@default_paging_options | key: {inserted_at, hash}, is_pending_transaction: true}]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{inserted_at: inserted_at, hash: hash_string}) when is_binary(hash_string) do
    case string_to_full_hash(hash_string) do
      {:ok, hash} ->
        [paging_options: %{@default_paging_options | key: {inserted_at, hash}, is_pending_transaction: true}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{"token_name" => name, "token_type" => type, "token_inserted_at" => inserted_at}),
    do: [paging_options: %{@default_paging_options | key: {name, type, inserted_at}}]

  defp do_paging_options(%{token_name: name, token_type: type, token_inserted_at: inserted_at}),
    do: [paging_options: %{@default_paging_options | key: {name, type, inserted_at}}]

  defp do_paging_options(%{"value" => value, "address_hash" => address_hash}) do
    [paging_options: %{@default_paging_options | key: {cursor_to_decimal(value), address_hash}}]
  end

  defp do_paging_options(%{value: "", address_hash: address_hash}) do
    [paging_options: %{@default_paging_options | key: {nil, address_hash}}]
  end

  defp do_paging_options(%{value: "null", address_hash: address_hash}) do
    [paging_options: %{@default_paging_options | key: {nil, address_hash}}]
  end

  defp do_paging_options(%{value: value, address_hash: address_hash}) do
    [paging_options: %{@default_paging_options | key: {cursor_to_decimal(value), address_hash}}]
  end

  defp do_paging_options(%{"fiat_value" => fiat_value_string, "value" => value_string, "id" => id_string})
       when is_binary(fiat_value_string) and is_binary(value_string) and is_binary(id_string) do
    with {id, ""} <- Integer.parse(id_string),
         {value, ""} <- parse_decimal(value_string),
         {_id, _value, {fiat_value, ""}} <- {id, value, parse_decimal(fiat_value_string)} do
      [paging_options: %{@default_paging_options | key: {fiat_value, value, id}}]
    else
      {id, value, :error} ->
        [paging_options: %{@default_paging_options | key: {nil, value, id}}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{fiat_value: fiat_value_string, value: value_string, id: id})
       when is_binary(fiat_value_string) and is_binary(value_string) do
    with {value, ""} <- parse_decimal(value_string),
         {_id, _value, {fiat_value, ""}} <- {id, value, parse_decimal(fiat_value_string)} do
      [paging_options: %{@default_paging_options | key: {fiat_value, value, id}}]
    else
      {id, value, :error} ->
        [paging_options: %{@default_paging_options | key: {nil, value, id}}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{"value" => value_string, "id" => id_string})
       when is_binary(value_string) and is_binary(id_string) do
    with {id, ""} <- Integer.parse(id_string),
         {value, ""} <- parse_decimal(value_string) do
      [paging_options: %{@default_paging_options | key: {nil, value, id}}]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{value: value, id: id}) do
    [paging_options: %{@default_paging_options | key: {nil, cursor_to_decimal(value), id}}]
  end

  defp do_paging_options(%{"state_changes_count" => state_changes_count_string})
       when is_binary(state_changes_count_string) do
    case Integer.parse(state_changes_count_string) do
      {count, ""} -> [paging_options: %{@default_paging_options | key: {count}}]
      _ -> [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{state_changes_count: state_changes_count}) when is_integer(state_changes_count) do
    [paging_options: %{@default_paging_options | key: {state_changes_count}}]
  end

  defp do_paging_options(%{"l1_block_number" => block_number, "transaction_hash" => transaction_hash}) do
    with {block_number, ""} <- Integer.parse(block_number),
         {:ok, transaction_hash} <- string_to_full_hash(transaction_hash) do
      [paging_options: %{@default_paging_options | key: {block_number, transaction_hash}}]
    else
      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{l1_block_number: block_number, transaction_hash: transaction_hash}) do
    case string_to_full_hash(transaction_hash) do
      {:ok, transaction_hash} ->
        [paging_options: %{@default_paging_options | key: {block_number, transaction_hash}}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  # clause for pagination of entities:
  # - Account's entities
  # - Arbitrum cross chain messages
  defp do_paging_options(%{"id" => id_string}) when is_binary(id_string) do
    case Integer.parse(id_string) do
      {id, ""} ->
        [paging_options: %{@default_paging_options | key: {id}}]

      _ ->
        [paging_options: @default_paging_options]
    end
  end

  defp do_paging_options(%{"id" => id}) when is_integer(id) do
    [paging_options: %{@default_paging_options | key: {id}}]
  end

  # clause for pagination of entities:
  # - Optimism frame sequences
  # - Scroll cross chain messages
  defp do_paging_options(%{id: id}) do
    [paging_options: %{@default_paging_options | key: {id}}]
  end

  defp do_paging_options(%{
         token_contract_address_hash: token_contract_address_hash,
         token_id: token_id,
         token_type: token_type
       }) do
    [
      paging_options: %{
        @default_paging_options
        | key: {token_contract_address_hash, cursor_to_decimal(token_id), token_type}
      }
    ]
  end

  defp do_paging_options(%{token_contract_address_hash: token_contract_address_hash, token_type: token_type}) do
    [paging_options: %{@default_paging_options | key: {token_contract_address_hash, token_type}}]
  end

  # Clause for `Explorer.Chain.Stability.Validator`,
  #  returned by `BlockScoutWeb.API.V2.ValidatorController.stability_validators_list/2` (`/api/v2/validators/stability`).
  # The endpoint is OpenAPI-spec'd, so `CastAndValidate` delivers atom-keyed params with the
  # `blocks_validated` value already cast to an integer.
  defp do_paging_options(%{
         state: state,
         address_hash: address_hash_string,
         blocks_validated: blocks_validated
       })
       when is_integer(blocks_validated) do
    [
      paging_options: %{
        @default_paging_options
        | key: %{
            address_hash: parse_address_hash(address_hash_string),
            blocks_validated: blocks_validated,
            state: if(state in PagingHelper.allowed_stability_validators_states(), do: state)
          }
      }
    ]
  end

  # Clause for `Explorer.Chain.Blackfort.Validator`,
  #  returned by `BlockScoutWeb.API.V2.ValidatorController.blackfort_validators_list/2` (`/api/v2/validators/blackfort`)
  defp do_paging_options(%{
         "address_hash" => address_hash_string
       }) do
    [
      paging_options: %{
        @default_paging_options
        | key: %{
            address_hash: parse_address_hash(address_hash_string)
          }
      }
    ]
  end

  defp do_paging_options(_params), do: [paging_options: @default_paging_options]

  # The cursor is converted to an integer because OP withdrawal nonces are
  # uint256 (up to 78 digits), while a string would be cast to `Decimal` by
  # Ecto and rejected beyond the 34 digits `Decimal.parse/1` accepts by default.
  @spec nonce_paging_options(term()) :: [paging_options: PagingOptions.t()]
  defp nonce_paging_options(nonce) when is_integer(nonce),
    do: [paging_options: %{@default_paging_options | key: {nonce}}]

  defp nonce_paging_options(nonce) when is_binary(nonce) do
    case Integer.parse(nonce) do
      {nonce, ""} -> [paging_options: %{@default_paging_options | key: {nonce}}]
      _ -> [paging_options: @default_paging_options]
    end
  end

  defp nonce_paging_options(_nonce), do: [paging_options: @default_paging_options]

  def hot_smart_contracts_paging_options(%{
        transactions_count: transactions_count,
        total_gas_used: total_gas_used,
        contract_address_hash: contract_address_hash
      }) do
    [
      paging_options: %{
        @default_paging_options
        | key: %{
            transactions_count: transactions_count,
            total_gas_used: total_gas_used,
            contract_address_hash: contract_address_hash,
            to_address_hash: contract_address_hash
          }
      }
    ]
  end

  def hot_smart_contracts_paging_options(_params), do: [paging_options: @default_paging_options]

  def put_key_value_to_paging_options([paging_options: paging_options], key, value) do
    [paging_options: Map.put(paging_options, key, value)]
  end

  def update_page_parameters(new_page_number, new_page_size, %PagingOptions{} = options) do
    %PagingOptions{options | page_number: new_page_number, page_size: new_page_size}
  end

  @spec param_to_block_number(binary(), boolean()) :: {:ok, integer()} | {:error, :invalid} | {:error, :not_found}
  def param_to_block_number(_number, validate_max_block_number? \\ true)

  def param_to_block_number(formatted_number, validate_max_block_number?) when is_binary(formatted_number) do
    case Integer.parse(formatted_number) do
      {number, ""} ->
        validate_block_number(number, validate_max_block_number?)

      _ ->
        {:error, :invalid}
    end
  end

  @spec param_to_block_number(integer(), boolean()) :: {:ok, integer()} | {:error, :invalid} | {:error, :not_found}
  def param_to_block_number(number, validate_max_block_number?) when is_integer(number),
    do: validate_block_number(number, validate_max_block_number?)

  defp validate_block_number(number, validate_max_block_number?) when is_integer(number) and number >= 0 do
    if not validate_max_block_number? or number <= BlockNumber.get_max() do
      {:ok, number}
    else
      {:error, :not_found}
    end
  end

  defp validate_block_number(_, _), do: {:error, :invalid}

  @doc """
  Converts a timestamp string to a `DateTime.t()` struct for block timestamp
  queries.

  ## Parameters
  - `timestamp_string`: A string containing a Unix timestamp in seconds

  ## Returns
  - `{:ok, DateTime.t()}` if the timestamp is valid and can be converted
  - `{:error, :invalid_timestamp}` if the timestamp is invalid or out of range
  """
  @spec param_to_block_timestamp(String.t()) :: {:ok, DateTime.t()} | {:error, :invalid_timestamp}
  def param_to_block_timestamp(timestamp_string) when is_binary(timestamp_string) do
    with {timestamp_int, ""} <- Integer.parse(timestamp_string),
         {:ok, timestamp} <- DateTime.from_unix(timestamp_int, :second) do
      {:ok, timestamp}
    else
      _ -> {:error, :invalid_timestamp}
    end
  end

  def param_to_block_closest(closest) when is_binary(closest) do
    case closest do
      "before" -> {:ok, :before}
      "after" -> {:ok, :after}
      _ -> {:error, :invalid_closest}
    end
  end

  @doc """
    Splits a list fetched with n+1 strategy by the actual page size from paging_options,
    and generates next_page_params if there are more items.

    Returns `{items, next_page_params | nil}`.

    ## Options
      * `:paging_function` - custom function to extract paging params from the last item.
        Defaults to `&paging_params/1`.
  """
  @spec paginate_list(list(), map(), PagingOptions.t(), keyword()) :: {list(), map() | nil}
  def paginate_list(list_plus_one, params, paging_options, opts \\ [])

  def paginate_list([], _params, _paging_options, _opts), do: {[], nil}

  def paginate_list(list_plus_one, params, %PagingOptions{page_size: page_size}, opts) do
    actual_page_size = page_size - 1
    {items, next_page} = Enum.split(list_plus_one, actual_page_size)

    next_page_params =
      case next_page do
        [] ->
          nil

        _ ->
          paging_function = Keyword.get(opts, :paging_function, &paging_params/1)
          paging_params = paging_function.(List.last(items))
          string_keys = map_to_string_keys(paging_params)

          params
          |> delete_parameters_from_next_page_params()
          |> Map.drop(string_keys)
          |> Map.merge(paging_params)
      end

    {items, next_page_params}
  end

  @typedoc """
  Internal transactions fetched from the DB, and partly from the node (see
  `t:Indexer.Fetcher.OnDemand.InternalTransaction.scan_result/1`):
  - `{:incomplete, internal_transactions, next_block_number}` when the node is not queried for the blocks from
    `next_block_number` on (in the scan direction) within the request: the next request goes on with that block;
  - `{:error, {:internal_transactions_trace_failed, block_number}}` when the block fails to be traced, and nothing is
    found before it, so going on with the next request would repeat the same request.
  """
  @type node_scan_result(item) ::
          {:ok, [item]}
          | {:incomplete, [item], next_block_number :: non_neg_integer()}
          | {:error, {:internal_transactions_trace_failed, block_number :: non_neg_integer()}}

  @doc """
  Returns the message of a `{:error, {:internal_transactions_trace_failed, block_number}}` error, e.g. of
  `t:node_scan_result/1`.
  """
  @spec internal_transactions_trace_failed_message(non_neg_integer()) :: String.t()
  def internal_transactions_trace_failed_message(block_number),
    do: "Failed to fetch internal transactions of block #{block_number} from the node"

  @doc """
  Returns the next page params of internal transactions (the latest ones or an address's) going on with the given
  block: the page ended before it, e.g. when the node was not queried for the internal transactions of that block
  and the older ones within the request. The next page takes the internal transactions older than the first one of
  the block after it.
  """
  @spec internal_transactions_next_page_params_from_block(map(), non_neg_integer()) :: map()
  def internal_transactions_next_page_params_from_block(params, block_number) do
    paging_params = %{block_number: block_number + 1, transaction_index: 0, index: 0}

    params
    |> delete_parameters_from_next_page_params()
    |> Map.drop(map_to_string_keys(paging_params))
    |> Map.merge(paging_params)
  end

  defp decimal_parse(input_string) do
    case parse_decimal(input_string) do
      {decimal, ""} -> decimal
      _ -> nil
    end
  end

  # Converts a string cursor to `Decimal` before it reaches an Ecto query.
  # Left as a string, it would be cast by Ecto with the default limit of 34
  # significant digits, which token balances and token ids can exceed.
  # Anything that is not a valid number is passed through unchanged.
  @spec cursor_to_decimal(term()) :: term()
  defp cursor_to_decimal(value) when is_binary(value) do
    case parse_decimal(value) do
      {decimal, ""} -> decimal
      _ -> value
    end
  end

  defp cursor_to_decimal(value), do: value

  defp address_from_param(param) do
    case string_to_address_hash(param) do
      {:ok, hash} ->
        {:ok, %Address{hash: hash}}

      :error ->
        {:error, :not_found}
    end
  end

  defp search_ens_domain(search_query) do
    case Search.search_ens_name_in_bens(search_query) do
      nil ->
        {:error, :not_found}

      {result, _address_hash} ->
        {:ok, result}
    end
  end

  defp parse_address_hash(address_hash_string) do
    case Hash.Address.cast(address_hash_string) do
      {:ok, address_hash} -> address_hash
      _ -> nil
    end
  end

  if @chain_type == :bera do
    alias Explorer.Chain.Withdrawal

    # On Bera chain type the withdrawal index is not unique, so withdrawals are
    # paginated by the block number and the index.
    def paging_params(%Withdrawal{block_number: block_number, index: index}) do
      %{block_number: block_number, index: index}
    end
  end

  def paging_params(%Address{
        hash: hash,
        fetched_coin_balance: fetched_coin_balance,
        transactions_count: transactions_count
      }) do
    %{
      hash: hash,
      fetched_coin_balance: fetched_coin_balance && Wei.to(fetched_coin_balance, :wei),
      transactions_count: transactions_count
    }
  end

  def paging_params(%Token{
        contract_address_hash: contract_address_hash,
        circulating_market_cap: circulating_market_cap,
        holder_count: holders_count,
        name: token_name,
        fiat_value: fiat_value
      }) do
    %{
      market_cap: circulating_market_cap,
      holders_count: holders_count,
      contract_address_hash: contract_address_hash,
      name: token_name,
      is_name_null: is_nil(token_name),
      fiat_value: fiat_value
    }
  end

  def paging_params({%Token{} = token, _}) do
    paging_params(token)
  end

  def paging_params(%TagAddress{id: id}) do
    %{"id" => id}
  end

  def paging_params(%TagTransaction{id: id}) do
    %{"id" => id}
  end

  def paging_params(%WatchlistAddress{id: id}) do
    %{"id" => id}
  end

  def paging_params([%Token{} = token, _]) do
    paging_params(token)
  end

  def paging_params({%Reward{block: %{number: number}}, _}) do
    %{"block_number" => number, "index" => 0}
  end

  def paging_params(%Block{number: number}) do
    %{block_number: number}
  end

  def paging_params(%InternalTransaction{
        index: index,
        transaction_index: transaction_index,
        block_number: block_number
      }) do
    %{block_number: block_number, transaction_index: transaction_index, index: index}
  end

  def paging_params(%Log{index: index, block_number: block_number}) do
    %{block_number: block_number, index: index}
  end

  def paging_params(%Transaction{block_number: nil, inserted_at: inserted_at, hash: hash}) do
    %{inserted_at: DateTime.to_iso8601(inserted_at), hash: hash}
  end

  def paging_params(%Transaction{block_number: block_number, index: index}) do
    %{block_number: block_number, index: index}
  end

  def paging_params(%TokenTransfer{block_number: block_number, log_index: index}) do
    %{block_number: block_number, index: index}
  end

  def paging_params(%Address.Token{name: name, type: type, inserted_at: inserted_at}) do
    inserted_at_datetime = DateTime.to_iso8601(inserted_at)

    %{"token_name" => name, "token_type" => type, "token_inserted_at" => inserted_at_datetime}
  end

  def paging_params(%CurrentTokenBalance{address_hash: address_hash, value: value}) when is_nil(value) do
    %{address_hash: to_string(address_hash), value: nil}
  end

  def paging_params(%CurrentTokenBalance{address_hash: address_hash, value: value}) do
    %{address_hash: to_string(address_hash), value: to_string(Decimal.to_integer(value))}
  end

  def paging_params(%CoinBalance{block_number: block_number}) do
    %{block_number: block_number}
  end

  def paging_params(%SmartContract{address: %NotLoaded{}} = smart_contract) do
    %{smart_contract_id: smart_contract.id}
  end

  def paging_params(%OptimismFrameSequence{id: id}) do
    %{id: id}
  end

  def paging_params(%OptimismOutputRoot{l2_output_index: index}) do
    %{index: index}
  end

  def paging_params(%SmartContract{} = smart_contract) do
    %{
      smart_contract_id: smart_contract.id,
      transactions_count: smart_contract.address.transactions_count,
      coin_balance:
        smart_contract.address.fetched_coin_balance && Wei.to(smart_contract.address.fetched_coin_balance, :wei)
    }
  end

  def paging_params(%ScrollBatch{number: number}) do
    %{number: number}
  end

  def paging_params(%ScrollBridge{index: id}) do
    %{id: id}
  end

  def paging_params(%Instance{token_id: token_id}) do
    %{"unique_token" => Decimal.to_integer(token_id)}
  end

  def paging_params(%{index: index}) do
    %{index: index}
  end

  # clause for zkEVM batches pagination
  def paging_params(%{number: number}) do
    %{"number" => number}
  end

  # Shibarium Deposits — must precede the Optimism Deposits clause since the
  # Shibarium reader map also contains :l1_block_number and :l2_transaction_hash;
  # :user is present only in the Shibarium-shaped map.
  def paging_params(%{l1_block_number: block_number, user: _}) do
    %{block_number: block_number}
  end

  # Shibarium Withdrawals — kept next to deposits for symmetry; :user is the discriminator.
  def paging_params(%{l2_block_number: block_number, user: _}) do
    %{block_number: block_number}
  end

  # clause for Optimism Deposits
  def paging_params(%{l1_block_number: l1_block_number, l2_transaction_hash: l2_transaction_hash}) do
    %{l1_block_number: l1_block_number, transaction_hash: l2_transaction_hash}
  end

  # clause for Optimism Withdrawals
  def paging_params(%{msg_nonce: nonce}) do
    %{nonce: nonce}
  end

  @spec paging_params_with_fiat_value(CurrentTokenBalance.t()) :: %{
          required(atom()) => Decimal.t() | non_neg_integer() | nil
        }
  def paging_params_with_fiat_value(%CurrentTokenBalance{id: id, value: value} = ctb) do
    %{fiat_value: ctb.fiat_value, value: value, id: id}
  end

  defp block_or_transaction_or_operation_or_blob_from_param(param) do
    with {:ok, hash} <- string_to_full_hash(param),
         {:error, :not_found} <- hash_to_transaction(hash),
         {:error, :not_found} <- hash_to_block(hash),
         {:error, :not_found} <- hash_to_user_operation(hash),
         {:error, :not_found} <- hash_to_blob(hash) do
      {:error, :not_found}
    else
      :error -> {:error, :not_found}
      res -> res
    end
  end

  defp hash_to_user_operation(hash) do
    if UserOperation.enabled?() do
      UserOperation.hash_to_user_operation(hash)
    else
      {:error, :not_found}
    end
  end

  defp hash_to_blob(hash) do
    if Application.get_env(:explorer, :chain_type) == :ethereum do
      BeaconReader.blob(hash, false)
    else
      {:error, :not_found}
    end
  end

  def unique_tokens_paging_options(%{"unique_token" => token_id}),
    do: unique_tokens_paging_options_by_token_id(token_id)

  def unique_tokens_paging_options(%{unique_token: token_id}),
    do: unique_tokens_paging_options_by_token_id(token_id)

  def unique_tokens_paging_options(_params), do: [paging_options: default_paging_options()]

  # The cursor is converted to an integer because token ids go up to uint256
  # (78 digits), while a string would be cast to `Decimal` by Ecto and rejected
  # beyond the 34 digits `Decimal.parse/1` accepts by default.
  @spec unique_tokens_paging_options_by_token_id(term()) :: [paging_options: PagingOptions.t()]
  defp unique_tokens_paging_options_by_token_id(token_id) when is_integer(token_id),
    do: [paging_options: %{default_paging_options() | key: {token_id}}]

  defp unique_tokens_paging_options_by_token_id(token_id) when is_binary(token_id) do
    case Integer.parse(token_id) do
      {token_id, ""} -> [paging_options: %{default_paging_options() | key: {token_id}}]
      _ -> [paging_options: default_paging_options()]
    end
  end

  defp unique_tokens_paging_options_by_token_id(_token_id), do: [paging_options: default_paging_options()]

  def unique_tokens_next_page([], _list, _params), do: nil

  def unique_tokens_next_page(_, list, params) do
    params
    |> Map.merge(paging_params(List.last(list)))
    |> delete_parameters_from_next_page_params()
  end

  @batch_transfer_fields_to_delete_from_next_page_params [
    "batch_log_index",
    "batch_block_hash",
    "batch_transaction_hash",
    "index_in_batch",
    :batch_log_index,
    :batch_block_hash,
    :batch_transaction_hash,
    :index_in_batch
  ]

  @spec token_transfers_next_page_params(list(), map(), PagingOptions.t()) :: {list(), map() | nil}
  def token_transfers_next_page_params(list_plus_one, params, %PagingOptions{page_size: page_size}) do
    actual_page_size = page_size - 1
    {items, next_page} = Enum.split(list_plus_one, actual_page_size)

    next_page_params =
      case next_page do
        [] ->
          nil

        _ ->
          next_token_transfer = List.first(next_page)
          current_token_transfer = List.last(items)

          if next_token_transfer.log_index == current_token_transfer.log_index and
               next_token_transfer.block_hash == current_token_transfer.block_hash and
               next_token_transfer.transaction_hash == current_token_transfer.transaction_hash do
            new_params =
              items
              |> last_token_transfer_before_current(current_token_transfer)
              |> (&if(is_nil(&1), do: %{}, else: paging_params(&1))).()

            string_keys = map_to_string_keys(new_params)

            params
            |> delete_parameters_from_next_page_params()
            |> Map.drop(@batch_transfer_fields_to_delete_from_next_page_params ++ string_keys)
            |> Map.merge(new_params)
            |> Map.merge(%{
              batch_log_index: current_token_transfer.log_index,
              batch_block_hash: current_token_transfer.block_hash,
              batch_transaction_hash: current_token_transfer.transaction_hash,
              index_in_batch: current_token_transfer.index_in_batch
            })
          else
            new_params = paging_params(List.last(items))
            string_keys = map_to_string_keys(new_params)

            params
            |> delete_parameters_from_next_page_params()
            |> Map.drop(@batch_transfer_fields_to_delete_from_next_page_params ++ string_keys)
            |> Map.merge(new_params)
          end
      end

    {items, next_page_params}
  end

  defp last_token_transfer_before_current(list, current_token_transfer) do
    Enum.reduce_while(list, nil, fn tt, acc ->
      if tt.log_index == current_token_transfer.log_index and tt.block_hash == current_token_transfer.block_hash and
           tt.transaction_hash == current_token_transfer.transaction_hash do
        {:halt, acc}
      else
        {:cont, tt}
      end
    end)
  end

  def parse_block_hash_or_number_param("0x" <> _ = param) do
    case string_to_full_hash(param) do
      {:ok, hash} ->
        {:ok, :hash, hash}

      :error ->
        {:error, {:invalid, :hash}}
    end
  end

  def parse_block_hash_or_number_param(number_string)
      when is_binary(number_string) do
    case param_to_block_number(number_string) do
      {:ok, number} ->
        {:ok, :number, number}

      {:error, :invalid} ->
        {:error, {:invalid, :number}}

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  def parse_block_hash_or_number_param(number)
      when is_integer(number) do
    case param_to_block_number(number) do
      {:ok, number} -> {:ok, :number, number}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  @doc """
  Determines the scam token toggle value and adds it to the params keyword list.

  The function checks for the scam token toggle in the following order:
  1. Looks for the `"show-scam-tokens"` request header
  2. Falls back to the `"show_scam_tokens"` cookie if the header is not present
  3. Parses the retrieved value as a boolean (defaults to `false` if the value
     is neither `"true"`, `"false"`, `true`, nor `false`)

  ## Parameters
  - `params`: Initial params keyword list to append scam token toggle info.
  - `conn`: The connection struct.

  ## Returns
  The provided params keyword list with the added `show_scam_tokens?` field
  set to a boolean value.
  """
  @spec fetch_scam_token_toggle(Keyword.t(), Plug.Conn.t()) :: Keyword.t()
  def fetch_scam_token_toggle(params, conn) do
    Keyword.put(
      params,
      :show_scam_tokens?,
      conn
      |> Conn.get_req_header("show-scam-tokens")
      |> case do
        [show_scam_tokens?] -> show_scam_tokens?
        _ -> conn.cookies["show_scam_tokens"]
      end
      |> parse_boolean()
    )
  end

  @doc """
    Fetches latest internal transactions, routing to either the database or on-demand RPC source.

    When internal transactions are present in the database (for recent blocks
    within the storage period), they are fetched from the DB. For older blocks
    where zero-value internal transactions have been deleted, the function
    falls back to fetching on-demand from the JSON-RPC node. When the internal
    transactions storage is disabled, they are always fetched on-demand.

    ## Parameters
    - `options`: Keyword list with optional keys:
      - `:paging_options` - pagination options including page_size and key
      - `:transaction_hash` - filter by specific transaction option

    ## Returns
    - `t:node_scan_result/1` with InternalTransaction structs, see
      `Indexer.Fetcher.OnDemand.InternalTransaction.fetch_latest/1` on the internal transactions fetched from the node
  """
  @spec fetch_internal_transactions(Keyword.t()) :: node_scan_result(InternalTransaction.t())
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def fetch_internal_transactions(options) do
    paging_options = Keyword.get(options, :paging_options, @default_paging_options)
    transaction_hash = Keyword.get(options, :transaction_hash)
    include_zero_value? = Keyword.get(options, :include_zero_value, true)

    necessity_by_association = %{block: :optional}

    address_preloads = [
      from_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()],
      to_address: [:scam_badge, :names, :smart_contract, proxy_implementations_association()]
    ]

    options_with_necessity =
      options
      |> Keyword.put_new(:necessity_by_association, necessity_by_association)
      |> Keyword.put_new(:address_preloads, address_preloads)

    cond do
      match?(%PagingOptions{key: {0, 0, 0}}, paging_options) or
          match?(%PagingOptions{key: %{transaction_index: 0, index: 0}}, paging_options) ->
        {:ok, []}

      not is_nil(transaction_hash) ->
        case hash_to_transaction(transaction_hash) do
          {:ok, transaction} ->
            {:ok, transaction_to_internal_transactions(transaction, options_with_necessity)}

          {:error, :not_found} ->
            {:ok, []}
        end

      InternalTransaction.storage_disabled?() ->
        options_with_necessity
        |> InternalTransactionOnDemand.fetch_latest()
        |> settle_node_scan()

      match?(%PagingOptions{key: {_, _, _}}, paging_options) and
        include_zero_value? and
          not InternalTransaction.present_in_db?(elem(paging_options.key, 0)) ->
        options_with_necessity
        |> InternalTransactionOnDemand.fetch_latest()
        |> settle_node_scan()

      Application.get_env(:explorer, DeleteZeroValueInternalTransactions)[:enabled] ->
        from_db = InternalTransaction.fetch(options_with_necessity)

        from_node =
          if InternalTransactionOnDemand.should_fetch?(from_db, paging_options.page_size, include_zero_value?) do
            InternalTransactionOnDemand.fetch_latest(options_with_necessity)
          else
            {:ok, []}
          end

        merge_with_node_scan(from_db, from_node, paging_options.page_size, :desc)

      true ->
        {:ok, InternalTransaction.fetch(options_with_necessity)}
    end
  end

  @doc """
    Fetches internal transactions for the given transaction, routing to either the database or on-demand RPC source.

    When internal transactions are present in the database (for recent blocks
    within the storage period), they are fetched from the DB. For older blocks
    where zero-value internal transactions have been deleted, or when the internal
    transactions storage is disabled, the function falls back to fetching on-demand
    from the JSON-RPC node.

    ## Parameters
    - `transaction`: The transaction struct to fetch internal transactions for
    - `options`: Keyword list with optional keys:
      - `:necessity_by_association` - associations to preload as required or optional
      - `:paging_options` - pagination options including page_size and key
      - `:include_zero_value` - whether to include zero-value calls (default: true)

    ## Returns
    - List of InternalTransaction structs for the given transaction
  """
  @spec transaction_to_internal_transactions(Transaction.t(), Keyword.t()) :: [InternalTransaction.t()]
  def transaction_to_internal_transactions(transaction, options \\ []) do
    include_zero_value? = Keyword.get(options, :include_zero_value, true)

    if InternalTransaction.present_in_db?(transaction.block_number, include_zero_value?) do
      InternalTransaction.transaction_to_internal_transactions(transaction.hash, options)
    else
      InternalTransactionOnDemand.fetch_by_transaction(transaction, options)
    end
  end

  @doc """
    Fetches internal transactions for the given block, routing to either the database or on-demand RPC source.

    When internal transactions are present in the database (for recent blocks
    within the storage period), they are fetched from the DB. For older blocks
    where zero-value internal transactions have been deleted, or when the internal
    transactions storage is disabled, the function falls back to fetching on-demand
    from the JSON-RPC node.

    ## Parameters
    - `block`: The block struct to fetch internal transactions for
    - `options`: Keyword list with optional keys:
      - `:necessity_by_association` - associations to preload as required or optional
      - `:address_preloads` - addresses to preload with nested associations
      - `:paging_options` - pagination options including page_size and key
      - `:type` - filter by transaction type
      - `:call_type` - filter by call type
      - `:include_zero_value` - whether to include zero-value calls (default: true)

    ## Returns
    - List of InternalTransaction structs for the given block
  """
  @spec block_to_internal_transactions(Block.t(), Keyword.t()) :: [InternalTransaction.t()]
  def block_to_internal_transactions(block, options \\ []) do
    include_zero_value? = Keyword.get(options, :include_zero_value, true)

    if InternalTransaction.present_in_db?(block.number, include_zero_value?) do
      InternalTransaction.block_to_internal_transactions(block.number, options)
    else
      InternalTransactionOnDemand.fetch_by_block(block, options)
    end
  end

  @doc """
    Fetches internal transactions for the given address by combining DB and on-demand sources.

    It first loads DB-backed internal transactions for the requested page, then
    fetches additional items on-demand via JSON-RPC if needed. The merged list is
    deduplicated, sorted in descending order, and trimmed to the requested page size.

    ## Parameters
    - `address_hash`: The address hash to fetch internal transactions for
    - `options`: Keyword list with optional keys:
      - `:paging_options` - pagination options including page_size and key
      - `:necessity_by_association` - associations to preload as required or optional
      - `:address_preloads` - addresses to preload with nested associations
      - `:include_zero_value` - whether to include zero-value calls (default: true)

    ## Returns
    - `t:node_scan_result/1` with InternalTransaction structs for the given address, see
      `Indexer.Fetcher.OnDemand.InternalTransaction.fetch_by_address/2` on the internal transactions fetched from the
      node
  """
  @spec address_to_internal_transactions(Hash.Address.t(), Keyword.t()) ::
          node_scan_result(InternalTransaction.t())
  def address_to_internal_transactions(address_hash, options \\ []) do
    paging_options = Keyword.get(options, :paging_options, default_paging_options())

    case paging_options do
      %PagingOptions{key: {0, 0, 0}} ->
        {:ok, []}

      _ ->
        include_zero_value? = Keyword.get(options, :include_zero_value, true)

        from_db = InternalTransaction.fetch_from_db_by_address(address_hash, options)

        from_node =
          if InternalTransactionOnDemand.should_fetch?(from_db, paging_options.page_size, include_zero_value?) do
            InternalTransactionOnDemand.fetch_by_address(address_hash, options)
          else
            {:ok, []}
          end

        merge_with_node_scan(from_db, from_node, paging_options.page_size, :desc)
    end
  end

  @doc """
    Works similar to `Explorer.Etherscan.list_internal_transactions/2`
    but using DB or on-demand RPC based on internal transactions presence in DB.

    When internal transactions are present in the database (for recent blocks
    within the storage period), they are fetched from the DB. For older blocks
    where zero-value internal transactions have been deleted, or when the internal
    transactions storage is disabled, the function falls back to fetching on-demand
    from the JSON-RPC node.

    ## Parameters
    - `transaction_or_address_hash_param_or_no_param`: Transaction or address hash or `:all` as a source to fetching internal transactions
    - `options`: Map of options

    ## Returns
    - `t:node_scan_result/1` with InternalTransaction fields maps for the given param, see
      `Indexer.Fetcher.OnDemand.InternalTransaction.etherscan_fetch_by_address/2` and
      `Indexer.Fetcher.OnDemand.InternalTransaction.etherscan_fetch_latest/1` on the internal transactions fetched
      from the node
    - `{:error, :startblock_required}` for `:all` in ascending order without `startblock` when the node is traced for
      the internal transactions (their storage is disabled, or the deleted zero-value calls are requested): it would be
      traced from the genesis block
  """
  @spec list_internal_transactions(Hash.Full.t() | Hash.Address.t() | :all, map()) ::
          node_scan_result(map()) | {:error, :startblock_required}
  def list_internal_transactions(%Hash{byte_count: unquote(Hash.Full.byte_count())} = transaction_hash, raw_options) do
    options = Map.merge(Etherscan.default_options(), raw_options)

    case hash_to_transaction(transaction_hash) do
      {:ok, transaction} ->
        if InternalTransaction.present_in_db?(transaction.block_number, options.include_zero_value) do
          {:ok, Etherscan.list_internal_transactions(transaction.hash, options)}
        else
          {:ok, InternalTransactionOnDemand.etherscan_fetch_by_transaction(transaction, options)}
        end

      {:error, :not_found} ->
        {:ok, []}
    end
  end

  def list_internal_transactions(%Hash{byte_count: unquote(Hash.Address.byte_count())} = address_hash, raw_options) do
    options = Map.merge(Etherscan.default_options(), raw_options)

    from_db = Etherscan.list_internal_transactions(address_hash, options)

    if InternalTransactionOnDemand.should_fetch?(from_db, options.page_size, options.include_zero_value) do
      merge_address_internal_transactions_page(address_hash, from_db, options)
    else
      {:ok, from_db}
    end
  end

  def list_internal_transactions(:all, raw_options) do
    options = Map.merge(Etherscan.default_options(), raw_options)

    cond do
      InternalTransaction.storage_disabled?() ->
        node_all_internal_transactions_page(options)

      not options.include_zero_value ->
        {:ok, Etherscan.list_internal_transactions(:all, options)}

      not is_nil(options[:endblock]) and not InternalTransaction.present_in_db?(options[:endblock]) ->
        node_all_internal_transactions_page(options)

      Application.get_env(:explorer, DeleteZeroValueInternalTransactions)[:enabled] ->
        from_db = Etherscan.list_internal_transactions(:all, options)

        if InternalTransactionOnDemand.should_fetch?(from_db, options.page_size) do
          merge_all_internal_transactions_page(from_db, options)
        else
          {:ok, from_db}
        end

      true ->
        {:ok, Etherscan.list_internal_transactions(:all, options)}
    end
  end

  # In the ascending order, the node is scanned from `startblock`: without it, the scan would start at the genesis block,
  # and the whole chain would be traced request by request
  defp merge_all_internal_transactions_page(_page_from_db, %{order_by_direction: :asc, startblock: nil}),
    do: {:error, :startblock_required}

  # The node scan can stop before the requested page (see `merge_with_node_scan/4`), so the page is cut out
  # of the merged items like in `merge_address_internal_transactions_page/3`
  defp merge_all_internal_transactions_page(page_from_db, %{page_number: page_number, page_size: page_size} = options) do
    leading_options = %{options | page_number: 1, page_size: page_number * page_size}

    leading_from_db =
      if page_number == 1,
        do: page_from_db,
        else: Etherscan.list_internal_transactions(:all, leading_options)

    leading_from_db
    |> merge_with_node_scan(
      InternalTransactionOnDemand.etherscan_fetch_latest(leading_options),
      leading_options.page_size,
      options.order_by_direction
    )
    |> map_scan_items(&Enum.drop(&1, (page_number - 1) * page_size))
  end

  # The internal transactions are fetched from the node only, see `merge_all_internal_transactions_page/2` on the
  # ascending order without `startblock`
  defp node_all_internal_transactions_page(%{order_by_direction: :asc, startblock: nil}),
    do: {:error, :startblock_required}

  # The page is cut out of the leading items like in `merge_all_internal_transactions_page/2`: the scan result is
  # settled on all of them
  defp node_all_internal_transactions_page(%{page_number: page_number, page_size: page_size} = options) do
    %{options | page_number: 1, page_size: page_number * page_size}
    |> InternalTransactionOnDemand.etherscan_fetch_latest()
    |> settle_node_scan()
    |> map_scan_items(&Enum.drop(&1, (page_number - 1) * page_size))
  end

  # Merges the DB items with the ones of a node scan. When the scan stopped before `next_block_number`, the
  # internal transactions of that block and the following ones (in the scan order) that are not in the DB (not
  # stored, or deleted zero-value calls) are not fetched yet, so their DB items are left for the next request, and
  # the result stays incomplete unless it fills the page.
  defp merge_with_node_scan(from_db, {:ok, from_node}, limit, sort_direction),
    do: {:ok, merge_internal_transactions(from_db, from_node, limit, sort_direction)}

  defp merge_with_node_scan(from_db, {status, from_node, next_block_number}, limit, sort_direction)
       when status in [:incomplete, :failed] do
    merged =
      from_db
      |> Enum.filter(&scanned_block_number?(&1.block_number, next_block_number, sort_direction))
      |> merge_internal_transactions(from_node, limit, sort_direction)

    if Enum.count(merged) >= limit, do: {:ok, merged}, else: settle_node_scan({status, merged, next_block_number})
  end

  # A scan stopped at a block that fails to be traced goes on with that block in the next request. When nothing is
  # found before it, the next request would be the same as this one, so the failure is reported instead.
  defp settle_node_scan({:failed, [], failed_block_number}),
    do: {:error, {:internal_transactions_trace_failed, failed_block_number}}

  defp settle_node_scan({:failed, items, failed_block_number}), do: {:incomplete, items, failed_block_number}
  defp settle_node_scan(result), do: result

  defp map_scan_items({:error, _} = error, _fun), do: error
  defp map_scan_items(result, fun), do: InternalTransactionOnDemand.map_scan_result(result, fun)

  defp scanned_block_number?(block_number, next_block_number, :asc), do: block_number < next_block_number
  defp scanned_block_number?(block_number, next_block_number, _desc), do: block_number > next_block_number

  # The DB and the node have different items, so their pages don't match: both are read from the first item up to the
  # end of the requested page, and the page is cut out of their merged items
  defp merge_address_internal_transactions_page(
         address_hash,
         page_from_db,
         %{page_number: page_number, page_size: page_size} = options
       ) do
    leading_options = %{options | page_number: 1, page_size: page_number * page_size}

    leading_from_db =
      if page_number == 1,
        do: page_from_db,
        else: Etherscan.list_internal_transactions(address_hash, leading_options)

    leading_from_db
    |> merge_with_node_scan(
      InternalTransactionOnDemand.etherscan_fetch_by_address(address_hash, leading_options),
      leading_options.page_size,
      options.order_by_direction
    )
    |> map_scan_items(&Enum.drop(&1, (page_number - 1) * page_size))
  end

  defp merge_internal_transactions(first_list, second_list, limit, sort_direction) do
    sort_func =
      case sort_direction do
        :asc -> &<=/2
        _ -> &>=/2
      end

    first_list
    |> Enum.concat(second_list)
    |> Enum.uniq_by(&{&1.block_number, &1.transaction_index, &1.index})
    |> Enum.sort_by(&{&1.block_number, &1.transaction_index, &1.index}, sort_func)
    |> Enum.take(limit)
  end

  @doc """
  Overrides page size in paging options based on `items_count` parameter.
  """
  @spec maybe_override_page_size(keyword(), map()) :: keyword()
  def maybe_override_page_size(paging_options_keyword, params) do
    case parse_items_count(params[:items_count] || params["items_count"]) do
      count when is_integer(count) and count > 0 ->
        clamped = min(count, Explorer.PagingOptions.max_page_size())

        Keyword.update(paging_options_keyword, :paging_options, @default_paging_options, fn paging_options ->
          %{paging_options | page_size: clamped + 1}
        end)

      _ ->
        paging_options_keyword
    end
  end

  defp parse_items_count(count) when is_integer(count), do: count

  defp parse_items_count(count) when is_binary(count) do
    case Integer.parse(count) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp parse_items_count(_), do: nil

  defp map_to_string_keys(map) do
    map
    |> Map.keys()
    |> Enum.map(fn
      key when is_atom(key) -> Atom.to_string(key)
      key -> key
    end)
  end
end
