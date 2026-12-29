# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Arbitrum.Workers.Confirmations.Discovery do
  @moduledoc """
    Reads one window of the parent chain and prepares the confirmations of rollup
    blocks that the window holds.

    A window is a range of parent chain blocks. The module fetches the
    `SendRootUpdated` events of the Arbitrum `Outbox` contract in the window. Each
    event names the hash of a rollup block `top`. The event confirms this block and
    all rollup blocks below it.

    For each event, the module makes one row of the table of confirmations
    (`Explorer.Chain.Arbitrum.RollupBlockConfirmation`) with `top` and the lifecycle
    transaction of the event. The module gets the number of `top` from the indexed
    blocks. If the block is not indexed, it gets the number from the rollup RPC
    node.

    The rollup RPC node can answer that it has no block with the hash of an
    event. Then the module finds the state of the rollup that the event confirms,
    see "A block hash that the rollup node does not have" below.

    The table stores only `top` of each row. The order of `top` gives the rollup
    blocks of each row. Thus the module does not read the position of an event in
    the parent chain, and the result does not depend on the order of the events.
    Two events with the same `top` in one window give one row: the module keeps
    the first event. The import replaces the stored transaction of a known `top`
    if the new row holds a different one, see
    `Explorer.Chain.Import.Runner.Arbitrum.RollupBlockConfirmations`.

    If the highest `top` of the window is above the highest `top` in the database,
    the module marks the L2-to-L1 messages up to the new highest `top` as
    confirmed.

    The module does not write to the database. The caller imports the result
    together with its cursor in one database transaction, through
    `Indexer.Fetcher.Arbitrum.Utils.Db.Settlement.import_confirmations/3`.

    ## A block hash that the rollup node does not have

    The Rollup contract can confirm an assertion with a block hash that is not on
    the rollup chain. For example, the admin of the rollup later replaces a wrong
    branch of assertions, but the `SendRootUpdated` events of the branch stay in
    the logs. Such an event is orphaned. The module skips an orphaned event with a
    warning and makes no row for it.

    The module does not skip an event only because the rollup node did not find
    the hash. It proves that the hash is wrong:
    1. It reads the batch number and the position in the batch of the confirmed
       state from the creation event of the assertion, see
       `Indexer.Fetcher.Arbitrum.Workers.Confirmations.Events.get_confirmed_rollup_state/2`.
    2. It computes the rollup block number of this state: the last block of the
       batch before, plus the position in the batch. A batch does not hold a
       block above its last block. Thus, if the batch of the state is in the
       database and the number is above the last block of this batch, the state
       is not on the rollup chain, and the event is orphaned.
    3. It compares the hash of the canonical rollup block at this number with the
       hash of the event. If the hashes differ, the event is orphaned. If the
       hashes are the same, the number is the `top` of the event.

    Step 2 reads the batches from the database. If the batch is not in the
    database yet, or a request fails, the module returns `:not_ready` for the
    window. The caller reads the same window again later.

    The module has no limit of attempts. If a request fails each time, the
    window stays not ready and the discovery of confirmations stops. The module
    writes a warning with the reason on each attempt.

    Two cases are different, because a later run gives the same result:
    - The batch is below the lowest batch in the database, and the discovery of
      historical batches is complete. No batch discovery adds this batch later,
      and the event confirms only rollup blocks that the instance does not index.
      The module skips this event and sets `below_indexed_range?` in the result.
    - The data of the parent chain does not give the confirmed state, see the
      unresolvable results of `get_confirmed_rollup_state/2`. The module skips
      this event with an error in the log. It does not prove that the hash is
      wrong in this case. A window that stays not ready stops the discovery of
      confirmations, and a later event with a higher `top` also confirms the
      rollup blocks of the skipped event.
  """

  import EthereumJSONRPC, only: [quantity_to_integer: 1]
  import Indexer.Fetcher.Arbitrum.Utils.Logging, only: [log_error: 1, log_info: 1, log_warning: 1]

  alias EthereumJSONRPC.Block.ByNumber, as: BlockByNumber

  alias Explorer.Chain.Arbitrum

  alias Indexer.Fetcher.Arbitrum.Utils.Db.Messages, as: DbMessages
  alias Indexer.Fetcher.Arbitrum.Utils.Db.ParentChainTransactions, as: DbParentChainTransactions
  alias Indexer.Fetcher.Arbitrum.Utils.Db.Settlement, as: DbSettlement
  alias Indexer.Fetcher.Arbitrum.Utils.Helper, as: ArbitrumHelper
  alias Indexer.Fetcher.Arbitrum.Utils.Rpc
  alias Indexer.Fetcher.Arbitrum.Workers.Confirmations.Events, as: EventsUtils

  @typedoc """
    The result of one window of the discovery, ready for the import:
    - `lifecycle_transactions`: the parent chain transactions of the events
    - `rollup_block_confirmations`: one row for each distinct `top` of the window
    - `messages`: the L2-to-L1 messages that become confirmed
    - `lowest_top`: the lowest `top` of the window, or `nil` if the window gives no row
    - `below_indexed_range?`: `true` if the window holds a skipped event that
      confirms only rollup blocks below the batches that the instance indexes
  """
  @type discovered :: %{
          :lifecycle_transactions => [Arbitrum.LifecycleTransaction.to_import()],
          :rollup_block_confirmations => [Arbitrum.RollupBlockConfirmation.to_import()],
          :messages => [Arbitrum.Message.to_import()],
          :lowest_top => non_neg_integer() | nil,
          :below_indexed_range? => boolean()
        }

  # The result of the search for the number of the rollup block of one event:
  # - `{:ok, number}`: the number of the block
  # - `:orphaned`: the block hash of the event is not on the rollup chain
  # - `:below_indexed_range`: the event confirms only rollup blocks below the
  #   batches that the instance indexes
  # - `:unresolvable`: the data of the parent chain does not give the number,
  #   and a later run gives the same result
  # - `:not_ready`: the number is not known now, and it can be known later
  @typep rollup_block_number_result ::
           {:ok, non_neg_integer()} | :orphaned | :below_indexed_range | :unresolvable | :not_ready

  # The events of one window after the parse: the map of `top` to the hash of the
  # lifecycle transaction, the basic lifecycle transactions, and the requests of
  # the parent chain blocks.
  @typep parsed_logs :: {
           %{non_neg_integer() => binary()},
           %{binary() => %{hash: binary(), block_number: non_neg_integer()}},
           %{non_neg_integer() => EthereumJSONRPC.Transport.request()}
         }

  @typep l1_rpc_config :: %{
           :json_rpc_named_arguments => EthereumJSONRPC.json_rpc_named_arguments(),
           :chunk_size => non_neg_integer(),
           :track_finalization => boolean(),
           optional(any()) => any()
         }

  @typep rollup_rpc_config :: %{
           :json_rpc_named_arguments => EthereumJSONRPC.json_rpc_named_arguments(),
           optional(any()) => any()
         }

  @doc """
    Reads one window of the parent chain and prepares the confirmations that it holds.

    ## Parameters
    - `outbox_address`: The address of the Arbitrum outbox contract on the parent chain
    - `start_block`: The first parent chain block of the window
    - `end_block`: The last parent chain block of the window
    - `l1_rpc_config`: Configuration map for parent chain RPC interactions containing:
      * `:json_rpc_named_arguments` - Arguments for JSON RPC calls
      * `:chunk_size` - Size of chunks for batch processing
      * `:track_finalization` - Whether the confirmation transactions are imported as unfinalized
    - `rollup_rpc_config`: Configuration map for rollup RPC interactions containing:
      * `:json_rpc_named_arguments` - Arguments for JSON RPC calls
    - `historical_batches_completed?`: Whether the discovery of historical batches
      is complete. Then no batch discovery adds a batch below the lowest batch in
      the database.

    ## Returns
    - `{:ok, discovered}` with the data of the window in the import format, see
      `t:discovered/0`.
    - `:not_ready` if the number of the rollup block of an event is not known now
      and it can be known later. The caller does not import the window and reads
      it again in a later run.

    ## Raises
    - An error if an RPC request fails after the retries. The caller reads the
      same window again in its next run.
  """
  @spec perform(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          l1_rpc_config(),
          rollup_rpc_config(),
          boolean()
        ) :: {:ok, discovered()} | :not_ready
  def perform(
        outbox_address,
        start_block,
        end_block,
        l1_rpc_config,
        rollup_rpc_config,
        historical_batches_completed?
      ) do
    logs =
      EventsUtils.get_logs_for_confirmations(
        start_block,
        end_block,
        outbox_address,
        l1_rpc_config.json_rpc_named_arguments
      )

    handle_confirmations_from_logs(logs, l1_rpc_config, rollup_rpc_config, historical_batches_completed?)
  end

  # Prepares the confirmations of the given `SendRootUpdated` events.
  @spec handle_confirmations_from_logs([%{String.t() => any()}], l1_rpc_config(), rollup_rpc_config(), boolean()) ::
          {:ok, discovered()} | :not_ready
  defp handle_confirmations_from_logs(logs, l1_rpc_config, rollup_rpc_config, historical_batches_completed?)

  defp handle_confirmations_from_logs([], _, _, _) do
    {:ok, empty_result(false)}
  end

  defp handle_confirmations_from_logs(logs, l1_rpc_config, rollup_rpc_config, historical_batches_completed?) do
    case parse_logs(logs, l1_rpc_config, rollup_rpc_config, historical_batches_completed?) do
      :not_ready ->
        :not_ready

      # All events of the window were skipped.
      {:ok, {tops_to_transactions, _, _}, below_indexed_range?} when map_size(tops_to_transactions) == 0 ->
        {:ok, empty_result(below_indexed_range?)}

      {:ok, parsed_logs, below_indexed_range?} ->
        {:ok, build_result(parsed_logs, below_indexed_range?, l1_rpc_config)}
    end
  end

  # The result of a window that gives no row.
  @spec empty_result(boolean()) :: discovered()
  defp empty_result(below_indexed_range?) do
    %{
      lifecycle_transactions: [],
      rollup_block_confirmations: [],
      messages: [],
      lowest_top: nil,
      below_indexed_range?: below_indexed_range?
    }
  end

  # Builds the import data of the window from the parsed events.
  @spec build_result(parsed_logs(), boolean(), l1_rpc_config()) :: discovered()
  defp build_result(
         {tops_to_transactions, lifecycle_transactions_basic, blocks_requests},
         below_indexed_range?,
         l1_rpc_config
       ) do
    l1_blocks_to_ts =
      Rpc.execute_blocks_requests_and_get_ts(
        Map.values(blocks_requests),
        l1_rpc_config.json_rpc_named_arguments,
        l1_rpc_config.chunk_size
      )

    lifecycle_transactions =
      lifecycle_transactions_basic
      |> ArbitrumHelper.extend_lifecycle_transactions_with_ts_and_status(
        l1_blocks_to_ts,
        l1_rpc_config.track_finalization
      )
      |> DbParentChainTransactions.get_indices_for_l1_transactions()

    rollup_block_confirmations =
      Enum.map(tops_to_transactions, fn {top, l1_transaction_hash} ->
        %{top: top, confirmation_id: lifecycle_transactions[l1_transaction_hash].id}
      end)

    tops = Map.keys(tops_to_transactions)

    %{
      lifecycle_transactions: Map.values(lifecycle_transactions),
      rollup_block_confirmations: rollup_block_confirmations,
      messages: messages_to_confirm(Enum.max(tops)),
      lowest_top: Enum.min(tops),
      below_indexed_range?: below_indexed_range?
    }
  end

  # Parses the events to the tops that they confirm and to the basic descriptions
  # of their lifecycle transactions.
  #
  # Two events with the same `top` give one entry: the first event in the list
  # keeps it. Two events in one parent chain transaction give one lifecycle
  # transaction. A skipped event gives no entry and no lifecycle transaction.
  #
  # ## Returns
  # - `{:ok, parsed_logs, below_indexed_range?}` where `parsed_logs` is a tuple
  #   containing:
  #   - A map of `top` to the hash of the lifecycle transaction, in bytes.
  #   - A map of basic-form lifecycle transactions keyed by the hash in bytes.
  #   - A map of RPC requests to fetch block data for these lifecycle transactions,
  #     keyed by the parent chain block number.
  # - `:not_ready` if the number of the rollup block of an event is not known now.
  @spec parse_logs([%{String.t() => any()}], l1_rpc_config(), rollup_rpc_config(), boolean()) ::
          {:ok, parsed_logs(), boolean()} | :not_ready
  defp parse_logs(logs, l1_rpc_config, rollup_rpc_config, historical_batches_completed?) do
    Enum.reduce_while(logs, {:ok, {%{}, %{}, %{}}, false}, fn event, {:ok, parsed_logs, below_indexed_range?} ->
      rollup_block_hash = EventsUtils.send_root_updated_event_parse(event)

      case rollup_block_number(
             event,
             rollup_block_hash,
             l1_rpc_config,
             rollup_rpc_config,
             historical_batches_completed?
           ) do
        {:ok, top} ->
          {:cont, {:ok, add_confirmation(parsed_logs, event, top, rollup_block_hash), below_indexed_range?}}

        skipped when skipped in [:orphaned, :unresolvable] ->
          {:cont, {:ok, parsed_logs, below_indexed_range?}}

        :below_indexed_range ->
          {:cont, {:ok, parsed_logs, true}}

        :not_ready ->
          {:halt, :not_ready}
      end
    end)
  end

  # Adds the confirmation of the rollup block `top` to the parsed events.
  @spec add_confirmation(parsed_logs(), %{String.t() => any()}, non_neg_integer(), String.t()) :: parsed_logs()
  defp add_confirmation({tops, lifecycle_transactions, blocks_requests}, event, top, rollup_block_hash) do
    l1_transaction_hash_raw = event["transactionHash"]
    l1_transaction_hash = Rpc.string_hash_to_bytes_hash(l1_transaction_hash_raw)
    l1_block_number = quantity_to_integer(event["blockNumber"])

    log_info("Confirmation of the rollup block ##{top} (#{rollup_block_hash}) found in #{l1_transaction_hash_raw}")

    {
      Map.put_new(tops, top, l1_transaction_hash),
      Map.put(lifecycle_transactions, l1_transaction_hash, %{hash: l1_transaction_hash, block_number: l1_block_number}),
      Map.put(blocks_requests, l1_block_number, BlockByNumber.request(%{id: 0, number: l1_block_number}, false, true))
    }
  end

  # Gets the number of the rollup block from the indexed blocks, or from the rollup
  # RPC node if the block is not indexed. If the rollup RPC node has no block with
  # this hash, the function finds the number through the state of the rollup that
  # the event confirms.
  @spec rollup_block_number(%{String.t() => any()}, String.t(), l1_rpc_config(), rollup_rpc_config(), boolean()) ::
          rollup_block_number_result()
  defp rollup_block_number(event, rollup_block_hash, l1_rpc_config, rollup_rpc_config, historical_batches_completed?) do
    case DbSettlement.rollup_block_hash_to_num(rollup_block_hash) do
      nil ->
        case Rpc.get_block_number_by_hash(rollup_block_hash, rollup_rpc_config.json_rpc_named_arguments) do
          {:ok, number} ->
            {:ok, number}

          {:error, :not_found} ->
            rollup_block_number_by_confirmed_state(
              event,
              rollup_block_hash,
              l1_rpc_config,
              rollup_rpc_config,
              historical_batches_completed?
            )

          {:error, :request_failed} ->
            raise "Cannot get the number of the rollup block #{rollup_block_hash}"
        end

      number ->
        {:ok, number}
    end
  end

  # Finds the number of the rollup block of an event whose block hash the rollup
  # RPC node does not have. See the section "A block hash that the rollup node
  # does not have" of the moduledoc.
  @spec rollup_block_number_by_confirmed_state(
          %{String.t() => any()},
          String.t(),
          l1_rpc_config(),
          rollup_rpc_config(),
          boolean()
        ) :: rollup_block_number_result()
  defp rollup_block_number_by_confirmed_state(
         event,
         rollup_block_hash,
         l1_rpc_config,
         rollup_rpc_config,
         historical_batches_completed?
       ) do
    event_description = "The confirmation of the rollup block #{rollup_block_hash} in #{event["transactionHash"]}"

    with {:ok, rollup_state} <-
           EventsUtils.get_confirmed_rollup_state(event, l1_rpc_config.json_rpc_named_arguments),
         {:ok, expected_number} <- expected_rollup_block_number(rollup_state, historical_batches_completed?),
         {:ok, canonical_hash} <- canonical_rollup_block_hash(expected_number, rollup_rpc_config) do
      if EventsUtils.same_hash?(canonical_hash, rollup_block_hash) do
        {:ok, expected_number}
      else
        log_warning(
          "#{event_description} is skipped: the rollup block ##{expected_number} has the hash #{canonical_hash}"
        )

        :orphaned
      end
    else
      {:below_indexed_range, batch_number} ->
        log_warning(
          "#{event_description} is skipped: the batch ##{batch_number} is below the batches that the instance indexes"
        )

        :below_indexed_range

      {:orphaned, reason} ->
        log_warning("#{event_description} is skipped: #{reason}")
        :orphaned

      {:unresolvable, reason} ->
        log_error("#{event_description} is skipped: #{reason}")
        :unresolvable

      {:error, reason} ->
        log_warning("#{event_description} cannot be handled now: #{reason}")
        :not_ready
    end
  end

  # Computes the number of the last rollup block of the given state of the rollup.
  #
  # The state includes all messages of the batches below `batch_number` and
  # `position_in_batch` messages of the batch `batch_number`. One message gives
  # one rollup block. Thus the number is the last block of the batch before plus
  # the position in the batch. If the batch before is not in the database, the
  # block before the first block of the batch `batch_number` gives the same value.
  #
  # A correct state is not above the last block of the batch `batch_number`. A
  # wrong state can hold any position. The rollup chain reaches its number late
  # or never, so the function does not let the caller wait for this block.
  #
  # ## Returns
  # - `{:ok, number}` if the database has one of the two batches
  # - `{:orphaned, reason}` if the number is above the last block of the batch
  #   `batch_number`. The state is not on the rollup chain.
  # - `{:below_indexed_range, batch_number}` if the batch is below the lowest
  #   batch in the database and the discovery of historical batches is complete
  # - `{:error, reason}` if the batch is not in the database yet
  @spec expected_rollup_block_number(EthereumJSONRPC.Arbitrum.rollup_state(), boolean()) ::
          {:ok, non_neg_integer()}
          | {:orphaned, String.t()}
          | {:below_indexed_range, non_neg_integer()}
          | {:error, String.t()}
  defp expected_rollup_block_number(
         %{batch_number: batch_number, position_in_batch: position_in_batch},
         historical_batches_completed?
       ) do
    case last_block_before_batch(batch_number) do
      nil ->
        case DbSettlement.get_min_max_batch_numbers() do
          {lowest_batch, _}
          when not is_nil(lowest_batch) and batch_number < lowest_batch and historical_batches_completed? ->
            {:below_indexed_range, batch_number}

          _ ->
            {:error, "the batch ##{batch_number} is not in the database yet"}
        end

      last_block ->
        expected_number = last_block + position_in_batch

        # If the batch is not in the database yet, the caller continues with the
        # number. A window that waits for the block of this number is read again
        # after the batch discovery adds the batch.
        case DbSettlement.get_batch_by_number(batch_number) do
          %Arbitrum.L1Batch{end_block: end_block} when expected_number > end_block ->
            {:orphaned,
             "the position #{position_in_batch} in the batch ##{batch_number} gives the rollup block " <>
               "##{expected_number}, but the batch ends at the rollup block ##{end_block}"}

          _ ->
            {:ok, expected_number}
        end
    end
  end

  # Gets the number of the last rollup block before the given batch, or `nil` if
  # the database has neither the batch before nor the batch itself.
  @spec last_block_before_batch(non_neg_integer()) :: integer() | nil
  defp last_block_before_batch(batch_number) do
    previous_batch = if batch_number > 0, do: DbSettlement.get_batch_by_number(batch_number - 1)

    case previous_batch || DbSettlement.get_batch_by_number(batch_number) do
      nil -> nil
      %Arbitrum.L1Batch{number: ^batch_number, start_block: start_block} -> start_block - 1
      %Arbitrum.L1Batch{end_block: end_block} -> end_block
    end
  end

  # Gets the hash of the canonical rollup block with the given number from the
  # indexed blocks, or from the rollup RPC node if the block is not indexed.
  @spec canonical_rollup_block_hash(non_neg_integer(), rollup_rpc_config()) :: {:ok, String.t()} | {:error, String.t()}
  defp canonical_rollup_block_hash(block_number, rollup_rpc_config) do
    case DbSettlement.rollup_block_hash_by_number(block_number) do
      nil ->
        case Rpc.get_block_hash_by_number(block_number, rollup_rpc_config.json_rpc_named_arguments) do
          {:ok, hash} -> {:ok, hash}
          {:error, :not_found} -> {:error, "the rollup node does not have the block ##{block_number} yet"}
          {:error, reason} -> {:error, "cannot get the rollup block ##{block_number}: #{inspect(reason)}"}
        end

      hash ->
        {:ok, hash}
    end
  end

  # Retrieves the L2-to-L1 messages that become confirmed with the new highest `top`.
  #
  # If the given `top` is not above the highest `top` in the database, no message
  # changes its status: the messages up to the highest `top` are confirmed already.
  #
  # A `top` can be above the highest block of the committed batches, for example
  # when the batch discovery is behind. The messages in these blocks are still
  # `:initiated`. Thus the function takes the messages in `:initiated` and in
  # `:sent`. The import runner keeps the highest status, so a later `:sent` from
  # the batch discovery does not replace `:confirmed`.
  @spec messages_to_confirm(non_neg_integer()) :: [Arbitrum.Message.to_import()]
  defp messages_to_confirm(highest_top_of_window) do
    if highest_top_of_window > DbSettlement.highest_confirmed_block(-1) do
      highest_top_of_window
      |> DbMessages.unconfirmed_l2_to_l1_messages()
      |> Enum.map(fn message -> Map.put(message, :status, :confirmed) end)
    else
      []
    end
  end
end
