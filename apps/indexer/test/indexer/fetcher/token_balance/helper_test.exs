# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.TokenBalance.HelperTest do
  use Explorer.DataCase

  alias Explorer.Chain.Hash
  alias Indexer.Fetcher.TokenBalance.Current, as: TokenBalanceCurrent
  alias Indexer.Fetcher.TokenBalance.Helper
  alias Indexer.Fetcher.TokenBalance.Historical, as: TokenBalanceHistorical

  defmodule BufferStub do
    @moduledoc """
    Stands in for the `Indexer.BufferedTask` process of a token balance fetcher
    and forwards the entries it is asked to buffer to the test process.
    """

    use GenServer

    def start_link({name, test_pid}), do: GenServer.start_link(__MODULE__, test_pid, name: name)

    @impl GenServer
    def init(test_pid), do: {:ok, test_pid}

    @impl GenServer
    def handle_call({:buffer, entries, front?}, _from, test_pid) do
      send(test_pid, {:buffered, entries, front?})
      {:reply, :ok, test_pid}
    end
  end

  describe "async_fetch/3" do
    for fetcher <- [TokenBalanceHistorical, TokenBalanceCurrent] do
      test "does not buffer ERC-7984 token balances for #{inspect(fetcher)}" do
        fetcher = unquote(fetcher)
        start_supervised!({BufferStub, {fetcher, self()}})

        erc_20_balance = token_balance_params("ERC-20", 100)
        erc_7984_balance = token_balance_params("ERC-7984", 101)

        assert :ok = Helper.async_fetch(fetcher, [erc_7984_balance, erc_20_balance], true)

        %Hash{bytes: address_hash_bytes} = erc_20_balance.address_hash
        %Hash{bytes: token_contract_address_hash_bytes} = erc_20_balance.token_contract_address_hash

        assert_receive {:buffered, [{^address_hash_bytes, ^token_contract_address_hash_bytes, 100, "ERC-20", nil, 0}],
                        true}
      end

      test "buffers nothing for #{inspect(fetcher)} when all token balances are ERC-7984" do
        fetcher = unquote(fetcher)
        start_supervised!({BufferStub, {fetcher, self()}})

        assert :ok = Helper.async_fetch(fetcher, [token_balance_params("ERC-7984", 100)], false)

        assert_receive {:buffered, [], false}
      end
    end
  end

  defp token_balance_params(token_type, block_number) do
    %{
      address_hash: build(:address).hash,
      token_contract_address_hash: build(:address).hash,
      block_number: block_number,
      token_type: token_type,
      token_id: nil
    }
  end
end
