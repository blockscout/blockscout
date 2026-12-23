# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.TokenTotalSupplyUpdater do
  @moduledoc """
  Periodically updates tokens total_supply.

  Tokens with a mint or burn are queued through `add_tokens/1`. On every tick
  at most `batch_size` of them are taken from the head of the queue and their
  total supply is read from the node. The rest wait for the following ticks,
  so the number of tokens read per tick stays capped however many tokens are
  queued.

  The cap counts tokens, not requests. A token normally takes one `eth_call`,
  but the reader may retry a failed call, and a read the node cannot answer
  for the pinned block is repeated at the latest block, see
  `Explorer.Token.MetadataRetriever.get_total_supply_of/2`. A tick can thus
  send more requests than `batch_size`.

  Tokens are served in the order they were first queued. A token queued again
  while it waits keeps its place and only gets its block number raised, so a
  token with a mint or burn in every block is not pushed back forever.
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
  @default_batch_size 50

  @typep state :: %{
           blocks: %{String.t() => non_neg_integer()},
           queue: :queue.queue(String.t())
         }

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

    {:ok, %{blocks: %{}, queue: :queue.new()}}
  end

  @doc """
  Queues tokens for a total supply update.

  ## Parameters
  - `tokens`: `{contract_address_hash, block_number}` pairs, where
    `block_number` is the latest block with a mint or burn of the token. The
    total supply is read at that block or later, so it includes the mint or
    burn even when the block is not imported yet at the time of the read.
    A token that is already queued keeps its place in the queue and the
    highest of its block numbers.

  ## Returns
  - `:ok`
  """
  @spec add_tokens([{String.t(), non_neg_integer()}]) :: :ok
  def add_tokens(tokens) do
    GenServer.cast(__MODULE__, {:add_tokens, tokens})
  end

  def handle_cast({:add_tokens, tokens}, state) do
    new_state =
      Enum.reduce(tokens, state, fn {contract_address_hash, block_number}, %{blocks: blocks, queue: queue} ->
        case blocks do
          %{^contract_address_hash => queued_block_number} ->
            # already waiting: keeps its place in the queue
            %{blocks: Map.put(blocks, contract_address_hash, max(queued_block_number, block_number)), queue: queue}

          _ ->
            %{
              blocks: Map.put(blocks, contract_address_hash, block_number),
              queue: :queue.in(contract_address_hash, queue)
            }
        end
      end)

    {:noreply, new_state}
  end

  def handle_info(:update, state) do
    {tokens, new_state} = take_batch(state, batch_size(), [])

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

    {:noreply, new_state}
  end

  # Takes up to `count` tokens from the head of the queue, in the order they
  # were queued, and returns them with the state that is left.
  @spec take_batch(state(), non_neg_integer(), [{String.t(), non_neg_integer()}]) ::
          {[{String.t(), non_neg_integer()}], state()}
  defp take_batch(state, 0, acc), do: {Enum.reverse(acc), state}

  defp take_batch(%{blocks: blocks, queue: queue} = state, count, acc) do
    case :queue.out(queue) do
      {{:value, contract_address_hash}, rest_queue} ->
        {block_number, rest_blocks} = Map.pop(blocks, contract_address_hash)

        take_batch(%{blocks: rest_blocks, queue: rest_queue}, count - 1, [{contract_address_hash, block_number} | acc])

      {:empty, _queue} ->
        {Enum.reverse(acc), state}
    end
  end

  # The maximum number of tokens whose total supply is read per tick.
  @spec batch_size() :: pos_integer()
  defp batch_size do
    Application.get_env(:indexer, __MODULE__, [])[:batch_size] || @default_batch_size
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
