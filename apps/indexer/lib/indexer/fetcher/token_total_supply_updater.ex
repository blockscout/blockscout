# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.TokenTotalSupplyUpdater do
  @moduledoc """
  Periodically updates tokens total_supply
  """

  use GenServer

  alias Explorer.{Chain, Repo}
  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.Chain.Cache.Counters.AverageBlockTime
  alias Explorer.Chain.{Hash, Token}
  alias Explorer.MicroserviceInterfaces.MultichainSearch
  alias Explorer.Token.MetadataRetriever
  alias Timex.Duration

  @default_update_interval :timer.seconds(10)

  def start_link(_) do
    if disabled?() do
      :ignore
    else
      GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
    end
  end

  @doc """
  Returns `true` if the updater is disabled in the configuration, so that it
  is not started and the tokens passed to `add_tokens/1` are dropped.
  """
  @spec disabled?() :: boolean()
  def disabled? do
    Application.get_env(:indexer, __MODULE__, [])[:disabled?] == true
  end

  def init(_) do
    schedule_next_update()

    {:ok, %{}}
  end

  @doc """
  Queues tokens for a total supply update.

  ## Parameters
  - `tokens`: `{contract_address_hash, block_number}` pairs, where
    `block_number` is the latest block with a mint or burn of the token. The
    total supply is read at that block or later, so it includes the mint or
    burn even when the block is not imported yet at the time of the read.

  ## Returns
  - `:ok`
  """
  @spec add_tokens([{String.t(), non_neg_integer()}]) :: :ok
  def add_tokens(tokens) do
    GenServer.cast(__MODULE__, {:add_tokens, tokens})
  end

  def handle_cast({:add_tokens, tokens}, state) do
    {:noreply,
     Map.merge(state, Map.new(tokens), fn _contract_address_hash, block_a, block_b -> max(block_a, block_b) end)}
  end

  def handle_info(:update, tokens) do
    tokens
    |> Enum.reduce(%{}, fn {contract_address_hash, mint_or_burn_block_number}, acc ->
      with {:ok, address_hash} <- Chain.string_to_address_hash(contract_address_hash),
           data_for_multichain = update_token(address_hash, mint_or_burn_block_number),
           false <- is_nil(data_for_multichain) do
        Map.put(acc, address_hash.bytes, data_for_multichain)
      else
        _ -> acc
      end
    end)
    |> MultichainSearch.send_token_info_to_queue(:total_supply)

    schedule_next_update()

    {:noreply, %{}}
  end

  defp schedule_next_update do
    update_interval =
      case AverageBlockTime.average_block_time() do
        {:error, :disabled} -> @default_update_interval
        block_time -> round(Duration.to_milliseconds(block_time))
      end

    Process.send_after(self(), :update, update_interval)
  end

  defp update_token(address_hash, mint_or_burn_block_number) do
    token = Repo.get_by(Token, contract_address_hash: address_hash)

    if token && !token.skip_metadata do
      # pinned to the latest indexed block, stored with the result, see
      # `Explorer.Chain.Token.update/4`; read at the latest block and stored
      # without a block when the node cannot answer for the pinned one
      #
      # The token is queued before its block is imported, so the latest indexed
      # block can still be the one before the mint or burn: the read is then
      # made at the block of the mint or burn itself.
      block_number = max(BlockNumber.get_max(), mint_or_burn_block_number)

      token_params =
        address_hash
        |> Hash.to_string()
        |> MetadataRetriever.get_total_supply_of(block_number)

      if token_params !== %{} do
        # the returned token carries the stored total supply, which is the one
        # of a later block when another process stored it meanwhile
        {:ok, %Token{total_supply: total_supply}} = Token.update(token, token_params)

        MultichainSearch.prepare_token_total_supply_for_queue(total_supply && Decimal.to_integer(total_supply))
      end
    end
  end
end
