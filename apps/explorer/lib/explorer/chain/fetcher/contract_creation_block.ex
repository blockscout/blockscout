# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Fetcher.ContractCreationBlock do
  @moduledoc """
  Finds the block in which a contract was created using a binary search over
  `eth_getTransactionCount`.

  A contract gets nonce 1 in the block where it is created (EIP-161) and its
  nonce never decreases after that, so the creation block is the first block
  where the address has a nonce.

  The search only relies on the JSON RPC node, so it works for contracts whose
  creation is not (yet) indexed.
  """

  require Logger

  import EthereumJSONRPC, only: [integer_to_quantity: 1, json_rpc: 2, quantity_to_integer: 1]

  alias EthereumJSONRPC.Nonce
  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.Chain.Hash

  @default_max_retries 5
  @default_retry_delay_ms 1_000

  @doc """
  Finds the creation block number of the contract at `address_hash`.

  ## Options

    * `:max_block_number` - right bound of the search (default: `Explorer.Chain.Cache.BlockNumber.get_max/0`).
    * `:max_retries` - number of retries after a JSON RPC error, shared by all the requests of the search
      (default: `#{@default_max_retries}`).
    * `:retry_delay_ms` - pause between retries (default: `#{@default_retry_delay_ms}`).
    * `:json_rpc_named_arguments` - JSON RPC connection (default: `Application.get_env(:explorer, :json_rpc_named_arguments)`).

  ## Returns

    * `{:ok, block_number}` - the first block where the address has a nonce.
    * `{:error, :genesis}` - the address already has a nonce at block 0 (e.g. it is allocated in genesis),
      so there is no creation block.
    * `{:error, :not_found}` - the address has no nonce at the max block: it was created later, or it got
      no nonce at creation (e.g. it is allocated in genesis without a nonce, or created before EIP-161).
    * `{:error, :max_retries}` - the JSON RPC node kept failing.
  """
  @spec find(Hash.Address.t() | binary(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :genesis | :not_found | :max_retries}
  def find(address_hash, opts \\ []) do
    max_block_number = Keyword.get_lazy(opts, :max_block_number, fn -> BlockNumber.get_max() end)

    context = %{
      address: to_string(address_hash),
      retry_delay_ms: Keyword.get(opts, :retry_delay_ms, @default_retry_delay_ms),
      json_rpc_named_arguments:
        Keyword.get_lazy(opts, :json_rpc_named_arguments, fn ->
          Application.get_env(:explorer, :json_rpc_named_arguments)
        end)
    }

    block_ranges = %{left: 0, right: max_block_number, max: max_block_number}

    search(block_ranges, context, Keyword.get(opts, :max_retries, @default_max_retries))
  end

  # The search keeps the creation block within left..right.
  defp search(%{left: left, right: right} = block_ranges, context, retries_left) when left < right do
    middle = div(left + right, 2)

    case fetch_nonce(context, middle, retries_left) do
      {:ok, 0, retries_left} ->
        search(%{block_ranges | left: middle + 1}, context, retries_left)

      {:ok, _nonce, retries_left} ->
        search(%{block_ranges | right: middle}, context, retries_left)

      :error ->
        {:error, :max_retries}
    end
  end

  # The address already has a nonce at block 0 (e.g. it is allocated in genesis), so there is no creation block
  defp search(%{left: 0, right: 0}, _context, _retries_left), do: {:error, :genesis}

  # The search has narrowed down to the max block without querying it. Without a nonce there the address was created
  # later, or it got no nonce at creation (e.g. it is allocated in genesis without a nonce, or created before EIP-161).
  defp search(%{right: block_number, max: block_number}, context, retries_left) do
    case fetch_nonce(context, block_number, retries_left) do
      {:ok, 0, _retries_left} -> {:error, :not_found}
      {:ok, _nonce, _retries_left} -> {:ok, block_number}
      :error -> {:error, :max_retries}
    end
  end

  defp search(%{left: block_number}, _context, _retries_left), do: {:ok, block_number}

  defp fetch_nonce(context, block_number, retries_left) do
    params = %{block_quantity: integer_to_quantity(block_number), address: context.address}

    case params
         |> Map.merge(%{id: 0})
         |> Nonce.request()
         |> json_rpc(context.json_rpc_named_arguments) do
      {:ok, response} ->
        case quantity_to_integer(response) do
          nonce when is_integer(nonce) ->
            {:ok, nonce, retries_left}

          nil ->
            Logger.error("Error while fetching 'eth_getTransactionCount' for address #{context.address}")
            retry_fetch_nonce(context, block_number, retries_left)
        end

      {:error, reason} ->
        Logger.error(
          "Error while fetching 'eth_getTransactionCount' for address #{context.address}: #{inspect(reason)}"
        )

        retry_fetch_nonce(context, block_number, retries_left)
    end
  end

  defp retry_fetch_nonce(context, _block_number, 0) do
    Logger.error("Reached max retry attempts for 'eth_getTransactionCount' for address #{context.address}")

    :error
  end

  defp retry_fetch_nonce(context, block_number, retries_left) do
    :timer.sleep(context.retry_delay_ms)
    fetch_nonce(context, block_number, retries_left - 1)
  end
end
