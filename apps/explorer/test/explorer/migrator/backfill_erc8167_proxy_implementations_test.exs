# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.BackfillERC8167ProxyImplementationsTest do
  use EthereumJSONRPC.Case
  use Explorer.DataCase, async: false

  import Mox

  alias Explorer.Chain.Hash
  alias Explorer.Chain.SmartContract.Proxy.ERC8167
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Explorer.Migrator.{BackfillERC8167ProxyImplementations, MigrationStatus}
  alias Explorer.Repo

  setup :verify_on_exit!
  setup :set_mox_global

  @migration_name "backfill_erc8167_proxy_implementations"
  @selectors_signature "0x6e25b978"
  @implementation_signature "0x0d741577"
  @selector <<0xA9059CBB::32>>
  @revert %{code: 3, message: "execution reverted"}

  setup do
    configuration = Application.get_env(:explorer, BackfillERC8167ProxyImplementations)

    Application.put_env(
      :explorer,
      BackfillERC8167ProxyImplementations,
      Keyword.merge(configuration || [], batch_size: 1, concurrency: 1)
    )

    on_exit(fn -> Application.put_env(:explorer, BackfillERC8167ProxyImplementations, configuration) end)
  end

  test "resolves again a cached empty row of a contract which emitted SelectorDelegated" do
    proxy_address = insert(:address, contract_code: "0x60806040")
    delegate = insert(:address, contract_code: "0x6001")
    insert_selector_delegated_log(proxy_address)
    insert_cached_row(proxy_address, [], nil)

    expect_proxy_detection(proxy_address, delegate.hash)

    run_migration()

    delegate_hash = delegate.hash

    assert %Implementation{proxy_type: :erc8167, address_hashes: [^delegate_hash]} =
             Repo.get_by(Implementation, proxy_address_hash: proxy_address.hash)
  end

  test "resolves again a cached row of another proxy type" do
    proxy_address = insert(:address, contract_code: "0x60806040")
    delegate = insert(:address, contract_code: "0x6001")
    insert_selector_delegated_log(proxy_address)
    insert_cached_row(proxy_address, [insert(:address).hash], :basic_implementation)

    expect_proxy_detection(proxy_address, delegate.hash)

    run_migration()

    delegate_hash = delegate.hash

    assert %Implementation{proxy_type: :erc8167, address_hashes: [^delegate_hash]} =
             Repo.get_by(Implementation, proxy_address_hash: proxy_address.hash)
  end

  test "leaves the rows of the contracts without the event and the already resolved rows untouched" do
    # makes the migration start, and puts the event into the first topics dictionary
    insert_selector_delegated_log(insert(:address, contract_code: "0x60806040"))

    other_address = insert(:address, contract_code: "0x60806040")
    other_implementation_hash = insert(:address).hash
    insert_cached_row(other_address, [other_implementation_hash], :eip1967)

    resolved_address = insert(:address, contract_code: "0x60806040")
    resolved_delegate_hash = insert(:address).hash
    insert_selector_delegated_log(resolved_address)
    insert_cached_row(resolved_address, [resolved_delegate_hash], :erc8167)

    # no JSON-RPC requests are expected
    run_migration()

    assert %Implementation{proxy_type: :eip1967, address_hashes: [^other_implementation_hash]} =
             Repo.get_by(Implementation, proxy_address_hash: other_address.hash)

    assert %Implementation{proxy_type: :erc8167, address_hashes: [^resolved_delegate_hash]} =
             Repo.get_by(Implementation, proxy_address_hash: resolved_address.hash)
  end

  test "keeps the cached row when the proxy detection fails" do
    proxy_address = insert(:address, contract_code: "0x60806040")
    insert_selector_delegated_log(proxy_address)
    insert_cached_row(proxy_address, [], nil)

    expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options when is_list(requests) ->
      {:error, :timeout}
    end)

    run_migration()

    assert %Implementation{proxy_type: nil, address_hashes: []} =
             Repo.get_by(Implementation, proxy_address_hash: proxy_address.hash)
  end

  test "completes without requests when the event was never emitted" do
    insert(:block)
    proxy_address = insert(:address, contract_code: "0x60806040")
    insert_cached_row(proxy_address, [], nil)

    run_migration()

    assert %Implementation{proxy_type: nil, address_hashes: []} =
             Repo.get_by(Implementation, proxy_address_hash: proxy_address.hash)
  end

  defp insert_selector_delegated_log(address) do
    block = insert(:block)

    transaction =
      :transaction
      |> insert()
      |> with_block(block)

    insert(:log,
      address: address,
      first_topic: ERC8167.selector_delegated_event(),
      transaction: transaction,
      block: block,
      block_number: block.number
    )
  end

  defp insert_cached_row(proxy_address, address_hashes, proxy_type) do
    insert(:proxy_implementation,
      proxy_address_hash: proxy_address.hash,
      proxy_type: proxy_type,
      address_hashes: address_hashes,
      names: Enum.map(address_hashes, fn _ -> nil end)
    )
  end

  # The batch of requests made for all generic proxy types, where only
  # `selectors()` is answered, and the batch of `implementation(bytes4)` calls.
  defp expect_proxy_detection(proxy_address, delegate_hash) do
    proxy_address_hash_string = to_string(proxy_address.hash)
    implementation_call_data = @implementation_signature <> Base.encode16(@selector <> <<0::224>>, case: :lower)

    EthereumJSONRPC.Mox
    |> expect(:json_rpc, fn requests, _options when is_list(requests) ->
      {:ok,
       Enum.map(requests, fn
         %{id: id, method: "eth_getStorageAt"} ->
           %{id: id, result: "0x" <> String.duplicate("00", 32)}

         %{id: id, method: "eth_call", params: [%{data: @selectors_signature}, "latest"]} ->
           %{id: id, result: "0x" <> Base.encode16(<<32::256, 1::256, @selector::binary, 0::224>>, case: :lower)}

         %{id: id, method: "eth_call"} ->
           %{id: id, error: @revert}
       end)}
    end)
    |> expect(:json_rpc, fn [
                              %{
                                id: id,
                                method: "eth_call",
                                params: [%{data: ^implementation_call_data, to: ^proxy_address_hash_string}, "latest"]
                              }
                            ],
                            _options ->
      %Hash{bytes: delegate_bytes} = delegate_hash

      {:ok, [%{id: id, result: "0x" <> Base.encode16(<<0::96, delegate_bytes::binary>>, case: :lower)}]}
    end)
  end

  defp run_migration do
    assert MigrationStatus.get_status(@migration_name) == nil

    BackfillERC8167ProxyImplementations.start_link([])

    assert wait_for_status("completed", 5_000) == "completed"
  end

  defp wait_for_status(_expected_status, timeout) when timeout <= 0, do: MigrationStatus.get_status(@migration_name)

  defp wait_for_status(expected_status, timeout) do
    case MigrationStatus.get_status(@migration_name) do
      ^expected_status ->
        expected_status

      _ ->
        Process.sleep(50)
        wait_for_status(expected_status, timeout - 50)
    end
  end
end
