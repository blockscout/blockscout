# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.InternalTransactionTest do
  use EthereumJSONRPC.Case, async: false
  use Explorer.DataCase

  use Utils.CompileTimeEnvHelper,
    chain_identity: [:explorer, :chain_identity]

  import Mox

  alias Explorer.{Chain, Repo}
  alias Explorer.Chain.{PendingBlockOperation, PendingTransactionOperation}
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Indexer.Fetcher.CoinBalance.Catchup, as: CoinBalanceCatchup
  alias Indexer.Fetcher.{InternalTransaction, PendingTransaction}

  # MUST use global mode because we aren't guaranteed to get PendingTransactionFetcher's pid back fast enough to `allow`
  # it to use expectations and stubs from test's pid.
  setup :set_mox_global

  setup :verify_on_exit!

  setup do
    config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
    Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, Keyword.put(config, :block_traceable?, true))

    # The block factory sequence starts at 0, so whichever test inserts the first block of a run
    # would hit the genesis check in `InternalTransaction.run/2` and issue an unexpected block
    # fetch. Point the check at a block number no test uses.
    trace_first_block = Application.get_env(:indexer, :trace_first_block)
    Application.put_env(:indexer, :trace_first_block, -1)

    on_exit(fn ->
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, config)
      Application.put_env(:indexer, :trace_first_block, trace_first_block)
    end)
  end

  @moduletag [capture_log: true, no_geth: true]

  describe "import_timeout/0" do
    setup do
      initial_env = Application.get_env(:indexer, InternalTransaction)

      on_exit(fn -> Application.put_env(:indexer, InternalTransaction, initial_env) end)

      %{initial_env: initial_env || []}
    end

    test "defaults to a finite timeout when not configured", %{initial_env: initial_env} do
      Application.put_env(:indexer, InternalTransaction, Keyword.delete(initial_env, :import_timeout))

      timeout = InternalTransaction.import_timeout()

      assert is_integer(timeout) and timeout > 0
    end

    test "returns the configured timeout", %{initial_env: initial_env} do
      Application.put_env(:indexer, InternalTransaction, Keyword.put(initial_env, :import_timeout, 90_000))

      assert InternalTransaction.import_timeout() == 90_000
    end

    test "0 disables the timeout", %{initial_env: initial_env} do
      Application.put_env(:indexer, InternalTransaction, Keyword.put(initial_env, :import_timeout, 0))

      assert InternalTransaction.import_timeout() == :infinity
    end
  end

  test "does not try to fetch pending transactions from Indexer.Fetcher.PendingTransaction", %{
    json_rpc_named_arguments: json_rpc_named_arguments
  } do
    if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
      case Keyword.fetch!(json_rpc_named_arguments, :variant) do
        EthereumJSONRPC.Nethermind ->
          EthereumJSONRPC.Mox
          |> expect(:json_rpc, fn _json, _options ->
            {:ok,
             [
               %{
                 "blockHash" => nil,
                 "blockNumber" => nil,
                 "chainId" => "0x4d",
                 "condition" => nil,
                 "creates" => "0xffc87239eb0267bc3ca2cd51d12fbf278e02ccb4",
                 "from" => "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
                 "gas" => "0x47b760",
                 "gasPrice" => "0x174876e800",
                 "hash" => "0x3a3eb134e6792ce9403ea4188e5e79693de9e4c94e499db132be086400da79e6",
                 "input" =>
                   "0x6060604052341561000f57600080fd5b336000806101000a81548173ffffffffffffffffffffffffffffffffffffffff021916908373ffffffffffffffffffffffffffffffffffffffff1602179055506102db8061005e6000396000f300606060405260043610610062576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff1680630900f01014610067578063445df0ac146100a05780638da5cb5b146100c9578063fdacd5761461011e575b600080fd5b341561007257600080fd5b61009e600480803573ffffffffffffffffffffffffffffffffffffffff16906020019091905050610141565b005b34156100ab57600080fd5b6100b3610224565b6040518082815260200191505060405180910390f35b34156100d457600080fd5b6100dc61022a565b604051808273ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff16815260200191505060405180910390f35b341561012957600080fd5b61013f600480803590602001909190505061024f565b005b60008060009054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff161415610220578190508073ffffffffffffffffffffffffffffffffffffffff1663fdacd5766001546040518263ffffffff167c010000000000000000000000000000000000000000000000000000000002815260040180828152602001915050600060405180830381600087803b151561020b57600080fd5b6102c65a03f1151561021c57600080fd5b5050505b5050565b60015481565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1681565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff1614156102ac57806001819055505b505600a165627a7a72305820a9c628775efbfbc17477a472413c01ee9b33881f550c59d21bee9928835c854b0029",
                 "nonce" => "0x0",
                 "publicKey" =>
                   "0xe5d196ad4ceada719d9e592f7166d0c75700f6eab2e3c3de34ba751ea786527cb3f6eb96ad9fdfdb9989ff572df50f1c42ef800af9c5207a38b929aff969b5c9",
                 "r" => "0xad3733df250c87556335ffe46c23e34dbaffde93097ef92f52c88632a40f0c75",
                 "raw" =>
                   "0xf9038d8085174876e8008347b7608080b903396060604052341561000f57600080fd5b336000806101000a81548173ffffffffffffffffffffffffffffffffffffffff021916908373ffffffffffffffffffffffffffffffffffffffff1602179055506102db8061005e6000396000f300606060405260043610610062576000357c0100000000000000000000000000000000000000000000000000000000900463ffffffff1680630900f01014610067578063445df0ac146100a05780638da5cb5b146100c9578063fdacd5761461011e575b600080fd5b341561007257600080fd5b61009e600480803573ffffffffffffffffffffffffffffffffffffffff16906020019091905050610141565b005b34156100ab57600080fd5b6100b3610224565b6040518082815260200191505060405180910390f35b34156100d457600080fd5b6100dc61022a565b604051808273ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff16815260200191505060405180910390f35b341561012957600080fd5b61013f600480803590602001909190505061024f565b005b60008060009054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff161415610220578190508073ffffffffffffffffffffffffffffffffffffffff1663fdacd5766001546040518263ffffffff167c010000000000000000000000000000000000000000000000000000000002815260040180828152602001915050600060405180830381600087803b151561020b57600080fd5b6102c65a03f1151561021c57600080fd5b5050505b5050565b60015481565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1681565b6000809054906101000a900473ffffffffffffffffffffffffffffffffffffffff1673ffffffffffffffffffffffffffffffffffffffff163373ffffffffffffffffffffffffffffffffffffffff1614156102ac57806001819055505b505600a165627a7a72305820a9c628775efbfbc17477a472413c01ee9b33881f550c59d21bee9928835c854b002981bda0ad3733df250c87556335ffe46c23e34dbaffde93097ef92f52c88632a40f0c75a072caddc0371451a58de2ca6ab64e0f586ccdb9465ff54e1c82564940e89291e3",
                 "s" => "0x72caddc0371451a58de2ca6ab64e0f586ccdb9465ff54e1c82564940e89291e3",
                 "standardV" => "0x0",
                 "to" => nil,
                 "transactionIndex" => nil,
                 "v" => "0xbd",
                 "value" => "0x0"
               }
             ]}
          end)
          |> stub(:json_rpc, fn _json, _options ->
            {:ok, []}
          end)

        variant_name ->
          raise ArgumentError, "Unsupported variant name (#{variant_name})"
      end
    end

    CoinBalanceCatchup.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)
    PendingTransaction.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)
    start_token_balance_fetcher(json_rpc_named_arguments)

    wait_for_results(
      fn ->
        Repo.one!(from(transaction in Explorer.Chain.Transaction, where: is_nil(transaction.block_hash), limit: 1))
      end,
      60
    )

    hash_strings =
      InternalTransaction.init([], fn hash_string, acc -> [hash_string | acc] end, json_rpc_named_arguments)

    assert :ok = InternalTransaction.run(hash_strings, json_rpc_named_arguments)
  end

  @tag :no_geth
  test "marks a block indexed even if no internal transactions are fetched", %{
    json_rpc_named_arguments: json_rpc_named_arguments
  } do
    if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
      case Keyword.fetch!(json_rpc_named_arguments, :variant) do
        EthereumJSONRPC.Nethermind ->
          EthereumJSONRPC.Mox
          |> expect(:json_rpc, fn [%{id: id}], _options ->
            {:ok,
             [
               %{
                 id: id,
                 result: []
               }
             ]}
          end)

        variant_name ->
          raise ArgumentError, "Unsupported variant name (#{variant_name})"
      end
    end

    block_number = 1_000_006
    block = insert(:block, number: block_number)
    insert(:pending_block_operation, block_hash: block.hash, block_number: block.number)

    start_token_balance_fetcher(json_rpc_named_arguments)

    assert :ok = InternalTransaction.run([block_number], json_rpc_named_arguments)

    assert InternalTransaction.init(
             [],
             fn block_number, acc -> [block_number | acc] end,
             json_rpc_named_arguments
           ) == []
  end

  describe "init/2" do
    setup do
      initial_env = Application.get_env(:indexer, Indexer.Fetcher.InternalTransaction)

      on_exit(fn ->
        Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction, initial_env)
      end)
    end

    test "buffers blocks with unfetched internal transactions", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      Application.put_env(:indexer, Indexer.Fetcher.InternalTransaction, disabled?: false)
      block = insert(:block)
      insert(:pending_block_operation, block_hash: block.hash, block_number: block.number)

      assert InternalTransaction.init(
               [],
               fn block_number, acc -> [block_number | acc] end,
               json_rpc_named_arguments
             ) == [block.number]
    end

    @tag :no_geth
    test "does not buffer blocks with fetched internal transactions", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      insert(:block)

      assert InternalTransaction.init(
               [],
               fn block_number, acc -> [block_number | acc] end,
               json_rpc_named_arguments
             ) == []
    end
  end

  describe "run/2" do
    test "handles empty block numbers", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
        case Keyword.fetch!(json_rpc_named_arguments, :variant) do
          EthereumJSONRPC.Nethermind ->
            EthereumJSONRPC.Mox
            |> expect(:json_rpc, fn [%{id: id}], _options ->
              {:ok,
               [
                 %{
                   id: id,
                   result: []
                 }
               ]}
            end)

          EthereumJSONRPC.Geth ->
            # do nothing, this block has no transactions, so Geth shouldn't query
            :ok

          variant_name ->
            raise ArgumentError, "Unsupported variant name (#{variant_name})"
        end
      end

      block = insert(:block)
      block_hash = block.hash
      insert(:pending_block_operation, block_hash: block_hash, block_number: block.number)

      start_token_balance_fetcher(json_rpc_named_arguments)

      assert %{block_hash: block_hash} = Repo.get(PendingBlockOperation, block_hash)

      assert :ok == InternalTransaction.run([block.number], json_rpc_named_arguments)

      assert nil == Repo.get(PendingBlockOperation, block_hash)
    end

    test "handles blocks with transactions correctly", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      block = insert(:block)
      transaction = insert(:transaction) |> with_block(block)
      block_hash = block.hash
      block_number = block.number
      insert(:pending_block_operation, block_hash: block_hash, block_number: block_number)

      if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
        case Keyword.fetch!(json_rpc_named_arguments, :variant) do
          EthereumJSONRPC.Nethermind ->
            EthereumJSONRPC.Mox
            |> expect(:json_rpc, fn [%{id: id, method: "trace_replayBlockTransactions"}], _options ->
              {:ok,
               [
                 %{
                   id: id,
                   result: [
                     %{
                       "output" => "0x",
                       "stateDiff" => nil,
                       "trace" => [
                         %{
                           "action" => %{
                             "callType" => "call",
                             "from" => "0xa931c862e662134b85e4dc4baf5c70cc9ba74db4",
                             "gas" => "0x8600",
                             "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
                             "to" => "0x1469b17ebf82fedf56f04109e5207bdc4554288c",
                             "value" => "0x174876e800"
                           },
                           "result" => %{"gasUsed" => "0x7d37", "output" => "0x"},
                           "subtraces" => 1,
                           "traceAddress" => [],
                           "type" => "call"
                         },
                         %{
                           "action" => %{
                             "callType" => "call",
                             "from" => "0xb37b428a7ddee91f39b26d79d23dc1c89e3e12a7",
                             "gas" => "0x32dcf",
                             "input" => "0x42dad49e",
                             "to" => "0xee4019030fb5c2b68c42105552c6268d56c6cbfe",
                             "value" => "0x0"
                           },
                           "result" => %{
                             "gasUsed" => "0xb08",
                             "output" => "0x"
                           },
                           "subtraces" => 0,
                           "traceAddress" => [0],
                           "type" => "call"
                         }
                       ],
                       "transactionHash" => transaction.hash,
                       "vmTrace" => nil
                     }
                   ]
                 }
               ]}
            end)

          EthereumJSONRPC.Geth ->
            EthereumJSONRPC.Mox
            |> expect(:json_rpc, fn [%{id: id, method: "debug_traceTransaction"}], _options ->
              {:ok,
               [
                 %{
                   id: id,
                   result: [
                     %{
                       "blockNumber" => block.number,
                       "transactionIndex" => 0,
                       "transactionHash" => transaction.hash,
                       "index" => 0,
                       "traceAddress" => [],
                       "type" => "call",
                       "callType" => "call",
                       "from" => "0xa931c862e662134b85e4dc4baf5c70cc9ba74db4",
                       "to" => "0x1469b17ebf82fedf56f04109e5207bdc4554288c",
                       "gas" => "0x8600",
                       "gasUsed" => "0x7d37",
                       "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
                       "output" => "0x",
                       "value" => "0x174876e800"
                     }
                   ]
                 }
               ]}
            end)

          variant_name ->
            raise ArgumentError, "Unsupported variant name (#{variant_name})"
        end
      end

      CoinBalanceCatchup.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)
      start_token_balance_fetcher(json_rpc_named_arguments)

      assert %{block_hash: block_hash} = Repo.get(PendingBlockOperation, block_hash)

      assert :ok == InternalTransaction.run([block.number], json_rpc_named_arguments)

      assert nil == Repo.get(PendingBlockOperation, block_hash)

      assert Repo.exists?(from(i in Chain.InternalTransaction, where: i.block_number == ^block_number))
    end

    test "does not touch existing participant addresses but still stores created contracts", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      block = insert(:block)
      transaction = insert(:transaction) |> with_block(block)
      block_hash = block.hash
      block_number = block.number
      insert(:pending_block_operation, block_hash: block_hash, block_number: block_number)

      # a participant that already exists with an older balance snapshot must not be upserted
      # (bumping its block number row-locks hot addresses from every concurrent batch)
      %Chain.Address{hash: participant_hash} =
        insert(:address, fetched_coin_balance: 100, fetched_coin_balance_block_number: block_number - 10)

      # a contract created in this block whose address already exists (e.g. a pre-funded CREATE2
      # wallet) must still receive its code
      %Chain.Address{hash: created_contract_hash} =
        insert(:address, fetched_coin_balance_block_number: block_number - 10)

      new_participant_hash_string = "0x1469b17ebf82fedf56f04109e5207bdc4554288c"

      # the created contract is an EIP-1167 proxy, as the contracts created by factories often are
      created_contract_code =
        "0x363d3d373d3d3d363d73" <>
          String.trim_leading(to_string(participant_hash), "0x") <> "5af43d82803e903d91602b57fd5bf3"

      if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
        case Keyword.fetch!(json_rpc_named_arguments, :variant) do
          EthereumJSONRPC.Nethermind ->
            EthereumJSONRPC.Mox
            |> expect(:json_rpc, fn [%{id: id, method: "trace_replayBlockTransactions"}], _options ->
              {:ok,
               [
                 %{
                   id: id,
                   result: [
                     %{
                       "output" => "0x",
                       "stateDiff" => nil,
                       "trace" => [
                         %{
                           "action" => %{
                             "callType" => "call",
                             "from" => to_string(participant_hash),
                             "gas" => "0x8600",
                             "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
                             "to" => new_participant_hash_string,
                             "value" => "0x174876e800"
                           },
                           "result" => %{"gasUsed" => "0x7d37", "output" => "0x"},
                           "subtraces" => 1,
                           "traceAddress" => [],
                           "type" => "call"
                         },
                         %{
                           "action" => %{
                             "from" => to_string(participant_hash),
                             "gas" => "0x32dcf",
                             "init" => created_contract_code,
                             "value" => "0x0"
                           },
                           "result" => %{
                             "address" => to_string(created_contract_hash),
                             "code" => created_contract_code,
                             "gasUsed" => "0xb08"
                           },
                           "subtraces" => 0,
                           "traceAddress" => [0],
                           "type" => "create"
                         }
                       ],
                       "transactionHash" => to_string(transaction.hash),
                       "vmTrace" => nil
                     }
                   ]
                 }
               ]}
            end)

          EthereumJSONRPC.Geth ->
            EthereumJSONRPC.Mox
            |> expect(:json_rpc, fn [%{id: id, method: "debug_traceTransaction"}], _options ->
              {:ok,
               [
                 %{
                   id: id,
                   result: [
                     %{
                       "blockNumber" => block.number,
                       "transactionIndex" => 0,
                       "transactionHash" => to_string(transaction.hash),
                       "index" => 0,
                       "traceAddress" => [],
                       "type" => "call",
                       "callType" => "call",
                       "from" => to_string(participant_hash),
                       "to" => new_participant_hash_string,
                       "gas" => "0x8600",
                       "gasUsed" => "0x7d37",
                       "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
                       "output" => "0x",
                       "value" => "0x174876e800"
                     },
                     %{
                       "blockNumber" => block.number,
                       "transactionIndex" => 0,
                       "transactionHash" => to_string(transaction.hash),
                       "index" => 1,
                       "traceAddress" => [0],
                       "type" => "create",
                       "from" => to_string(participant_hash),
                       "createdContractAddressHash" => to_string(created_contract_hash),
                       "createdContractCode" => created_contract_code,
                       "gas" => "0x32dcf",
                       "gasUsed" => "0xb08",
                       "init" => created_contract_code,
                       "value" => "0x0"
                     }
                   ]
                 }
               ]}
            end)

          variant_name ->
            raise ArgumentError, "Unsupported variant name (#{variant_name})"
        end
      end

      CoinBalanceCatchup.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)
      start_token_balance_fetcher(json_rpc_named_arguments)

      assert :ok == InternalTransaction.run([block_number], json_rpc_named_arguments)

      assert nil == Repo.get(PendingBlockOperation, block_hash)

      # existing participant: untouched
      assert %Chain.Address{fetched_coin_balance_block_number: participant_block_number} =
               Repo.get(Chain.Address, participant_hash)

      assert participant_block_number == block_number - 10

      created_contract = Repo.get(Chain.Address, created_contract_hash)

      case @chain_identity do
        {:zksync, _} ->
          # zksync traces carry no created contract code (`Indexer.Transform.Addresses` does not
          # extract it there), so the created contract is a plain participant: untouched as well
          assert %Chain.Address{contract_code: nil, fetched_coin_balance_block_number: created_contract_block_number} =
                   created_contract

          assert created_contract_block_number == block_number - 10
          assert is_nil(Implementation.get_proxy_implementations(created_contract_hash))

        _ ->
          # created contract: code and block number stored even though the row already existed
          assert %Chain.Address{contract_code: %Chain.Data{}, fetched_coin_balance_block_number: ^block_number} =
                   created_contract

          # the implementation is stored along with the code
          assert %Implementation{proxy_type: :eip1167, address_hashes: [^participant_hash]} =
                   Implementation.get_proxy_implementations(created_contract_hash)
      end

      # new participant: inserted, its balance snapshot will be set by the coin balance fetcher
      {:ok, new_participant_hash} = Chain.string_to_address_hash(new_participant_hash_string)

      assert %Chain.Address{fetched_coin_balance_block_number: nil} = Repo.get(Chain.Address, new_participant_hash)

      # balance fetching is still driven by the coin balance rows written for every participant
      assert Repo.exists?(
               from(cb in Chain.Address.CoinBalance,
                 where: cb.address_hash == ^participant_hash and cb.block_number == ^block_number
               )
             )

      assert Repo.exists?(
               from(cb in Chain.Address.CoinBalance,
                 where: cb.address_hash == ^new_participant_hash and cb.block_number == ^block_number
               )
             )
    end

    test "processes traces but stores only contract creations when the internal transactions storage is disabled",
         %{json_rpc_named_arguments: json_rpc_named_arguments} do
      initial_config = Application.get_env(:explorer, Chain.InternalTransaction)

      Application.put_env(
        :explorer,
        Chain.InternalTransaction,
        Keyword.merge(initial_config || [], storage_disabled?: true)
      )

      on_exit(fn ->
        if is_nil(initial_config) do
          Application.delete_env(:explorer, Chain.InternalTransaction)
        else
          Application.put_env(:explorer, Chain.InternalTransaction, initial_config)
        end
      end)

      block = insert(:block)
      transaction = insert(:transaction) |> with_block(block, status: :ok)
      block_hash = block.hash
      block_number = block.number
      insert(:pending_block_operation, block_hash: block_hash, block_number: block_number)

      sender_hash_string = "0xa931c862e662134b85e4dc4baf5c70cc9ba74db4"
      factory_hash_string = "0x1469b17ebf82fedf56f04109e5207bdc4554288c"
      created_contract_hash_string = "0xee4019030fb5c2b68c42105552c6268d56c6cbfe"
      created_contract_code = "0x6080604052"

      if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
        case Keyword.fetch!(json_rpc_named_arguments, :variant) do
          EthereumJSONRPC.Nethermind ->
            EthereumJSONRPC.Mox
            |> expect(:json_rpc, fn [%{id: id, method: "trace_replayBlockTransactions"}], _options ->
              {:ok,
               [
                 %{
                   id: id,
                   result: [
                     %{
                       "output" => "0x",
                       "stateDiff" => nil,
                       "trace" => [
                         %{
                           "action" => %{
                             "callType" => "call",
                             "from" => sender_hash_string,
                             "gas" => "0x8600",
                             "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
                             "to" => factory_hash_string,
                             "value" => "0x174876e800"
                           },
                           "result" => %{"gasUsed" => "0x7d37", "output" => "0x"},
                           "subtraces" => 1,
                           "traceAddress" => [],
                           "type" => "call"
                         },
                         %{
                           "action" => %{
                             "from" => factory_hash_string,
                             "gas" => "0x32dcf",
                             "init" => created_contract_code,
                             "value" => "0x0"
                           },
                           "result" => %{
                             "address" => created_contract_hash_string,
                             "code" => created_contract_code,
                             "gasUsed" => "0xb08"
                           },
                           "subtraces" => 0,
                           "traceAddress" => [0],
                           "type" => "create"
                         }
                       ],
                       "transactionHash" => to_string(transaction.hash),
                       "vmTrace" => nil
                     }
                   ]
                 }
               ]}
            end)

          EthereumJSONRPC.Geth ->
            EthereumJSONRPC.Mox
            |> expect(:json_rpc, fn [%{id: id, method: "debug_traceTransaction"}], _options ->
              {:ok,
               [
                 %{
                   id: id,
                   result: [
                     %{
                       "blockNumber" => block.number,
                       "transactionIndex" => 0,
                       "transactionHash" => to_string(transaction.hash),
                       "index" => 0,
                       "traceAddress" => [],
                       "type" => "call",
                       "callType" => "call",
                       "from" => sender_hash_string,
                       "to" => factory_hash_string,
                       "gas" => "0x8600",
                       "gasUsed" => "0x7d37",
                       "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
                       "output" => "0x",
                       "value" => "0x174876e800"
                     },
                     %{
                       "blockNumber" => block.number,
                       "transactionIndex" => 0,
                       "transactionHash" => to_string(transaction.hash),
                       "index" => 1,
                       "traceAddress" => [0],
                       "type" => "create",
                       "from" => factory_hash_string,
                       "createdContractAddressHash" => created_contract_hash_string,
                       "createdContractCode" => created_contract_code,
                       "gas" => "0x32dcf",
                       "gasUsed" => "0xb08",
                       "init" => created_contract_code,
                       "value" => "0x0"
                     }
                   ]
                 }
               ]}
            end)

          variant_name ->
            raise ArgumentError, "Unsupported variant name (#{variant_name})"
        end
      end

      CoinBalanceCatchup.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)
      start_token_balance_fetcher(json_rpc_named_arguments)

      assert :ok == InternalTransaction.run([block_number], json_rpc_named_arguments)

      assert nil == Repo.get(PendingBlockOperation, block_hash)

      {:ok, sender_hash} = Chain.string_to_address_hash(sender_hash_string)
      {:ok, factory_hash} = Chain.string_to_address_hash(factory_hash_string)
      {:ok, created_contract_hash} = Chain.string_to_address_hash(created_contract_hash_string)

      # only the contract creation is stored
      assert [%Chain.InternalTransaction{index: 1, created_contract_address_id: created_contract_address_id}] =
               Repo.all(from(i in Chain.InternalTransaction, where: i.block_number == ^block_number))

      assert Explorer.Utility.AddressIdToAddressHash.id_to_hash(created_contract_address_id) == created_contract_hash

      assert %Chain.Transaction{status: :ok} = Repo.get(Chain.Transaction, transaction.hash)

      created_contract = Repo.get(Chain.Address, created_contract_hash)

      if elem(@chain_identity, 0) == :zksync do
        # zksync traces carry no created contract code (`Indexer.Transform.Addresses` does not extract it there)
        assert %Chain.Address{contract_code: nil} = created_contract
      else
        assert %Chain.Address{contract_code: %Chain.Data{}} = created_contract
      end

      # coin balances of all the participants are still scheduled for fetching
      for address_hash <- [sender_hash, factory_hash, created_contract_hash] do
        assert Repo.exists?(
                 from(cb in Chain.Address.CoinBalance,
                   where: cb.address_hash == ^address_hash and cb.block_number == ^block_number
                 )
               )
      end
    end

    test "retries fetching by transactions when fetching by block returns incorrect number of top-level calls", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      block = insert(:block, number: 1)
      transaction1 = insert(:transaction) |> with_block(block)
      insert(:transaction) |> with_block(block)
      block_hash = block.hash
      block_number = block.number

      insert(:pending_block_operation,
        block_hash: block_hash,
        block_number: block_number
      )

      json_rpc_named_arguments = Keyword.put(json_rpc_named_arguments, :variant, EthereumJSONRPC.Geth)

      if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
        EthereumJSONRPC.Mox
        |> expect(:json_rpc, fn
          [%{id: id, method: "debug_traceBlockByNumber"}], _options ->
            {:ok,
             [
               %{
                 id: id,
                 error: %{
                   code: -32000,
                   message: "incorrect number of top-level calls"
                 }
               }
             ]}
        end)
        |> expect(:json_rpc, fn
          [%{id: id, method: "debug_traceTransaction"}], _options ->
            {:ok,
             [
               %{
                 id: id,
                 result: %{
                   "blockNumber" => block_number,
                   "transactionIndex" => transaction1.index,
                   "transactionHash" => transaction1.hash,
                   "index" => 0,
                   "traceAddress" => [],
                   "type" => "call",
                   "callType" => "call",
                   "from" => "0xa931c862e662134b85e4dc4baf5c70cc9ba74db4",
                   "to" => "0x1469b17ebf82fedf56f04109e5207bdc4554288c",
                   "gas" => "0x8600",
                   "gasUsed" => "0x7d37",
                   "input" => "0xb118e2db0000000000000000000000000000000000000000000000000000000000000008",
                   "output" => "0x",
                   "value" => "0x174876e800"
                 }
               }
             ]}
        end)
        |> expect(:json_rpc, fn
          [%{id: id, method: "debug_traceTransaction"}], _options ->
            {:ok,
             [
               %{
                 id: id,
                 error: %{
                   code: -32000,
                   message: "incorrect number of top-level calls"
                 }
               }
             ]}
        end)
      end

      geth_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, Keyword.put(geth_config, :allow_empty_traces?, true))

      json_rpc_named_arguments_config = Application.get_env(:explorer, :json_rpc_named_arguments)
      Application.put_env(:explorer, :json_rpc_named_arguments, json_rpc_named_arguments)

      on_exit(fn ->
        Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, geth_config)
        Application.put_env(:explorer, :json_rpc_named_arguments, json_rpc_named_arguments_config)
      end)

      CoinBalanceCatchup.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)

      start_token_balance_fetcher(json_rpc_named_arguments)

      assert %{block_hash: ^block_hash} = Repo.get(PendingBlockOperation, block_hash)

      assert :ok ==
               InternalTransaction.run(
                 [block_number],
                 json_rpc_named_arguments
               )

      assert nil == Repo.get(PendingBlockOperation, block_hash)

      assert Repo.exists?(
               from(
                 internal_transaction in Chain.InternalTransaction,
                 where: internal_transaction.block_number == ^block_number
               )
             )
    end

    test "retries a block left without a reply instead of importing it as traced", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
        # the batch is answered, but the reply of the block is missing
        expect(EthereumJSONRPC.Mox, :json_rpc, fn [_], _options -> {:ok, []} end)
      end

      block = insert(:block)
      insert(:transaction) |> with_block(block)
      block_hash = block.hash
      insert(:pending_block_operation, block_hash: block_hash, block_number: block.number)

      assert {:retry, [block.number]} == InternalTransaction.run([block.number], json_rpc_named_arguments)

      assert %{block_hash: ^block_hash} = Repo.get(PendingBlockOperation, block_hash)
    end

    test "handles failure by retrying only unique numbers", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      if json_rpc_named_arguments[:transport] == EthereumJSONRPC.Mox do
        expect(EthereumJSONRPC.Mox, :json_rpc, fn _json, _options ->
          {:ok, [%{id: 0, error: %{code: -32602, message: "Invalid params"}}]}
        end)
      end

      block = insert(:block)
      insert(:transaction) |> with_block(block)
      block_hash = block.hash
      insert(:pending_block_operation, block_hash: block_hash, block_number: block.number)

      assert %{block_hash: ^block_hash} = Repo.get(PendingBlockOperation, block_hash)

      assert {:retry, [block.number]} == InternalTransaction.run([block.number, block.number], json_rpc_named_arguments)

      assert %{block_hash: ^block_hash} = Repo.get(PendingBlockOperation, block_hash)
    end
  end

  describe "run/2 with transactions the node is not able to trace" do
    @insufficient_funds_message "rpc error: code = Internal desc = spendable balance 52174029180907088basecro " <>
                                  "is smaller than 224313922348389640basecro: insufficient funds"

    setup %{json_rpc_named_arguments: json_rpc_named_arguments} do
      # the outer setup restores the config
      geth_config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)

      Application.put_env(
        :ethereum_jsonrpc,
        EthereumJSONRPC.Geth,
        Keyword.merge(geth_config, block_traceable?: false, tracer: "call_tracer")
      )

      block = insert(:block)

      [transaction_1, transaction_2] =
        for _ <- 1..2 do
          transaction = :transaction |> insert() |> with_block(block)
          insert(:pending_transaction_operation, transaction_hash: transaction.hash)
          Map.take(transaction, [:block_number, :hash, :index, :type])
        end

      %{
        json_rpc_named_arguments:
          Keyword.merge(json_rpc_named_arguments,
            transport: EthereumJSONRPC.Mox,
            transport_options: [http_options: []],
            variant: EthereumJSONRPC.Geth
          ),
        transaction_1: transaction_1,
        transaction_2: transaction_2
      }
    end

    test "considers the transaction processed", %{
      json_rpc_named_arguments: json_rpc_named_arguments,
      transaction_1: transaction
    } do
      expect_traces(%{transaction.hash => {:error, @insufficient_funds_message}})

      assert :ok == InternalTransaction.run([transaction], json_rpc_named_arguments)

      refute Repo.get(PendingTransactionOperation, transaction.hash)
      refute Repo.exists?(Chain.InternalTransaction)
    end

    test "retries only the rest of the batch", %{
      json_rpc_named_arguments: json_rpc_named_arguments,
      transaction_1: untraceable,
      transaction_2: traceable
    } do
      expect_traces(%{untraceable.hash => {:error, @insufficient_funds_message}, traceable.hash => :ok})

      assert {:retry, [traceable]} == InternalTransaction.run([untraceable, traceable], json_rpc_named_arguments)

      refute Repo.get(PendingTransactionOperation, untraceable.hash)
      assert Repo.get(PendingTransactionOperation, traceable.hash)
    end

    test "keeps handling other errors of the batch", %{
      json_rpc_named_arguments: json_rpc_named_arguments,
      transaction_1: untraceable,
      transaction_2: failed
    } do
      expect_traces(%{
        untraceable.hash => {:error, @insufficient_funds_message},
        failed.hash => {:error, "historical backend error"}
      })

      assert {:retry, [failed]} == InternalTransaction.run([untraceable, failed], json_rpc_named_arguments)

      refute Repo.get(PendingTransactionOperation, untraceable.hash)
      assert Repo.get(PendingTransactionOperation, failed.hash)
      assert Repo.get_by(Chain.Block, number: failed.block_number).refetch_needed
    end

    test "retries on other insufficient funds errors", %{
      json_rpc_named_arguments: json_rpc_named_arguments,
      transaction_1: transaction
    } do
      expect_traces(%{transaction.hash => {:error, "insufficient funds for gas * price + value"}})

      assert {:retry, [transaction]} == InternalTransaction.run([transaction], json_rpc_named_arguments)

      assert Repo.get(PendingTransactionOperation, transaction.hash)
    end

    defp expect_traces(hash_to_reply) do
      replies = Map.new(hash_to_reply, fn {hash, reply} -> {to_string(hash), reply} end)

      expect(EthereumJSONRPC.Mox, :json_rpc, fn requests, _options ->
        {:ok,
         Enum.map(requests, fn %{id: id, method: "debug_traceTransaction", params: [hash, _]} ->
           case Map.fetch!(replies, hash) do
             :ok ->
               %{
                 id: id,
                 result: %{
                   "type" => "CALL",
                   "from" => "0xa931c862e662134b85e4dc4baf5c70cc9ba74db4",
                   "to" => "0x1469b17ebf82fedf56f04109e5207bdc4554288c"
                 }
               }

             {:error, message} ->
               %{id: id, error: %{code: -32000, message: message}}
           end
         end)}
      end)
    end
  end

  if Application.compile_env(:explorer, :chain_type) == :arbitrum do
    test "fetches internal transactions from Arbitrum", %{
      json_rpc_named_arguments: json_rpc_named_arguments
    } do
      config = Application.get_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth)
      Application.put_env(:ethereum_jsonrpc, EthereumJSONRPC.Geth, Keyword.put(config, :block_traceable?, false))

      json_rpc_named_arguments =
        json_rpc_named_arguments
        |> Enum.reject(fn {key, _value} -> key == :variant || key == :transport_options end)
        |> Enum.concat([{:variant, EthereumJSONRPC.Geth}])
        |> Enum.concat([{:transport_options, [http_options: []]}])

      block = insert(:block, number: 1)
      transaction = :transaction |> insert() |> with_block(block)
      block_number = block.number
      insert(:pending_transaction_operation, transaction_hash: transaction.hash)

      EthereumJSONRPC.Mox
      |> expect(:json_rpc, fn [%{id: id, method: "debug_traceTransaction"}], _options ->
        {:ok,
         [
           %{
             id: id,
             result: %{
               "afterEVMTransfers" => [],
               "beforeEVMTransfers" => [],
               "calls" => [
                 %{
                   "from" => "0x0000000000000000000000000000000000000000",
                   "gas" => "0x0",
                   "gasUsed" => "0x0",
                   "input" => "0x",
                   "to" => "0x888f05d02ea7b42f32f103c089c1750170830642",
                   "type" => "INVALID",
                   "value" => "0xbf676993d52eb8bfe"
                 },
                 %{
                   "from" => "0x888f05d02ea7b42f32f103c089c1750170830642",
                   "gas" => "0x0",
                   "gasUsed" => "0x0",
                   "input" => "0x",
                   "to" => "0x6cbb552855ce5eb70af49b76a8048be8e3799a05",
                   "type" => "INVALID",
                   "value" => "0x0"
                 },
                 %{
                   "from" => "0x888f05d02ea7b42f32f103c089c1750170830642",
                   "gas" => "0x0",
                   "gasUsed" => "0x0",
                   "input" => "0x",
                   "to" => "0xfdaf8f210d52a3f8ee416ad06ff4a0868bb649d4",
                   "type" => "INVALID",
                   "value" => "0x64425bdf7e3fc6462"
                 },
                 %{
                   "from" => "0x888f05d02ea7b42f32f103c089c1750170830642",
                   "gas" => "0x0",
                   "gasUsed" => "0x0",
                   "input" => "0x",
                   "to" => "0xbeb639f6ac1e9ca8a4badb4e0f888fd150c042cb",
                   "type" => "INVALID",
                   "value" => "0x5b250db3e722b43fc"
                 },
                 %{
                   "from" => "0x888f05d02ea7b42f32f103c089c1750170830642",
                   "gas" => "0x0",
                   "gasUsed" => "0x0",
                   "input" => "0x",
                   "to" => "0xfdaf8f210d52a3f8ee416ad06ff4a0868bb649d4",
                   "type" => "INVALID",
                   "value" => "0x6fcc3e3a0"
                 }
               ],
               "from" => "0x888f05d02ea7b42f32f103c089c1750170830642",
               "gas" => "0x0",
               "gasUsed" => "0x0",
               "input" =>
                 "0xc9f95d32000000000000000000000000000000000000000000000000000000000000000d000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000bf676993d52eb8bfe000000000000000000000000000000000000000000000005b250db3e722b43fc00000000000000000000000000000000000000000000000000000000000f439e00000000000000000000000000000000000000000000000000000000000075300000000000000000000000000000000000000000000000064425bdf7e3fc6462000000000000000000000000fdaf8f210d52a3f8ee416ad06ff4a0868bb649d4000000000000000000000000fdaf8f210d52a3f8ee416ad06ff4a0868bb649d4000000000000000000000000fdaf8f210d52a3f8ee416ad06ff4a0868bb649d400000000000000000000000000000000000000000000000000000000000001600000000000000000000000000000000000000000000000000000000000000000",
               "to" => "0x000000000000000000000000000000000000006e",
               "type" => "CALL",
               "value" => "0x0"
             }
           }
         ]}
      end)

      CoinBalanceCatchup.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)

      assert %{} = Repo.get(PendingTransactionOperation, transaction.hash)

      assert :ok ==
               InternalTransaction.run(
                 [%{block_number: transaction.block_number, hash: transaction.hash, index: transaction.index}],
                 json_rpc_named_arguments
               )

      assert nil == Repo.get(PendingTransactionOperation, transaction.hash)

      internal_transactions = Repo.all(from(i in Chain.InternalTransaction, where: i.block_number == ^block_number))

      assert Enum.count(internal_transactions) > 0

      last_internal_transaction = List.last(internal_transactions)

      assert last_internal_transaction.type == :call
      assert last_internal_transaction.call_type_enum == :invalid
    end
  end

  # Due to token-duality feature in Celo network (native coin transfers are
  # treated as token transfers), we need to fetch updated token balances after
  # parsing the internal transactions
  if @chain_identity == {:optimism, :celo} do
    alias Indexer.Fetcher.TokenBalance.Current, as: TokenBalanceCurrent
    alias Indexer.Fetcher.TokenBalance.Historical, as: TokenBalanceHistorical

    defp start_token_balance_fetcher(json_rpc_named_arguments) do
      TokenBalanceHistorical.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)
      TokenBalanceCurrent.Supervisor.Case.start_supervised!(json_rpc_named_arguments: json_rpc_named_arguments)
    end
  else
    defp start_token_balance_fetcher(_json_rpc_named_arguments), do: :ok
  end
end
