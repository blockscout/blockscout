# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Transform.MintTransfers do
  @moduledoc """
  Helper functions to parse addresses from mint transfers.

  On Gnosis chain, native coins bridged from another network are minted by the
  block reward contract, which emits
  `AddedReceiver(uint256 amount, address indexed receiver, address indexed bridge)`.
  There is no transaction or internal transaction that touches the receiver, so
  the `receiver` and `bridge` addresses are taken from the log. Otherwise, those
  addresses may not be indexed.

  The logs are parsed only for the `ethereum-gnosis` chain identity (see
  `ConfigHelper.chain_identity/0`). For any other chain identity the result is
  always empty.
  """

  require Logger

  use Utils.RuntimeEnvHelper, chain_identity: [:explorer, :chain_identity]

  # 32-byte topic which holds an address: 12 zero bytes followed by 20 bytes of the address
  @address_topic_prefix "0x000000000000000000000000"

  @bridge_hash "0x3c798bbcf33115b42c728b8504cff11dd58736e9fa789f1cda2738db7d696b2a"

  @doc """
  Parses logs to find mint transfers.

  The log is matched by its first topic only, so it can be emitted by any
  contract. A matching log, which doesn't have both address topics in the
  expected format, is skipped.

  ## Parameters
  - `logs`: The list of log params of the fetched blocks.

  ## Returns
  - A map with the `:mint_transfers` key, which holds the list of
    `%{from_address_hash, to_address_hash, block_number}` maps in the order of
    the given logs. The list is empty when the chain identity is not
    `{:ethereum, :gnosis}`.

  ## Examples

  With the `ethereum-gnosis` chain identity:

      Indexer.Transform.MintTransfers.parse([
        %{
          address_hash: "0x867305d19606aadba405ce534e303d0e225f9556",
          block_number: 137_194,
          data: "0x0000000000000000000000000000000000000000000000001bc16d674ec80000",
          first_topic: "0x3c798bbcf33115b42c728b8504cff11dd58736e9fa789f1cda2738db7d696b2a",
          fourth_topic: nil,
          index: 1,
          second_topic: "0x0000000000000000000000009a4a90e2732f3fa4087b0bb4bf85c76d14833df1",
          third_topic: "0x0000000000000000000000007301cfa0e1756b71869e93d4e4dca5c7d0eb0aa6",
          transaction_hash: "0x1d5066d30ff3404a9306733136103ac2b0b989951c38df637f464f3667f8d4ee"
        }
      ])
      #=> %{
      #=>   mint_transfers: [
      #=>     %{
      #=>       block_number: 137194,
      #=>       from_address_hash: "0x7301cfa0e1756b71869e93d4e4dca5c7d0eb0aa6",
      #=>       to_address_hash: "0x9a4a90e2732f3fa4087b0bb4bf85c76d14833df1"
      #=>     }
      #=>   ]
      #=> }

  """
  @spec parse([map()]) :: %{
          mint_transfers: [
            %{from_address_hash: String.t(), to_address_hash: String.t(), block_number: non_neg_integer()}
          ]
        }
  def parse(logs) do
    if chain_identity() == {:ethereum, :gnosis} do
      %{mint_transfers: Enum.flat_map(logs, &parse_log/1)}
    else
      %{mint_transfers: []}
    end
  end

  defp parse_log(%{first_topic: @bridge_hash} = log) do
    case parse_params(log) do
      {:ok, params} ->
        [params]

      :error ->
        Logger.debug(fn ->
          "Skipping mint transfer log with unexpected topics: transaction #{inspect(log[:transaction_hash])}, log index #{inspect(log[:index])}"
        end)

        []
    end
  end

  defp parse_log(_log), do: []

  defp parse_params(%{second_topic: second_topic, third_topic: third_topic, block_number: block_number}) do
    with {:ok, to_address_hash} <- truncate_address_hash(second_topic),
         {:ok, from_address_hash} <- truncate_address_hash(third_topic) do
      {:ok,
       %{
         to_address_hash: to_address_hash,
         from_address_hash: from_address_hash,
         block_number: block_number
       }}
    end
  end

  defp parse_params(_log), do: :error

  defp truncate_address_hash(@address_topic_prefix <> <<truncated_hash::binary-size(40)>>) do
    {:ok, "0x#{truncated_hash}"}
  end

  defp truncate_address_hash(_topic), do: :error
end
