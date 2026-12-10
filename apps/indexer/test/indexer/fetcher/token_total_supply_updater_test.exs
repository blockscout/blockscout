# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.TokenTotalSupplyUpdaterTest do
  use EthereumJSONRPC.Case, async: false
  use Explorer.DataCase

  import Mox

  alias Explorer.Chain.Cache.BlockNumber
  alias Explorer.Chain.Token
  alias Indexer.Fetcher.TokenTotalSupplyUpdater

  @moduletag :capture_log

  @total_supply_hex "0x0000000000000000000000000000000000000000000000000de0b6b3a7640000"

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    initial_retries = Application.get_env(:explorer, :token_functions_reader_max_retries)
    Application.put_env(:explorer, :token_functions_reader_max_retries, 1)
    on_exit(fn -> Application.put_env(:explorer, :token_functions_reader_max_retries, initial_retries) end)

    pid = start_supervised!({TokenTotalSupplyUpdater, []})

    %{pid: pid}
  end

  test "reads total supply at the mint or burn block when that block is not indexed yet", %{pid: pid} do
    token = insert(:token, total_supply: 5, total_supply_updated_at_block: nil)
    hash_string = to_string(token.contract_address_hash)
    mint_block_number = BlockNumber.get_max() + 1

    expect_total_supply(mint_block_number)

    # the same token queued twice keeps its latest block
    TokenTotalSupplyUpdater.add_tokens([{hash_string, mint_block_number - 1}])
    TokenTotalSupplyUpdater.add_tokens([{hash_string, mint_block_number}])
    send(pid, :update)
    assert_queue_empty(pid)

    reloaded = Repo.get_by!(Token, contract_address_hash: token.contract_address_hash)
    assert Decimal.equal?(reloaded.total_supply, Decimal.new(1_000_000_000_000_000_000))
    assert reloaded.total_supply_updated_at_block == mint_block_number
  end

  test "reads total supply at the latest indexed block when it is past the mint or burn block", %{pid: pid} do
    insert(:block, number: 20)
    BlockNumber.set_max(20)
    on_exit(fn -> BlockNumber.set_max(0) end)

    token = insert(:token, total_supply: 5, total_supply_updated_at_block: nil)

    expect_total_supply(20)

    TokenTotalSupplyUpdater.add_tokens([{to_string(token.contract_address_hash), 7}])
    send(pid, :update)
    assert_queue_empty(pid)

    reloaded = Repo.get_by!(Token, contract_address_hash: token.contract_address_hash)
    assert reloaded.total_supply_updated_at_block == 20
  end

  test "reads at most batch_size tokens per update, in the order they were queued", %{pid: pid} do
    set_batch_size(1)

    first_token = insert(:token, total_supply: 5, total_supply_updated_at_block: nil)
    second_token = insert(:token, total_supply: 5, total_supply_updated_at_block: nil)
    first_hash_string = to_string(first_token.contract_address_hash)
    second_hash_string = to_string(second_token.contract_address_hash)
    block_number = BlockNumber.get_max() + 1

    TokenTotalSupplyUpdater.add_tokens([{first_hash_string, block_number}, {second_hash_string, block_number}])
    # queued again with a later block: keeps its place, read at the later block
    TokenTotalSupplyUpdater.add_tokens([{first_hash_string, block_number + 1}])

    expect_total_supply(block_number + 1)
    send(pid, :update)

    assert %{blocks: %{^second_hash_string => ^block_number} = blocks, queue: queue} = :sys.get_state(pid)
    assert map_size(blocks) == 1
    assert :queue.to_list(queue) == [second_hash_string]

    assert Repo.get_by!(Token, contract_address_hash: first_token.contract_address_hash).total_supply_updated_at_block ==
             block_number + 1

    assert Repo.get_by!(Token, contract_address_hash: second_token.contract_address_hash).total_supply_updated_at_block ==
             nil

    expect_total_supply(block_number)
    send(pid, :update)
    assert_queue_empty(pid)

    assert Repo.get_by!(Token, contract_address_hash: second_token.contract_address_hash).total_supply_updated_at_block ==
             block_number
  end

  defp set_batch_size(batch_size) do
    initial_config = Application.get_env(:indexer, TokenTotalSupplyUpdater)

    Application.put_env(
      :indexer,
      TokenTotalSupplyUpdater,
      Keyword.put(initial_config || [], :batch_size, batch_size)
    )

    on_exit(fn -> Application.put_env(:indexer, TokenTotalSupplyUpdater, initial_config) end)
  end

  defp assert_queue_empty(pid) do
    assert %{blocks: blocks, queue: queue} = :sys.get_state(pid)
    assert blocks == %{}
    assert :queue.is_empty(queue)
  end

  defp expect_total_supply(block_number) do
    block_tag = EthereumJSONRPC.integer_to_quantity(block_number)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "eth_call", params: [_params, ^block_tag]}], _opts ->
      {:ok, [%{id: id, result: @total_supply_hex}]}
    end)
  end
end
