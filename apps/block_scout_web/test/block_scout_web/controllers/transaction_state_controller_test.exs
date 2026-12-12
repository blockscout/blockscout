# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.TransactionStateControllerTest do
  use BlockScoutWeb.ConnCase

  import Mox

  import BlockScoutWeb.Routers.WebRouter.Helpers, only: [transaction_state_path: 3]
  import BlockScoutWeb.WeiHelper, only: [format_wei_value: 2]
  import EthereumJSONRPC, only: [integer_to_quantity: 1]
  alias Explorer.Chain.{InternalTransaction, Wei}
  alias Indexer.Fetcher.CoinBalance.Catchup, as: CoinBalanceCatchup
  alias Explorer.Chain.Cache.Counters.AverageBlockTime

  setup :set_mox_global

  setup :verify_on_exit!

  setup do
    mocked_json_rpc_named_arguments = [
      transport: EthereumJSONRPC.Mox,
      transport_options: []
    ]

    start_supervised!({Task.Supervisor, name: Indexer.TaskSupervisor})
    start_supervised!(AverageBlockTime)

    configuration = Application.get_env(:indexer, Indexer.Fetcher.OnDemand.CoinBalance.Supervisor)
    Application.put_env(:indexer, Indexer.Fetcher.OnDemand.CoinBalance.Supervisor, disabled?: false)

    Application.put_env(:explorer, AverageBlockTime, enabled: true, cache_period: 1_800_000)

    Indexer.Fetcher.OnDemand.CoinBalance.Supervisor.Case.start_supervised!(
      json_rpc_named_arguments: mocked_json_rpc_named_arguments
    )

    on_exit(fn ->
      Application.put_env(:indexer, Indexer.Fetcher.OnDemand.CoinBalance.Supervisor, configuration)
      Application.put_env(:explorer, AverageBlockTime, enabled: false, cache_period: 1_800_000)
    end)
  end

  describe "GET index/3" do
    test "loads existing transaction", %{conn: conn} do
      transaction = insert(:transaction)
      conn = get(conn, transaction_state_path(conn, :index, transaction.hash))

      assert html_response(conn, 200)
    end

    test "with missing transaction", %{conn: conn} do
      hash = transaction_hash()
      conn = get(conn, transaction_state_path(BlockScoutWeb.Endpoint, :index, hash))

      assert html_response(conn, 404)
    end

    test "with invalid transaction hash", %{conn: conn} do
      conn = get(conn, transaction_state_path(BlockScoutWeb.Endpoint, :index, "nope"))

      assert html_response(conn, 422)
    end

    test "with duplicated from, to or miner fields", %{conn: conn} do
      address = insert(:address)
      to_address = insert(:address)
      insert(:block)
      block = insert(:block, miner: address)

      insert(:fetched_balance,
        address_hash: address.hash,
        value: 1_000_000,
        block_number: block.number - 1
      )

      insert(:fetched_balance,
        address_hash: to_address.hash,
        value: 1_000_000,
        block_number: block.number - 1
      )

      transaction =
        insert(:transaction, from_address: address, to_address: to_address) |> with_block(block, status: :ok)

      conn = get(conn, transaction_state_path(conn, :index, transaction), %{type: "JSON"})
      {:ok, %{"items" => items}} = conn.resp_body |> Utils.JSON.decode()

      assert(items |> Enum.filter(fn item -> item != nil end) |> length() == 2)
    end

    test "returns state changes for the transaction with contract creation", %{conn: conn} do
      block = insert(:block)

      contract_address = insert(:contract_address)

      transaction =
        :transaction
        |> insert(to_address: nil)
        |> with_contract_creation(contract_address)
        |> with_block(insert(:block))

      insert(:fetched_balance,
        address_hash: transaction.from_address_hash,
        value: 1_000_000,
        block_number: block.number
      )

      insert(:fetched_balance,
        address_hash: transaction.block.miner_hash,
        value: 1_000_000,
        block_number: block.number
      )

      conn = get(conn, transaction_state_path(conn, :index, transaction), %{type: "JSON"})
      {:ok, %{"items" => items}} = conn.resp_body |> Utils.JSON.decode()

      assert(items |> Enum.filter(fn item -> item != nil end) |> length() == 2)
    end

    test "returns fetched state changes for the transaction with token transfer", %{conn: conn} do
      block = insert(:block)
      address_a = insert(:address)
      address_b = insert(:address)
      token = insert(:token, type: "ERC-20")

      insert(:fetched_balance,
        address_hash: address_a.hash,
        value: 1_000_000_000_000_000_000,
        block_number: block.number
      )

      insert(:fetched_balance,
        address_hash: address_b.hash,
        value: 2_000_000_000_000_000_000,
        block_number: block.number
      )

      transaction =
        :transaction
        |> insert(from_address: address_a, to_address: address_b, value: 1000)
        |> with_block(status: :ok)

      insert(:fetched_balance,
        address_hash: transaction.block.miner_hash,
        value: 2_500_000,
        block_number: block.number
      )

      token_transfer =
        insert(:token_transfer,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          token: token,
          token_contract_address: token.contract_address
        )

      insert(
        :token_balance,
        address: token_transfer.from_address,
        token: token,
        token_contract_address_hash: token.contract_address_hash,
        value: 3_000_000,
        block_number: block.number
      )

      insert(
        :token_balance,
        address: token_transfer.to_address,
        token: token,
        token_contract_address_hash: token.contract_address_hash,
        value: 1000,
        block_number: block.number
      )

      # to check if we can display transaction overview
      get(conn, transaction_state_path(conn, :index, transaction))
      conn = get(conn, transaction_state_path(conn, :index, transaction), %{type: "JSON"})

      {:ok, %{"items" => items}} = conn.resp_body |> Utils.JSON.decode()
      full_text = Enum.join(items)

      assert(String.contains?(full_text, format_wei_value(%Wei{value: Decimal.new(1, 1, 18)}, :ether)))

      assert(String.contains?(full_text, format_wei_value(%Wei{value: Decimal.new(1, 2, 18)}, :ether)))

      assert(length(items) == 5)
    end

    test "fetch coin balances if needed", %{conn: conn} do
      json_rpc_named_arguments = Application.fetch_env!(:indexer, :json_rpc_named_arguments)
      CoinBalanceCatchup.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)

      EthereumJSONRPC.Mox
      |> stub(:json_rpc, fn
        [%{id: id, method: "eth_getBalance", params: _}], _options ->
          {:ok, [%{id: id, result: integer_to_quantity(123)}]}

        [%{id: id, method: "eth_getBlockByNumber", params: _}], _options ->
          {:ok,
           [
             %{
               id: id,
               jsonrpc: "2.0",
               result: %{
                 "author" => "0x0000000000000000000000000000000000000000",
                 "difficulty" => "0x20000",
                 "extraData" => "0x",
                 "gasLimit" => "0x663be0",
                 "gasUsed" => "0x0",
                 "hash" => "0x5b28c1bfd3a15230c9a46b399cd0f9a6920d432e85381cc6a140b06e8410112f",
                 "logsBloom" =>
                   "0x00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000",
                 "miner" => "0x0000000000000000000000000000000000000000",
                 "number" => integer_to_quantity(1),
                 "parentHash" => "0x0000000000000000000000000000000000000000000000000000000000000000",
                 "receiptsRoot" => "0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421",
                 "sealFields" => [
                   "0x80",
                   "0xb8410000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
                 ],
                 "sha3Uncles" => "0x1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347",
                 "signature" =>
                   "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000",
                 "size" => "0x215",
                 "stateRoot" => "0xfad4af258fd11939fae0c6c6eec9d340b1caac0b0196fd9a1bc3f489c5bf00b3",
                 "step" => "0",
                 "timestamp" => "0x0",
                 "totalDifficulty" => "0x20000",
                 "transactions" => [],
                 "transactionsRoot" => "0x56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421",
                 "uncles" => []
               }
             }
           ]}
      end)

      insert(:block)
      insert(:block)
      address_a = insert(:address)
      address_b = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: address_a, to_address: address_b, value: 1000)
        |> with_block(status: :ok)

      conn = get(conn, transaction_state_path(conn, :index, transaction), %{type: "JSON"})

      {:ok, %{"items" => items}} = conn.resp_body |> Utils.JSON.decode()
      full_text = Enum.join(items)

      assert(length(items) == 3)
      assert(String.contains?(full_text, format_wei_value(Wei.zero(), :ether)))

      1 |> :timer.seconds() |> :timer.sleep()
      conn = get(conn, transaction_state_path(conn, :index, transaction), %{type: "JSON"})
      {:ok, %{"items" => items}} = conn.resp_body |> Utils.JSON.decode()
      full_text = Enum.join(items)
      assert(String.contains?(full_text, format_wei_value(%Wei{value: Decimal.new(123)}, :ether)))
      assert(length(items) == 3)
    end

    # `EthereumJSONRPC.RSK` and `EthereumJSONRPC.Filecoin` variants trace blocks with `trace_block`
    if Application.compile_env(:explorer, :chain_type) not in [:rsk, :filecoin] do
      test "returns an error when the node fails to trace the block with the internal transactions storage disabled",
           %{conn: conn} do
        initial_config = Application.get_env(:explorer, InternalTransaction)
        initial_geth_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)

        Application.put_env(
          :explorer,
          InternalTransaction,
          Keyword.merge(initial_config || [], storage_disabled?: true)
        )

        Application.put_env(
          :ethereum_jsonrpc,
          EthereumJSONRPC.Geth,
          Keyword.merge(initial_geth_config || [], tracer: "call_tracer", block_traceable?: true)
        )

        on_exit(fn ->
          Application.put_env(:explorer, InternalTransaction, initial_config)
          Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, initial_geth_config)
        end)

        transaction = :transaction |> insert() |> with_block(status: :ok)

        expect(EthereumJSONRPC.Mox, :json_rpc, fn [%{id: id, method: "debug_traceBlockByNumber"}], _ ->
          {:ok, [%{id: id, error: %{code: -32_000, message: "tracing failed"}}]}
        end)

        conn = get(conn, transaction_state_path(conn, :index, transaction), %{type: "JSON"})

        assert json_response(conn, 500) == %{
                 "error" => "Failed to fetch internal transactions of block #{transaction.block_number} from the node"
               }
      end
    end
  end
end
