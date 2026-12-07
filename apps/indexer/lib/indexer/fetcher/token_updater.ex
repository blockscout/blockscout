# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.TokenUpdater do
  @moduledoc """
  Updates metadata for cataloged tokens
  """
  use Indexer.Fetcher, restart: :permanent

  require Logger

  alias Explorer.Chain
  alias Explorer.Chain.{Hash, Token}
  alias Explorer.MicroserviceInterfaces.MultichainSearch
  alias Explorer.Token.MetadataRetriever
  alias Indexer.BufferedTask
  alias Timex.Duration

  @behaviour BufferedTask

  @max_batch_size 10
  @max_concurrency 4
  @defaults [
    flush_interval: :timer.seconds(3),
    max_concurrency: @max_concurrency,
    max_batch_size: @max_batch_size,
    task_supervisor: Indexer.Fetcher.TokenUpdater.TaskSupervisor,
    metadata: [fetcher: :token_updater]
  ]

  @doc false
  def child_spec([init_options, gen_server_options]) do
    {state, mergeable_init_options} = Keyword.pop(init_options, :json_rpc_named_arguments)

    if !state do
      raise ArgumentError,
            ":json_rpc_named_arguments must be provided to '#{__MODULE__}.child_spec' " <>
              "to allow for json_rpc calls when running."
    end

    merged_init_opts =
      @defaults
      |> Keyword.merge(mergeable_init_options)
      |> Keyword.put(:state, state)

    Supervisor.child_spec({BufferedTask, [{__MODULE__, merged_init_opts}, gen_server_options]}, id: __MODULE__)
  end

  @impl BufferedTask
  def init(initial, reducer, _) do
    metadata_updater_milliseconds_interval =
      Application.get_env(:indexer, __MODULE__)[:metadata_updater_milliseconds_interval]

    interval_in_minutes =
      metadata_updater_milliseconds_interval
      |> Duration.from_milliseconds()
      |> Duration.to_minutes()
      |> trunc()

    {:ok, tokens} = Token.stream_cataloged_tokens(initial, reducer, interval_in_minutes, true)

    tokens
  end

  @impl BufferedTask
  def run(entries, _json_rpc_named_arguments) do
    Logger.debug("updating tokens")

    entries
    |> MetadataRetriever.get_functions_of()
    |> case do
      {:ok, params} ->
        update_metadata(params)

      other ->
        Logger.error(fn -> ["failed to update tokens: ", inspect(other)] end,
          error_count: Enum.count(entries)
        )

        {:retry, entries}
    end
  end

  @doc false
  def update_metadata(metadata_list) when is_list(metadata_list) do
    metadata_list
    |> Enum.reduce(%{}, fn %{contract_address_hash: contract_address_hash} = metadata, acc ->
      {:ok, hash} = Hash.Address.cast(contract_address_hash)

      case Chain.token_from_address_hash(hash) do
        {:ok, %Token{cataloged: true} = token} ->
          update_metadata(token, metadata)
          data_for_multichain = MultichainSearch.prepare_token_metadata_for_queue(token, metadata)
          Map.put(acc, hash.bytes, data_for_multichain)

        _ ->
          acc
      end
    end)
    |> MultichainSearch.send_token_info_to_queue(:metadata)

    :ok
  end

  def update_metadata(%Token{} = token, metadata) do
    erc404_recheck? = erc404_recheck?(token, metadata)

    metadata_with_metadata_updated_at =
      metadata
      |> Map.put(:metadata_updated_at, DateTime.utc_now())
      |> then(&if(erc404_recheck?, do: &1 |> Map.put(:cataloged, false) |> Map.delete(:decimals), else: &1))

    Token.update(token, metadata_with_metadata_updated_at, false, :metadata_update)
  end

  # An ERC-721 token is told apart from an ERC-404 one emitting the standard
  # `Transfer` event for both legs only when it answers `decimals()`, see
  # `Explorer.Token.MetadataRetriever.get_functions_of/2`. A token cataloged while
  # the node failed that call is marked as uncataloged once its decimals are read
  # here, so that `Indexer.Fetcher.Token`, which streams the uncataloged tokens
  # whenever its queue drains, catalogs it again and asks the ERC-404 getters.
  # The decimals are not stored here: the token fetcher stores them once the
  # getters gave a definitive answer. Until then the token is handed back on
  # every metadata update, which is the backoff of the retries.
  defp erc404_recheck?(%Token{type: "ERC-721", decimals: nil}, %{decimals: decimals}) when not is_nil(decimals),
    do: true

  defp erc404_recheck?(_token, _metadata), do: false
end
