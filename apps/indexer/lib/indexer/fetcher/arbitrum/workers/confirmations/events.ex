# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Arbitrum.Workers.Confirmations.Events do
  @moduledoc """
  Provides functionality for fetching and parsing Arbitrum's SendRootUpdated events.

  This module is responsible for retrieving event logs from the Arbitrum Outbox
  contract and extracting rollup block hashes from SendRootUpdated events.

  The module also finds the state of the rollup that a `SendRootUpdated` event
  confirms. The Rollup contract confirms a rollup node (legacy protocol) or an
  assertion (BoLD protocol) in the same parent chain transaction, and it holds
  this state in the event of the creation of the node or the assertion.
  """

  import EthereumJSONRPC, only: [quantity_to_integer: 1]
  import Indexer.Fetcher.Arbitrum.Utils.Logging, only: [log_debug: 1]

  alias EthereumJSONRPC.Arbitrum, as: ArbitrumRpc
  alias EthereumJSONRPC.Arbitrum.Constants.Events, as: ArbitrumEvents
  alias Indexer.Fetcher.Arbitrum.Utils.Rpc
  alias Indexer.Helper, as: IndexerHelper

  # Bound at compile time so that the function heads can match them.
  @assertion_confirmed_topic ArbitrumEvents.assertion_confirmed()
  @node_confirmed_topic ArbitrumEvents.node_confirmed()

  @doc """
    Retrieves `SendRootUpdated` event logs from the `Outbox` contract for a specified block range.

    ## Parameters
    - `start_block`: Starting block number for log retrieval
    - `end_block`: Ending block number for log retrieval
    - `outbox_address`: Address of the `Outbox` contract
    - `json_rpc_named_arguments`: JSON RPC connection configuration

    ## Returns
    - List of `SendRootUpdated` event logs

    ## Raises
    - `MatchError` if the RPC node does not give the logs after the retries. The
      caller reads the same block range again in its next run.
  """
  @spec get_logs_for_confirmations(
          non_neg_integer(),
          non_neg_integer(),
          binary(),
          EthereumJSONRPC.json_rpc_named_arguments()
        ) :: [%{String.t() => any()}]
  def get_logs_for_confirmations(start_block, end_block, outbox_address, json_rpc_named_arguments)
      when start_block <= end_block do
    {:ok, logs} =
      IndexerHelper.get_logs(
        start_block,
        end_block,
        outbox_address,
        [ArbitrumEvents.send_root_updated()],
        json_rpc_named_arguments
      )

    unless Enum.empty?(logs) do
      log_debug("Found #{length(logs)} SendRootUpdated logs")
    end

    logs
  end

  @doc """
    Extracts the rollup block hash from a `SendRootUpdated` event log.

    ## Parameters
    - `event`: Event log map from `eth_getLogs` containing "topics" array where
      the rollup block hash is the third element

    ## Returns
    - A rollup block hash in hex format starting with "0x"
  """
  @spec send_root_updated_event_parse(%{String.t() => any()}) :: String.t()
  def send_root_updated_event_parse(event) do
    [_, _, l2_block_hash] = event["topics"]

    l2_block_hash
  end

  @doc """
    Finds the state of the rollup that a `SendRootUpdated` event confirms.

    The function makes these steps:
    1. It reads the receipt of the parent chain transaction of the event.
    2. It takes the log that follows the `SendRootUpdated` log in the receipt.
       This log must be the `AssertionConfirmed` event (BoLD protocol) or the
       `NodeConfirmed` event (legacy protocol) with the same rollup block hash
       and the same send root. The contract that emitted this event is the
       Rollup contract of the confirmation. After an upgrade of the protocol,
       this contract can differ from the current Rollup contract.
    3. It asks this contract for the parent chain block in which the assertion
       or the node was created.
    4. It reads the `AssertionCreated` or the `NodeCreated` event from this
       block and parses the state of the rollup from it.

    Each request is sent once. The caller reads the same window of the parent
    chain again later, so a failed request is repeated then.

    A step can also give a result that the data of the parent chain fixes. A
    repeat of the step gives the same result, so the state is unresolvable:
    - The log after the `SendRootUpdated` log is not the confirmation event of
      the rollup block.
    - The call for the block of the creation fails in the contract. For example,
      a Rollup contract before nitro-contracts v1.1.0 does not have the method,
      and it reverts the call.
    - The block of the creation does not hold the creation event.
    - The creation event holds a different rollup block hash.

    ## Parameters
    - `event`: The `SendRootUpdated` event log map from `eth_getLogs`
    - `json_rpc_named_arguments`: JSON RPC connection configuration of the parent chain

    ## Returns
    - `{:ok, rollup_state}` with the batch number and the position in the batch
      of the confirmed state, see `t:EthereumJSONRPC.Arbitrum.rollup_state/0`
    - `{:error, reason}` if a request fails. A later call can give the state.
    - `{:unresolvable, reason}` if the state is unresolvable. A later call
      gives the same result.

    `reason` is a string for a log message.
  """
  @spec get_confirmed_rollup_state(%{String.t() => any()}, EthereumJSONRPC.json_rpc_named_arguments()) ::
          {:ok, ArbitrumRpc.rollup_state()} | {:error, String.t()} | {:unresolvable, String.t()}
  def get_confirmed_rollup_state(event, json_rpc_named_arguments) do
    [_, _send_root, rollup_block_hash] = event["topics"]

    with {:ok, receipt} <- get_receipt(event["transactionHash"], json_rpc_named_arguments),
         {:ok, confirmation_log} <- find_confirmation_log(receipt, event),
         {:ok, creation_block} <- get_creation_block(confirmation_log, json_rpc_named_arguments),
         {:ok, creation_log} <- get_creation_log(confirmation_log, creation_block, json_rpc_named_arguments) do
      rollup_state = parse_creation_log(confirmation_log, creation_log)

      if same_hash?(rollup_state.rollup_block_hash, rollup_block_hash) do
        {:ok, rollup_state}
      else
        {:unresolvable, "the created state holds the rollup block #{rollup_state.rollup_block_hash}"}
      end
    end
  end

  @doc """
    Compares two hashes in the hex format without regard to the case of the letters.

    ## Parameters
    - `hash`, `other_hash`: Hashes in hex format starting with "0x"

    ## Returns
    - `true` if the hashes are the same, `false` otherwise
  """
  @spec same_hash?(String.t(), String.t()) :: boolean()
  def same_hash?(hash, other_hash) do
    String.downcase(hash) == String.downcase(other_hash)
  end

  # Reads the receipt of the parent chain transaction.
  @spec get_receipt(String.t(), EthereumJSONRPC.json_rpc_named_arguments()) ::
          {:ok, %{String.t() => any()}} | {:error, String.t()}
  defp get_receipt(transaction_hash, json_rpc_named_arguments) do
    case Rpc.get_transaction_receipt(transaction_hash, json_rpc_named_arguments) do
      {:ok, receipt} -> {:ok, receipt}
      {:error, reason} -> {:error, "cannot get the receipt of #{transaction_hash}: #{inspect(reason)}"}
    end
  end

  # Finds the `AssertionConfirmed` or the `NodeConfirmed` event of the receipt
  # that confirms the rollup block hash and the send root of the given
  # `SendRootUpdated` event. The data of both events is the rollup block hash
  # and then the send root.
  #
  # The Rollup contract calls the Outbox contract, which emits `SendRootUpdated`,
  # and then emits the confirmation event without another call in between. Thus
  # the confirmation event is the next log of the receipt. The function reads
  # only this log. A log with the same topic and data at another position can
  # come from a contract that is not the Rollup contract, and the caller sends
  # requests to the address of the log.
  @spec find_confirmation_log(%{String.t() => any()}, %{String.t() => any()}) ::
          {:ok, %{String.t() => any()}} | {:unresolvable, String.t()}
  defp find_confirmation_log(receipt, %{"topics" => [_, "0x" <> send_root, "0x" <> rollup_block_hash]} = event) do
    expected_data = "0x" <> rollup_block_hash <> send_root
    expected_log_index = quantity_to_integer(event["logIndex"]) + 1

    next_log =
      receipt
      |> Map.get("logs", [])
      |> Enum.find(fn log -> quantity_to_integer(log["logIndex"]) == expected_log_index end)

    case next_log do
      %{"topics" => [topic, _], "data" => data} = log
      when topic in [@assertion_confirmed_topic, @node_confirmed_topic] ->
        if same_hash?(data, expected_data) do
          {:ok, log}
        else
          {:unresolvable, "the confirmation event after the SendRootUpdated event holds other data"}
        end

      _ ->
        {:unresolvable, "the log after the SendRootUpdated event is not an AssertionConfirmed or a NodeConfirmed event"}
    end
  end

  # Asks the Rollup contract for the parent chain block in which the confirmed
  # assertion or node was created. The indexed parameter of the confirmation
  # event is the hash of the assertion or the number of the node.
  @spec get_creation_block(%{String.t() => any()}, EthereumJSONRPC.json_rpc_named_arguments()) ::
          {:ok, non_neg_integer()} | {:error, String.t()} | {:unresolvable, String.t()}
  defp get_creation_block(%{"address" => rollup_address, "topics" => [topic, identifier]}, json_rpc_named_arguments) do
    result =
      case topic do
        @assertion_confirmed_topic ->
          ArbitrumRpc.get_assertion_creation_block_number(rollup_address, identifier, json_rpc_named_arguments)

        @node_confirmed_topic ->
          ArbitrumRpc.get_node_creation_block_number(
            rollup_address,
            quantity_to_integer(identifier),
            json_rpc_named_arguments
          )
      end

    case result do
      {:ok, creation_block} ->
        {:ok, creation_block}

      {:error, :contract_failure} ->
        {:unresolvable, "the call of #{rollup_address} for the creation block of #{identifier} failed in the contract"}

      {:error, reason} ->
        {:error, "cannot get the creation block of #{identifier}: #{inspect(reason)}"}
    end
  end

  # Reads the `AssertionCreated` or the `NodeCreated` event of the confirmed
  # assertion or node from the parent chain block of its creation. The indexed
  # identifier in the filter leaves one event.
  @spec get_creation_log(%{String.t() => any()}, non_neg_integer(), EthereumJSONRPC.json_rpc_named_arguments()) ::
          {:ok, %{String.t() => any()}} | {:error, String.t()} | {:unresolvable, String.t()}
  defp get_creation_log(
         %{"address" => rollup_address, "topics" => [topic, identifier]},
         creation_block,
         json_rpc_named_arguments
       ) do
    creation_topic =
      case topic do
        @assertion_confirmed_topic -> ArbitrumEvents.assertion_created()
        @node_confirmed_topic -> ArbitrumEvents.node_created()
      end

    # The last argument limits the request to one attempt.
    case IndexerHelper.get_logs(
           creation_block,
           creation_block,
           rollup_address,
           [creation_topic, identifier],
           json_rpc_named_arguments,
           0,
           1
         ) do
      {:ok, [creation_log | _]} ->
        {:ok, creation_log}

      {:ok, _} ->
        {:unresolvable, "the parent chain block #{creation_block} has no creation event of #{identifier}"}

      {:error, reason} ->
        {:error, "cannot get the creation event of #{identifier}: #{inspect(reason)}"}
    end
  end

  # Parses the state of the rollup from the creation event that matches the
  # protocol of the confirmation event.
  @spec parse_creation_log(%{String.t() => any()}, %{String.t() => any()}) :: ArbitrumRpc.rollup_state()
  defp parse_creation_log(%{"topics" => [@assertion_confirmed_topic, _]}, creation_log) do
    ArbitrumRpc.assertion_created_event_parse(creation_log)
  end

  defp parse_creation_log(%{"topics" => [@node_confirmed_topic, _]}, creation_log) do
    ArbitrumRpc.node_created_event_parse(creation_log)
  end
end
