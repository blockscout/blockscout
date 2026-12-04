# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.CoinBalance.Helper do
  @moduledoc """
  Common functions for `Indexer.Fetcher.CoinBalance.Catchup` and `Indexer.Fetcher.CoinBalance.Realtime` modules
  """

  import EthereumJSONRPC, only: [integer_to_quantity: 1, quantity_to_integer: 1]

  require Logger

  alias EthereumJSONRPC.{Blocks, FetchedBalances, Utility.RangesHelper}
  alias Explorer.Chain
  alias Explorer.Chain.Cache.{Accounts, BlockNumber}
  alias Explorer.Chain.Hash
  alias Indexer.BufferedTask

  @doc false
  # credo:disable-for-next-line Credo.Check.Design.DuplicatedCode
  def child_spec([init_options, gen_server_options], defaults, module) do
    {state, mergeable_init_options} = Keyword.pop(init_options, :json_rpc_named_arguments)

    if !state do
      raise ArgumentError,
            ":json_rpc_named_arguments must be provided to '#{module}.child_spec' " <>
              "to allow for json_rpc calls when running."
    end

    merged_init_options =
      defaults
      |> Keyword.merge(mergeable_init_options)
      |> Keyword.put(:state, state)

    Supervisor.child_spec({BufferedTask, [{module, merged_init_options}, gen_server_options]}, id: module)
  end

  def run(entries, json_rpc_named_arguments, fetcher_type) do
    # the same address may be used more than once in the same block, but we only want one `Balance` for a given
    # `{address, block}`, so take unique params only
    unique_entries = Enum.uniq(entries)

    unique_filtered_entries =
      case fetcher_type do
        :realtime ->
          unique_entries

        _ ->
          Enum.filter(unique_entries, fn {_hash, block_number} ->
            RangesHelper.traceable_block_number?(block_number)
          end)
      end

    unique_entry_count = Enum.count(unique_filtered_entries)
    Logger.metadata(count: unique_entry_count)

    Logger.debug(fn -> "fetching" end)

    unique_filtered_entries
    |> Enum.map(&entry_to_params/1)
    |> EthereumJSONRPC.fetch_balances(json_rpc_named_arguments, BlockNumber.get_max())
    |> case do
      {:ok, fetched_balances} ->
        run_fetched_balances(fetched_balances, fetcher_type)

      {:error, reason} ->
        Logger.error(
          fn ->
            ["failed to fetch: ", inspect(reason)]
          end,
          error_count: unique_entry_count
        )

        {:retry, unique_filtered_entries}
    end
  end

  def entry(%{address_hash: %Hash{bytes: address_hash_bytes}, block_number: block_number}) do
    {address_hash_bytes, block_number}
  end

  defp entry_to_params({address_hash_bytes, block_number}) when is_integer(block_number) do
    {:ok, address_hash} = Hash.Address.cast(address_hash_bytes)
    %{block_quantity: integer_to_quantity(block_number), hash_data: to_string(address_hash)}
  end

  # We want to record all historical balances for an address, but have the address itself have balance from the
  # `Balance` with the greatest block_number for that address.
  def balances_params_to_address_params(balances_params) do
    balances_params
    |> Enum.group_by(fn %{address_hash: address_hash} -> address_hash end)
    |> Map.values()
    |> Stream.map(&Enum.max_by(&1, fn %{block_number: block_number} -> block_number end))
    |> Enum.map(fn %{address_hash: address_hash, block_number: block_number, value: value} ->
      %{hash: address_hash, fetched_coin_balance_block_number: block_number, fetched_coin_balance: value}
    end)
  end

  @doc """
  Imports fetched coin balances along with the daily balances and the current
  balances of the addresses.

  The daily balance is imported only for the balances whose block timestamp
  could be fetched; the other balances are still imported, just without the
  daily row.

  ## Parameters
  - `params_list`: fetched balances, `t:EthereumJSONRPC.FetchedBalance.params/0`.
  - `broadcast_type`: broadcast type passed to `Explorer.Chain.import/1`.

  ## Returns
  - The result of `Explorer.Chain.import/1`.
  """
  @spec import_fetched_balances([map()], atom() | false) ::
          {:ok, map()} | {:error, any()} | {:error, any(), any(), map()}
  def import_fetched_balances(params_list, broadcast_type \\ false) do
    # taken before the block timestamps are looked up, which can take a while
    value_fetched_at = DateTime.utc_now()
    json_rpc_named_arguments = Application.get_env(:explorer, :json_rpc_named_arguments)
    block_timestamp_map = block_timestamp_map(params_list, json_rpc_named_arguments)

    params_list
    |> balances_import_options(broadcast_type, block_timestamp_map, value_fetched_at)
    |> Chain.import()
  end

  @doc """
  Same as `import_fetched_balances/2`, but does not import the balances
  themselves: only the daily balances and the current balances of the addresses.
  """
  @spec import_fetched_daily_balances([map()], atom() | false) ::
          {:ok, map()} | {:error, any()} | {:error, any(), any(), map()}
  def import_fetched_daily_balances(params_list, broadcast_type \\ false) do
    value_fetched_at = DateTime.utc_now()
    json_rpc_named_arguments = Application.get_env(:explorer, :json_rpc_named_arguments)
    block_timestamp_map = block_timestamp_map(params_list, json_rpc_named_arguments)

    params_list
    |> balances_import_options(broadcast_type, block_timestamp_map, value_fetched_at)
    |> Map.delete(:address_coin_balances)
    |> Chain.import()
  end

  # `value_fetched_at` is the moment the balances were read from the node, taken
  # by the caller before it looks up the block timestamps.
  defp balances_import_options(params_list, broadcast_type, block_timestamp_map, value_fetched_at) do
    importable_balances_params = Enum.map(params_list, &Map.put(&1, :value_fetched_at, value_fetched_at))

    %{
      addresses: %{params: balances_params_to_address_params(importable_balances_params), with: :balance_changeset},
      address_coin_balances: %{params: importable_balances_params},
      address_coin_balances_daily: %{params: balances_daily_params(params_list, block_timestamp_map)},
      broadcast: broadcast_type
    }
  end

  # Imports the fetched balances whose block day is known and retries the rest.
  #
  # A balance whose block timestamp could not be fetched is not imported at all:
  # its daily balance can't be attributed to a day, so the entry is returned for
  # a retry together with the entries which failed on the balance fetch itself.
  defp run_fetched_balances(%FetchedBalances{errors: errors, params_list: params_list}, fetcher_type) do
    value_fetched_at = DateTime.utc_now()
    json_rpc_named_arguments = Application.get_env(:explorer, :json_rpc_named_arguments)
    block_timestamp_map = block_timestamp_map(params_list, json_rpc_named_arguments)

    {importable_params_list, unresolved_params_list} =
      Enum.split_with(params_list, &Map.has_key?(block_timestamp_map, "#{&1.block_number}"))

    import_fetched_balances(importable_params_list, fetcher_type, block_timestamp_map, value_fetched_at)

    retry(errors, unresolved_params_list)
  end

  defp import_fetched_balances([], _broadcast_type, _block_timestamp_map, _value_fetched_at), do: :ok

  defp import_fetched_balances(params_list, broadcast_type, block_timestamp_map, value_fetched_at) do
    with {:ok, imported} <-
           params_list
           |> balances_import_options(broadcast_type, block_timestamp_map, value_fetched_at)
           |> Chain.import() do
      Accounts.drop(imported[:addresses])
    end
  end

  defp retry([], []), do: :ok

  defp retry(errors, unresolved_params_list) when is_list(errors) and is_list(unresolved_params_list) do
    log_fetch_errors(errors)
    log_unresolved_block_timestamps(unresolved_params_list)

    {:retry, fetched_balances_errors_to_entries(errors) ++ Enum.map(unresolved_params_list, &params_to_entry/1)}
  end

  defp log_fetch_errors([]), do: :ok

  defp log_fetch_errors(errors) do
    Logger.error(
      fn ->
        [
          "failed to fetch: ",
          fetched_balance_errors_to_iodata(errors)
        ]
      end,
      error_count: Enum.count(errors)
    )
  end

  defp log_unresolved_block_timestamps([]), do: :ok

  defp log_unresolved_block_timestamps(unresolved_params_list) do
    block_numbers = unresolved_params_list |> Enum.map(& &1.block_number) |> Enum.uniq() |> Enum.sort()

    Logger.error(
      fn -> ["failed to fetch block timestamps for coin balances at blocks: ", inspect(block_numbers)] end,
      error_count: Enum.count(unresolved_params_list)
    )
  end

  defp params_to_entry(%{address_hash: address_hash, block_number: block_number}) do
    {:ok, %Hash{bytes: address_hash_bytes}} = Hash.Address.cast(address_hash)
    {address_hash_bytes, block_number}
  end

  defp fetched_balances_errors_to_entries(errors) when is_list(errors) do
    Enum.map(errors, &fetched_balance_error_to_entry/1)
  end

  defp fetched_balance_error_to_entry(%{data: %{block_quantity: block_quantity, hash_data: hash_data}})
       when is_binary(block_quantity) and is_binary(hash_data) do
    {:ok, %Hash{bytes: address_hash_bytes}} = Hash.Address.cast(hash_data)
    block_number = quantity_to_integer(block_quantity)
    {address_hash_bytes, block_number}
  end

  defp fetched_balance_errors_to_iodata(errors) when is_list(errors) do
    fetched_balance_errors_to_iodata(errors, [])
  end

  defp fetched_balance_errors_to_iodata([], iodata), do: iodata

  defp fetched_balance_errors_to_iodata([error | errors], iodata) do
    fetched_balance_errors_to_iodata(errors, [iodata | fetched_balance_error_to_iodata(error)])
  end

  defp fetched_balance_error_to_iodata(%{
         code: code,
         message: message,
         data: %{block_quantity: block_quantity, hash_data: hash_data}
       })
       when is_integer(code) and is_binary(message) and is_binary(block_quantity) and is_binary(hash_data) do
    [hash_data, "@", block_quantity |> quantity_to_integer() |> to_string(), ": (", to_string(code), ") ", message, ?\n]
  end

  @doc """
  Fetches the days of the blocks referenced by the given balances.

  A block whose timestamp can't be fetched is left out of the map and does not
  affect the other blocks.

  ## Parameters
  - `params_list`: maps with `:block_number`.
  - `json_rpc_named_arguments`: JSON RPC connection arguments.

  ## Returns
  - A map of the block number (as a string) to the `t:Date.t/0` of the block.
  """
  @spec block_timestamp_map([map()], EthereumJSONRPC.json_rpc_named_arguments()) :: %{String.t() => Date.t()}
  def block_timestamp_map(params_list, json_rpc_named_arguments) do
    block_numbers =
      params_list
      |> Enum.map(&Map.get(&1, :block_number))
      |> Enum.sort()
      |> Enum.dedup()

    Enum.reduce(block_numbers, %{}, fn block_number, map ->
      case EthereumJSONRPC.fetch_blocks_by_range(block_number..block_number, json_rpc_named_arguments) do
        {:ok, %Blocks{blocks_params: [%{timestamp: timestamp}]}} ->
          day = DateTime.to_date(timestamp)
          Map.put(map, "#{block_number}", day)

        _ ->
          map
      end
    end)
  end

  defp balances_daily_params(params_list, block_timestamp_map) do
    params_list
    |> Enum.flat_map(fn balance_param ->
      case Map.fetch(block_timestamp_map, "#{balance_param.block_number}") do
        {:ok, day} -> [%{address_hash: balance_param.address_hash, day: day, value: balance_param.value}]
        :error -> []
      end
    end)
    |> reduce_daily_params_to_max_value()
  end

  @doc """
  Reduces daily balance params to a single entry per `{address_hash, day}`,
  keeping the one with the greatest `value`.

  One batch can carry balances of the same address at several blocks of the
  same day, while `address_coin_balances_daily` stores only the greatest
  value of the day.

  ## Parameters
  - `daily_params`: list of `%{address_hash: _, day: _, value: _}` maps.

  ## Returns
  - The list with at most one map per `{address_hash, day}`.
  """
  @spec reduce_daily_params_to_max_value([map()]) :: [map()]
  def reduce_daily_params_to_max_value(daily_params) do
    daily_params
    |> Enum.group_by(&{&1.address_hash, &1.day})
    |> Enum.map(fn {_key, params} -> Enum.max_by(params, & &1.value) end)
  end
end
