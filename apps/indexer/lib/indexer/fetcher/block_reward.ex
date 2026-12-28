# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.BlockReward do
  @moduledoc """
  Fetches `t:Explorer.Chain.Block.Reward.t/0` for a given `t:Explorer.Chain.Block.block_number/0`.

  To protect from reorgs where the returned rewards are for same `number`, but a different `hash`, the `hash` is
  retrieved from the database and compared against that returned from `EthereumJSONRPC.`
  """

  use Indexer.Fetcher, restart: :permanent
  use Spandex.Decorators

  require Logger

  import EthereumJSONRPC, only: [quantity_to_integer: 1]

  alias Ecto.Changeset
  alias EthereumJSONRPC.FetchedBeneficiaries
  alias Explorer.Chain
  alias Explorer.Chain.{Block, Wei}
  alias Explorer.Chain.Cache.Accounts
  alias Indexer.{BufferedTask, Tracer}
  alias Indexer.Fetcher.BlockReward.Supervisor, as: BlockRewardSupervisor
  alias Indexer.Fetcher.CoinBalance.Catchup, as: CoinBalanceCatchup
  alias Indexer.Helper, as: IndexerHelper
  alias Indexer.Transform.{AddressCoinBalances, Addresses}

  @behaviour BufferedTask

  @default_max_batch_size 10
  @default_max_concurrency 4

  # Blocks for which the node answered without any reward (e.g. the genesis block). Such a block never gets a
  # `block_rewards` row, so `init/3` would stream it on every pass and, as the queue is never empty at the end of the
  # pass, `Indexer.BufferedTask` would start the next pass (a scan of all the blocks) right after the previous one.
  @no_reward_blocks_table :block_reward_fetcher_no_reward_blocks
  # An answer without rewards is trusted only for a while, as the node may have answered before it had the traces.
  @no_reward_recheck_interval :timer.hours(1)
  @max_no_reward_blocks 100_000
  # The full table is scanned for the rows due for a recheck at most once per this interval. The time of the next
  # scan is kept in the table itself, in the row with this key.
  @no_reward_blocks_cleanup_interval :timer.minutes(1)
  @no_reward_blocks_cleanup_key :next_cleanup_at
  # The number of blocks in the table is kept in the row with this key, so that concurrent tasks reserve room for a
  # new block atomically.
  @no_reward_blocks_count_key :count
  @no_reward_blocks_full_reported_key :full_reported
  # When blocks without rewards do not fit into the table, `init/3` would stream them on every pass. So after such a
  # pass the next one is put off: by `@min_init_backoff` at first, then twice as long after every pass in a row that
  # overflows the table again, up to `@max_init_backoff`. A pass that does not overflow the table ends the backoff.
  @no_reward_blocks_overflow_key :overflow
  @init_backoff_key :init_backoff
  @min_init_backoff :timer.minutes(10)
  @max_init_backoff :timer.hours(6)

  @doc """
  Asynchronously fetches block rewards for each `t:Explorer.Chain.Explorer.block_number/0`` in `block_numbers`.
  """
  @spec async_fetch([Block.block_number()], boolean()) :: :ok
  def async_fetch(block_numbers, realtime?) when is_list(block_numbers) do
    if BlockRewardSupervisor.disabled?() do
      :ok
    else
      case Enum.filter(block_numbers, &fetchable?/1) do
        [] -> :ok
        numbers -> BufferedTask.buffer(__MODULE__, numbers, realtime?)
      end
    end
  end

  @doc """
  Checks whether block rewards have to be fetched for the block with the given number.

  Block rewards only exist up to a chain-specific block (e.g. the Merge on Ethereum mainnet). When
  `INDEXER_BLOCK_REWARD_LAST_BLOCK` is set, rewards of later blocks are fetched neither by this fetcher nor on block
  import.
  """
  @spec fetchable?(Block.block_number()) :: boolean()
  def fetchable?(block_number) when is_integer(block_number) do
    case last_block() do
      nil -> true
      last_block -> block_number <= last_block
    end
  end

  defp last_block, do: Application.get_env(:indexer, __MODULE__)[:last_block]

  @doc false
  # credo:disable-for-next-line Credo.Check.Design.DuplicatedCode
  def child_spec([init_options, gen_server_options]) do
    {state, mergeable_init_options} = Keyword.pop(init_options, :json_rpc_named_arguments)

    if !state do
      raise ArgumentError,
            ":json_rpc_named_arguments must be provided to '#{__MODULE__}.child_spec' " <>
              "to allow for json_rpc calls when running."
    end

    merged_init_options =
      defaults()
      |> Keyword.merge(mergeable_init_options)
      |> Keyword.put(:state, state)

    # Called by `Indexer.Fetcher.BlockReward.Supervisor`, so the table lives as long as the supervisor does.
    create_no_reward_blocks_table()

    Supervisor.child_spec({BufferedTask, [{__MODULE__, merged_init_options}, gen_server_options]}, id: __MODULE__)
  end

  @impl BufferedTask
  def init(initial, reducer, _) do
    if init_put_off?(), do: initial, else: reduce_blocks_without_rewards(initial, reducer)
  end

  defp reduce_blocks_without_rewards(initial, reducer) do
    IndexerHelper.reduce_in_pages(
      initial,
      fn number, acc ->
        if no_reward_block?(number), do: acc, else: reducer.(number, acc)
      end,
      __MODULE__,
      &Block.block_numbers_without_rewards_page(&1, &2, last_block())
    )
  end

  @impl BufferedTask
  @decorate trace(name: "fetch", resource: "Indexer.Fetcher.BlockReward.run/2", service: :indexer, tracer: Tracer)
  def run(entries, json_rpc_named_arguments) do
    hash_string_by_number =
      entries
      |> Enum.uniq()
      |> hash_string_by_number()

    consensus_numbers = Map.keys(hash_string_by_number)

    consensus_number_count = Enum.count(consensus_numbers)

    Logger.metadata(count: consensus_number_count)

    Logger.debug(fn -> "fetching" end)

    consensus_numbers
    |> EthereumJSONRPC.fetch_beneficiaries(json_rpc_named_arguments)
    |> case do
      {:ok, fetched_beneficiaries} ->
        remember_no_reward_blocks(fetched_beneficiaries, consensus_numbers)

        run_fetched_beneficiaries(fetched_beneficiaries, hash_string_by_number)

      :ignore ->
        :ok

      {:error, reason} ->
        Logger.error(
          fn ->
            ["failed to fetch: ", inspect(reason), " hash: ", inspect(hash_string_by_number)]
          end,
          error_count: consensus_number_count
        )

        {:retry, consensus_numbers}
    end
  end

  defp hash_string_by_number(numbers) when is_list(numbers) do
    numbers
    |> Block.block_hash_by_number()
    |> Enum.into(%{}, fn {number, hash} ->
      {number, to_string(hash)}
    end)
  end

  defp run_fetched_beneficiaries(%FetchedBeneficiaries{params_set: params_set, errors: errors}, hash_string_by_number) do
    params_set
    |> filter_consensus_params(hash_string_by_number)
    |> case do
      [] ->
        retry_errors(errors)

      beneficiaries_params ->
        beneficiaries_params
        |> add_gas_payments()
        |> add_timestamp()
        |> import_block_reward_params()
        |> case do
          {:ok, %{address_coin_balances: address_coin_balances, addresses: addresses}} ->
            Accounts.drop(addresses)

            CoinBalanceCatchup.async_fetch_balances(address_coin_balances)

            retry_errors(errors)

          {:error, [%Changeset{} | _] = changesets} ->
            Logger.error(fn -> ["Failed to validate: ", inspect(changesets)] end,
              error_count: Enum.count(hash_string_by_number)
            )

            retry_beneficiaries_params(beneficiaries_params)

          {:error, step, failed_value, _changes_so_far} ->
            Logger.error(fn -> ["Failed to import", inspect(failed_value)] end,
              step: step,
              error_count: Enum.count(hash_string_by_number)
            )

            retry_beneficiaries_params(beneficiaries_params)
        end
    end
  end

  defp filter_consensus_params(params_set, hash_string_by_number) do
    Enum.filter(params_set, fn %{block_number: block_number, block_hash: block_hash} ->
      case Map.fetch!(hash_string_by_number, block_number) do
        ^block_hash ->
          true

        other_block_hash ->
          Logger.debug(fn ->
            [
              "fetch beneficiaries reported block number (",
              to_string(block_number),
              ") maps to different (",
              other_block_hash,
              ") block hash than the one in the database (",
              block_hash,
              ").  A reorg has occurred."
            ]
          end)

          false
      end
    end)
  end

  defp add_gas_payments(beneficiaries_params) do
    beneficiaries_params
    |> add_validator_rewards()
    |> reduce_uncle_rewards()
  end

  def add_timestamp(beneficiaries_params) do
    timestamp_by_block_hash =
      beneficiaries_params
      |> Enum.map(& &1.block_hash)
      |> Block.timestamp_by_block_hash()

    Enum.map(beneficiaries_params, fn %{block_hash: block_hash_str} = beneficiary ->
      {:ok, block_hash} = Chain.string_to_full_hash(block_hash_str)

      case timestamp_by_block_hash do
        %{^block_hash => block_timestamp} ->
          Map.put(beneficiary, :block_timestamp, block_timestamp)

        _ ->
          beneficiary
      end
    end)
  end

  defp add_validator_rewards(beneficiaries_params) do
    gas_payment_by_block_hash =
      beneficiaries_params
      |> Stream.filter(&(&1.address_type == :validator))
      |> Enum.map(& &1.block_hash)
      |> Block.gas_payment_by_block_hash()

    Enum.map(beneficiaries_params, fn %{block_hash: block_hash, address_type: address_type} = beneficiary ->
      if address_type == :validator do
        beneficiary_with_reward(gas_payment_by_block_hash, block_hash, beneficiary)
      else
        beneficiary
      end
    end)
  end

  defp beneficiary_with_reward(gas_payment_by_block_hash, block_hash, beneficiary) do
    case gas_payment_by_block_hash do
      %{^block_hash => gas_payment} ->
        {:ok, minted} = Wei.cast(beneficiary.reward)
        %{beneficiary | reward: Wei.sum(minted, gas_payment)}

      _ ->
        beneficiary
    end
  end

  def reduce_uncle_rewards(beneficiaries_params) do
    beneficiaries_params
    |> Enum.reduce([], fn %{address_type: address_type} = beneficiary, acc ->
      current =
        if address_type == :uncle do
          reward = get_reward(beneficiaries_params, beneficiary)

          %{beneficiary | reward: reward}
        else
          beneficiary
        end

      [current | acc]
    end)
    |> Enum.uniq()
  end

  defp get_reward(beneficiaries_params, beneficiary) do
    Enum.reduce(beneficiaries_params, %Wei{value: 0}, fn %{
                                                           address_type: address_type,
                                                           address_hash: address_hash,
                                                           block_hash: block_hash
                                                         } = current_beneficiary,
                                                         reward_acc ->
      reduce_uncle_rewards_inner(reward_acc, beneficiary, address_type, address_hash, block_hash, current_beneficiary)
    end)
  end

  defp reduce_uncle_rewards_inner(reward_acc, beneficiary, address_type, address_hash, block_hash, current_beneficiary) do
    if address_type == beneficiary.address_type && address_hash == beneficiary.address_hash &&
         block_hash == beneficiary.block_hash do
      {:ok, minted} = Wei.cast(current_beneficiary.reward)

      Wei.sum(reward_acc, minted)
    else
      reward_acc
    end
  end

  defp import_block_reward_params(block_rewards_params) when is_list(block_rewards_params) do
    addresses_params = Addresses.extract_addresses(%{block_reward_contract_beneficiaries: block_rewards_params})
    address_coin_balances_params_set = AddressCoinBalances.params_set(%{beneficiary_params: block_rewards_params})

    Chain.import(%{
      addresses: %{params: addresses_params},
      address_coin_balances: %{params: address_coin_balances_params_set},
      block_rewards: %{params: block_rewards_params}
    })
  end

  defp retry_beneficiaries_params(beneficiaries_params) when is_list(beneficiaries_params) do
    entries = Enum.map(beneficiaries_params, & &1.block_number)

    {:retry, entries}
  end

  defp retry_errors([]), do: :ok

  defp retry_errors(errors) when is_list(errors) do
    retried_entries = fetched_beneficiaries_errors_to_entries(errors)

    Logger.error(
      fn ->
        [
          "failed to fetch: ",
          fetched_beneficiaries_errors_to_iodata(errors)
        ]
      end,
      error_count: Enum.count(retried_entries)
    )

    {:retry, retried_entries}
  end

  defp fetched_beneficiaries_errors_to_entries(errors) when is_list(errors) do
    Enum.map(errors, &fetched_beneficiary_error_to_entry/1)
  end

  defp fetched_beneficiary_error_to_entry(%{data: %{block_quantity: block_quantity}}) when is_binary(block_quantity) do
    quantity_to_integer(block_quantity)
  end

  defp fetched_beneficiaries_errors_to_iodata(errors) when is_list(errors) do
    fetched_beneficiaries_errors_to_iodata(errors, [])
  end

  defp fetched_beneficiaries_errors_to_iodata([], iodata), do: iodata

  defp fetched_beneficiaries_errors_to_iodata([error | errors], iodata) do
    fetched_beneficiaries_errors_to_iodata(errors, [iodata | fetched_beneficiary_error_to_iodata(error)])
  end

  defp fetched_beneficiary_error_to_iodata(%{code: code, message: message, data: %{block_quantity: block_quantity}})
       when is_integer(code) and is_binary(message) and is_binary(block_quantity) do
    ["@", block_quantity |> quantity_to_integer() |> to_string(), ": (", to_string(code), ") ", message, ?\n]
  end

  defp create_no_reward_blocks_table do
    if :ets.whereis(@no_reward_blocks_table) == :undefined do
      :ets.new(@no_reward_blocks_table, [:set, :named_table, :public, read_concurrency: true])
    end

    :ok
  end

  defp no_reward_block?(number) do
    case :ets.lookup(@no_reward_blocks_table, number) do
      [{^number, recheck_at}] -> System.monotonic_time(:millisecond) < recheck_at
      [] -> false
    end
  rescue
    # the table does not exist when the fetcher is not started by its supervisor
    ArgumentError -> false
  end

  # Remembers the blocks, for which the node answered with neither a reward nor an error.
  defp remember_no_reward_blocks(%FetchedBeneficiaries{params_set: params_set, errors: errors}, numbers) do
    answered_numbers = MapSet.new(params_set, & &1.block_number)
    failed_numbers = errors |> fetched_beneficiaries_errors_to_entries() |> MapSet.new()
    recheck_at = System.monotonic_time(:millisecond) + @no_reward_recheck_interval

    entries =
      for number <- numbers,
          not MapSet.member?(answered_numbers, number),
          not MapSet.member?(failed_numbers, number),
          do: {number, recheck_at}

    if entries != [] and :ets.whereis(@no_reward_blocks_table) != :undefined do
      insert_no_reward_blocks(entries)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Keeps the table within `@max_no_reward_blocks` blocks. Blocks that are already in the table are always refreshed.
  # New ones are only added while there is room for them: when the table is full, the rows that are due for a recheck
  # are deleted first, and the blocks that still do not fit are streamed by `init/3` again and get their chance then.
  defp insert_no_reward_blocks(entries) do
    new_entries =
      Enum.reject(entries, fn {number, recheck_at} ->
        :ets.update_element(@no_reward_blocks_table, number, {2, recheck_at})
      end)

    if new_entries != [] do
      if no_reward_blocks_count() + length(new_entries) > @max_no_reward_blocks do
        delete_no_reward_blocks_due_for_recheck()
      end

      all_inserted? = new_entries |> Enum.map(&insert_new_no_reward_block/1) |> Enum.all?()

      if !all_inserted?, do: report_no_reward_blocks_table_full()
    end

    :ok
  end

  # Tasks run concurrently, so the room for the block is reserved in the counter before the block is inserted.
  defp insert_new_no_reward_block(entry) do
    cond do
      update_no_reward_blocks_count(1) > @max_no_reward_blocks ->
        update_no_reward_blocks_count(-1)
        false

      :ets.insert_new(@no_reward_blocks_table, entry) ->
        true

      true ->
        # another task has inserted the block in the meantime
        update_no_reward_blocks_count(-1)
        true
    end
  end

  defp no_reward_blocks_count, do: update_no_reward_blocks_count(0)

  defp update_no_reward_blocks_count(increment) do
    :ets.update_counter(
      @no_reward_blocks_table,
      @no_reward_blocks_count_key,
      {2, increment},
      {@no_reward_blocks_count_key, 0}
    )
  end

  # The table only helps while all the blocks without rewards fit into it. The overflow is noted for `init/3` to put
  # off the next pass, and the way out is reported, once.
  defp report_no_reward_blocks_table_full do
    :ets.insert(@no_reward_blocks_table, {@no_reward_blocks_overflow_key, true})

    if :ets.insert_new(@no_reward_blocks_table, {@no_reward_blocks_full_reported_key, true}) do
      Logger.warning(
        "More than #{@max_no_reward_blocks} blocks without rewards are found. They are requested from the node " <>
          "again on every pass over the blocks, so the passes are put off for up to " <>
          "#{div(@max_init_backoff, :timer.hours(1))} hours. If the chain has no block rewards after some block, " <>
          "set INDEXER_BLOCK_REWARD_LAST_BLOCK."
      )
    end

    :ok
  end

  # Tells whether the pass over the blocks without rewards has to be skipped this time. The row with
  # `@init_backoff_key` holds the current backoff, the time it ends at, and whether a pass has been made since then.
  defp init_put_off? do
    now = System.monotonic_time(:millisecond)
    backoff = :ets.lookup(@no_reward_blocks_table, @init_backoff_key)
    overflow? = :ets.take(@no_reward_blocks_table, @no_reward_blocks_overflow_key) != []

    case {backoff, overflow?} do
      {[{_key, _interval, put_off_until, _pass_made?}], _} when now < put_off_until ->
        # an overflow noted by the tasks that were still running is not lost
        if overflow?, do: :ets.insert(@no_reward_blocks_table, {@no_reward_blocks_overflow_key, true})
        true

      {[], true} ->
        put_init_backoff(@min_init_backoff, now)
        true

      {[{_key, interval, _put_off_until, _pass_made?}], true} ->
        put_init_backoff(min(interval * 2, @max_init_backoff), now)
        true

      {[{key, interval, put_off_until, false}], false} ->
        :ets.insert(@no_reward_blocks_table, {key, interval, put_off_until, true})
        false

      {[{_key, _interval, _put_off_until, true}], false} ->
        # the pass made after the backoff has not overflowed the table
        :ets.delete(@no_reward_blocks_table, @init_backoff_key)
        false

      {[], false} ->
        false
    end
  rescue
    # the table does not exist when the fetcher is not started by its supervisor
    ArgumentError -> false
  end

  defp put_init_backoff(interval, now) do
    :ets.insert(@no_reward_blocks_table, {@init_backoff_key, interval, now + interval, false})
  end

  # Scans the whole table, so does nothing until the time of the next cleanup comes. Tasks run concurrently, so the
  # time of the next cleanup is moved atomically, and only the task that has moved it does the scan.
  defp delete_no_reward_blocks_due_for_recheck do
    now = System.monotonic_time(:millisecond)
    next_cleanup = {@no_reward_blocks_cleanup_key, now + @no_reward_blocks_cleanup_interval}

    claimed? =
      :ets.insert_new(@no_reward_blocks_table, next_cleanup) or
        :ets.select_replace(@no_reward_blocks_table, [
          {{@no_reward_blocks_cleanup_key, :"$1"}, [{:"=<", :"$1", now}], [{next_cleanup}]}
        ]) == 1

    if claimed? do
      deleted_count =
        :ets.select_delete(@no_reward_blocks_table, [
          {{:"$1", :"$2"}, [{:is_integer, :"$1"}, {:"=<", :"$2", now}], [true]}
        ])

      update_no_reward_blocks_count(-deleted_count)
    end

    :ok
  end

  defp defaults do
    [
      flush_interval: :timer.seconds(3),
      max_concurrency: Application.get_env(:indexer, __MODULE__)[:concurrency] || @default_max_concurrency,
      max_batch_size: Application.get_env(:indexer, __MODULE__)[:batch_size] || @default_max_batch_size,
      task_supervisor: Indexer.Fetcher.BlockReward.TaskSupervisor,
      metadata: [fetcher: :block_reward]
    ]
  end
end
