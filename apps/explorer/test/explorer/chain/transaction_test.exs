# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.TransactionTest do
  use Explorer.DataCase

  import Mox
  import Explorer.QuerySources, only: [with_query_sources: 1]

  alias Ecto.Changeset
  alias Explorer.Chain.{Address, InternalTransaction, MethodIdentifier, SmartContract, Transaction}
  alias Explorer.Chain.Cache.ContractMethods, as: ContractMethodsCache
  alias Explorer.Chain.SmartContract.Proxy.Models.Implementation
  alias Explorer.{PagingOptions, TestHelper}

  doctest Transaction

  # The `nonce_key` value of the nonce-free mode of EIP-8430: `2^256 - 1`.
  @nonce_free_nonce_key Bitwise.bsl(1, 256) - 1

  # The scenarios of the `dropped/replaced` rule with nonce channels. Each scenario has one
  # pending transaction and one mined transaction of the same sender with the same `nonce`.
  #
  # The fields of a scenario: the test name, the options of the pending transaction, the
  # options of the mined transaction, and the expected result: `true` if the mined transaction
  # replaces the pending transaction.
  #
  # The options: `:type` is the transaction type. `:nonce_key` is the nonce key of the row in
  # `eip_8430_transactions`. Without `:nonce_key`, the transaction has no row.
  @nonce_channel_scenarios [
    {"applies the rule to two transactions without a type", [], [], true},
    {"applies the rule to EIP-8430 transactions in the same nonce channel", [type: 0x79, nonce_key: 1],
     [type: 0x79, nonce_key: 1], true},
    {"does not apply the rule to EIP-8430 transactions in different nonce channels", [type: 0x79, nonce_key: 1],
     [type: 0x79, nonce_key: 2], false},
    {"applies the rule to the nonce channel 0 and a transaction of a different type", [type: 0x79, nonce_key: 0],
     [type: 2], true},
    {"applies the rule to the nonce channel 0 and a transaction with a NULL type", [type: 0x79, nonce_key: 0],
     [type: nil], true},
    {"does not apply the rule to a non-zero nonce channel and a transaction of a different type",
     [type: 0x79, nonce_key: 5], [type: 2], false},
    {"does not apply the rule to two transactions in the nonce-free mode",
     [type: 0x79, nonce_key: @nonce_free_nonce_key, nonce: 0], [type: 0x79, nonce_key: @nonce_free_nonce_key, nonce: 0],
     false},
    {"does not apply the rule to a pending transaction in the nonce-free mode",
     [type: 0x79, nonce_key: @nonce_free_nonce_key, nonce: 0], [type: 2, nonce: 0], false},
    {"does not apply the rule to a mined transaction in the nonce-free mode", [type: 2, nonce: 0],
     [type: 0x79, nonce_key: @nonce_free_nonce_key, nonce: 0], false},
    {"does not apply the rule to a pending EIP-8430 transaction without a row", [type: 0x79], [type: 2], false},
    {"does not apply the rule to a mined EIP-8430 transaction without a row", [type: 2], [type: 0x79], false}
  ]

  setup :set_mox_global

  setup :verify_on_exit!

  describe "changeset/2" do
    test "with valid attributes" do
      assert %Changeset{valid?: true} =
               Transaction.changeset(%Transaction{}, %{
                 from_address_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca",
                 hash: "0x9fc76417374aa880d4449a1f7f31ec597f00b1f6f3dd2d66f4c9c6c445836d8b",
                 value: 1,
                 gas: 21000,
                 gas_price: 10000,
                 input: "0x5c8eff12",
                 nonce: "31337",
                 r: 0x9,
                 s: 0x10,
                 transaction_index: "0x12",
                 v: 27
               })
    end

    test "with invalid attributes" do
      changeset = Transaction.changeset(%Transaction{}, %{racecar: "yellow ham"})
      refute changeset.valid?
    end

    test "it creates a new to address" do
      params = params_for(:transaction, from_address_hash: "0xe8ddc5c7a2d2f0d7a9798459c0104fdf5e987aca")
      to_address_params = %{hash: "sk8orDi3"}
      changeset_params = Map.merge(params, %{to_address: to_address_params})

      assert %Changeset{valid?: true} = Transaction.changeset(%Transaction{}, changeset_params)
    end

    if Application.compile_env(:explorer, :chain_type) == :eden do
      test "casts the Eden sponsored transaction params merged with the receipt params" do
        transaction_params =
          %{
            "type" => "0x76",
            "nonce" => "0x1",
            "maxPriorityFeePerGas" => "0x0",
            "maxFeePerGas" => "0x7",
            "gasLimit" => "0xa410",
            "calls" => [%{"to" => "0x11f60a633dd30a8d1a26dd6e20167a9293fb4647", "value" => "0x0", "input" => "0x"}],
            "hash" => "0x2b6e28053be6423e05a957b954990cc35971b48eb20d280fea148357fb2d09c0",
            "blockHash" => "0x33f9bbda3453e26c88733d33db3239bfd03e30b6d6ea338d10b39e246ad0c765",
            "blockNumber" => "0xafcd9e4",
            "transactionIndex" => "0x0",
            "from" => "0x7d32cfa8ba0daa0d44cf3b0ac372205456fcd0d1",
            "gasPrice" => "0x7",
            "feePayer" => "0xcfc096e58b1f858e5a3ee88ecaeccb2b464625b5"
          }
          |> EthereumJSONRPC.Transaction.to_elixir()
          |> EthereumJSONRPC.Transaction.elixir_to_params()

        receipt_params =
          %{
            "status" => "0x1",
            "cumulativeGasUsed" => "0x5208",
            "gasUsed" => "0x5208",
            "type" => "0x76",
            "transactionHash" => "0x2b6e28053be6423e05a957b954990cc35971b48eb20d280fea148357fb2d09c0",
            "transactionIndex" => "0x0",
            "blockHash" => "0x33f9bbda3453e26c88733d33db3239bfd03e30b6d6ea338d10b39e246ad0c765",
            "blockNumber" => "0xafcd9e4",
            "contractAddress" => nil,
            "effectiveGasPrice" => "0x7",
            "feePayer" => "0xcfc096e58b1f858e5a3ee88ecaeccb2b464625b5"
          }
          |> EthereumJSONRPC.Receipt.to_elixir()
          |> EthereumJSONRPC.Receipt.elixir_to_params()

        params = Map.merge(transaction_params, receipt_params)

        assert %Changeset{valid?: true, changes: changes} =
                 Transaction.changeset(%Transaction{}, params)

        assert changes.type == 118
        assert changes.status == :ok
        assert to_string(changes.gas) == "42000"
        assert to_string(changes.gas_used) == "21000"
        assert changes.calls == [%{"to" => "0x11f60a633dd30a8d1a26dd6e20167a9293fb4647", "value" => 0, "input" => "0x"}]
        assert to_string(changes.fee_payer_address_hash) == "0xcfc096e58b1f858e5a3ee88ecaeccb2b464625b5"
        assert to_string(changes.to_address_hash) == "0x11f60a633dd30a8d1a26dd6e20167a9293fb4647"
        assert to_string(changes.hash) == "0x2b6e28053be6423e05a957b954990cc35971b48eb20d280fea148357fb2d09c0"
      end
    end
  end

  describe "transactions_with_token_transfers/2" do
    test "returns the transaction when there is token transfer from the given address" do
      address = insert(:address)
      token = insert(:token)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(
        :token_transfer,
        from_address: address,
        transaction: transaction,
        token_contract_address: token.contract_address
      )

      result =
        address.hash
        |> Transaction.transactions_with_token_transfers(token.contract_address_hash)
        |> Repo.all()
        |> Enum.map(& &1.hash)

      assert result == [transaction.hash]
    end

    test "returns the transaction when there is token transfer to the given address" do
      address = insert(:address)
      token = insert(:token)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert(
        :token_transfer,
        to_address: address,
        transaction: transaction,
        token_contract_address: token.contract_address
      )

      result =
        address.hash
        |> Transaction.transactions_with_token_transfers(token.contract_address_hash)
        |> Repo.all()
        |> Enum.map(& &1.hash)

      assert result == [transaction.hash]
    end

    test "returns only transactions that have token transfers from the given token hash" do
      address = insert(:address)
      token = insert(:token)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      :transaction
      |> insert()
      |> with_block()

      insert(
        :token_transfer,
        to_address: address,
        transaction: transaction,
        token_contract_address: token.contract_address
      )

      insert(
        :token_transfer,
        to_address: address,
        transaction: transaction,
        token_contract_address: insert(:token).contract_address
      )

      result =
        address.hash
        |> Transaction.transactions_with_token_transfers(token.contract_address_hash)
        |> Repo.all()
        |> Enum.map(& &1.hash)

      assert result == [transaction.hash]
    end

    test "order the results DESC by block_number" do
      address = insert(:address)
      token = insert(:token)

      transaction_a =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: 1000))

      transaction_b =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: 1002))

      transaction_c =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: 1003))

      insert(
        :token_transfer,
        amount: 2,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction_a
      )

      insert(
        :token_transfer,
        amount: 1,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction_b
      )

      insert(
        :token_transfer,
        amount: 1,
        to_address: address,
        token_contract_address: token.contract_address,
        transaction: transaction_c
      )

      result =
        address.hash
        |> Transaction.transactions_with_token_transfers(token.contract_address_hash)
        |> Repo.all()
        |> Enum.map(& &1.block_number)

      assert result == [transaction_c.block_number, transaction_b.block_number, transaction_a.block_number]
    end
  end

  describe "transaction_hash_to_block_number/1" do
    test "returns only transactions with the specified block number" do
      target_block = insert(:block, number: 1_000_000)

      :transaction
      |> insert()
      |> with_block(target_block)

      :transaction
      |> insert()
      |> with_block(target_block)

      :transaction
      |> insert()
      |> with_block(insert(:block, number: 1_001_101))

      result =
        1_000_000
        |> Transaction.transactions_with_block_number()
        |> Repo.all()
        |> Enum.map(& &1.block_number)

      refute Enum.any?(result, fn block_number -> 1_001_101 == block_number end)
      assert Enum.all?(result, fn block_number -> 1_000_000 == block_number end)
    end
  end

  describe "by_block_number_index_query/1" do
    test "returns the transactions of the given {block_number, index} pairs once" do
      block = insert(:block)
      other_block = insert(:block)

      :transaction |> insert() |> with_block(block, index: 0)
      second = :transaction |> insert() |> with_block(block, index: 1)
      third = :transaction |> insert() |> with_block(other_block, index: 0)
      :transaction |> insert() |> with_block(other_block, index: 1)

      hashes =
        [{block.number, 1}, {other_block.number, 0}, {block.number, 1}, {other_block.number, 5}]
        |> Transaction.by_block_number_index_query()
        |> Repo.all()
        |> Enum.map(& &1.hash)

      assert Enum.sort(hashes) == Enum.sort([second.hash, third.hash])
    end

    test "returns no transactions for an empty list" do
      :transaction |> insert() |> with_block(insert(:block), index: 0)

      assert [] |> Transaction.by_block_number_index_query() |> Repo.all() == []
    end
  end

  describe "last_nonce_by_address_query/1" do
    test "returns the nonce value from the last block" do
      address = insert(:address)

      :transaction
      |> insert(nonce: 100, from_address: address)
      |> with_block(insert(:block, number: 1000))

      :transaction
      |> insert(nonce: 300, from_address: address)
      |> with_block(insert(:block, number: 2000))

      last_nonce =
        address.hash
        |> Transaction.last_nonce_by_address_query()
        |> Repo.one()

      assert last_nonce == 300
    end

    test "considers only from_address in transactions" do
      address = insert(:address)

      :transaction
      |> insert(nonce: 100, to_address: address)
      |> with_block(insert(:block, number: 1000))

      last_nonce =
        address.hash
        |> Transaction.last_nonce_by_address_query()
        |> Repo.one()

      assert last_nonce == nil
    end
  end

  describe "decoded_input_data/1" do
    test "that a transaction that is not a contract call returns a commensurate error" do
      transaction = insert(:transaction)

      assert {:error, :not_a_contract_call} = Transaction.decoded_input_data(transaction, [])
    end

    test "that a contract call transaction that has no verified contract returns a commensurate error" do
      transaction =
        :transaction
        |> insert(to_address: insert(:contract_address), input: "0x1234567891")
        |> Repo.preload(to_address: :smart_contract)

      assert {:error, :contract_not_verified, []} = Transaction.decoded_input_data(transaction, [])
    end

    test "that a contract call transaction that has a verified contract returns the decoded input data" do
      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      transaction =
        :transaction_to_verified_contract
        |> insert()
        |> Repo.preload(to_address: :smart_contract)

      assert {:ok, "60fe47b1", "set(uint256 x)", [{"x", "uint256", 50}]} =
               Transaction.decoded_input_data(transaction, [])
    end

    test "that a contract call will look up a match in contract_methods table" do
      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      :transaction_to_verified_contract
      |> insert()
      |> Repo.preload(to_address: :smart_contract)

      contract = insert(:smart_contract, contract_code_md5: "123") |> Repo.preload(:address)

      input_data =
        "set(uint)"
        |> ABI.encode([10])
        |> Base.encode16(case: :lower)

      transaction =
        :transaction
        |> insert(to_address: contract.address, input: "0x" <> input_data)
        |> Repo.preload(to_address: :smart_contract)

      assert {:ok, "60fe47b1", "set(uint256 x)", [{"x", "uint256", 10}]} =
               Transaction.decoded_input_data(transaction, [])
    end

    test "arguments name in function call replaced with argN if it's empty string" do
      EthereumJSONRPC.Mox
      |> TestHelper.mock_generic_proxy_requests()

      contract =
        insert(:smart_contract,
          contract_code_md5: "123",
          abi: [
            %{
              "constant" => false,
              "inputs" => [%{"name" => "", "type" => "uint256"}],
              "name" => "set",
              "outputs" => [],
              "payable" => false,
              "stateMutability" => "nonpayable",
              "type" => "function"
            }
          ]
        )
        |> Repo.preload(:address)

      input_data =
        "set(uint)"
        |> ABI.encode([10])
        |> Base.encode16(case: :lower)

      transaction =
        :transaction
        |> insert(to_address: contract.address, input: "0x" <> input_data)
        |> Repo.preload(to_address: :smart_contract)

      assert {:ok, "60fe47b1", "set(uint256 arg0)", [{"arg0", "uint256", 10}]} =
               Transaction.decoded_input_data(transaction, [])
    end
  end

  describe "decoded_revert_reason/3" do
    @custom_error_abi %{
      "inputs" => [%{"name" => "balance", "type" => "uint256"}],
      "name" => "InsufficientBalance",
      "type" => "error"
    }

    setup do
      encoded_reason = ABI.encode("InsufficientBalance(uint256)", [7])

      insert(:contract_method, identifier: binary_part(encoded_reason, 0, 4), abi: @custom_error_abi, type: "error")

      %{hex_reason: Base.encode16(encoded_reason, case: :lower)}
    end

    test "decodes a custom error of a contract creation transaction by contract_methods candidates", %{
      hex_reason: hex_reason
    } do
      transaction = insert(:transaction, to_address: nil)

      assert {:error, :contract_not_verified,
              [{:ok, _, "InsufficientBalance(uint256 balance)", [{"balance", "uint256", 7}]}]} =
               Transaction.decoded_revert_reason(transaction, hex_reason)
    end

    test "decodes a custom error of a callee without stored bytecode by contract_methods candidates", %{
      hex_reason: hex_reason
    } do
      transaction =
        :transaction
        |> insert(to_address: insert(:address, contract_code: nil))
        |> Repo.preload(to_address: :smart_contract)

      assert {:error, :contract_not_verified,
              [{:ok, _, "InsufficientBalance(uint256 balance)", [{"balance", "uint256", 7}]}]} =
               Transaction.decoded_revert_reason(transaction, hex_reason)
    end

    test "decodes the default Error(string) reason of a contract creation transaction" do
      hex_reason = "Error(string)" |> ABI.encode(["out of funds"]) |> Base.encode16(case: :lower)
      transaction = insert(:transaction, to_address: nil)

      assert {:ok, "08c379a0", "Error(string reason)", [{"reason", "string", "out of funds"}]} =
               Transaction.decoded_revert_reason(transaction, "0x" <> hex_reason)
    end
  end

  describe "decode_transactions/3" do
    @decoded_set_10 {:ok, "60fe47b1", "set(uint256 x)", [{"x", "uint256", 10}]}
    @abi_sources ["proxy_implementations", "smart_contracts", "addresses"]

    test "decodes input with the implementation ABI of a proxy whose associations are not preloaded" do
      transaction =
        insert_transaction_to_verified_proxy()
        |> Repo.preload(to_address: :smart_contract)

      assert [@decoded_set_10] = Transaction.decode_transactions([transaction], true, api?: true)
    end

    test "reuses preloaded proxy implementations and ABIs without querying them again" do
      transaction =
        insert_transaction_to_verified_proxy()
        |> Repo.preload(
          to_address: [:smart_contract, Implementation.proxy_implementations_smart_contracts_association()]
        )

      {result, sources} =
        with_query_sources(fn -> Transaction.decode_transactions([transaction], true, api?: true) end)

      assert [@decoded_set_10] = result
      assert Enum.filter(sources, &(&1 in @abi_sources)) == []
    end

    test "skips the proxy implementations query when the association is preloaded and empty" do
      smart_contract = insert(:smart_contract) |> Repo.preload(:address)
      input_data = "set(uint)" |> ABI.encode([10]) |> Base.encode16(case: :lower)

      transaction =
        :transaction
        |> insert(to_address: smart_contract.address, input: "0x" <> input_data)
        |> Repo.preload(to_address: [:smart_contract, :proxy_implementations])

      {result, sources} =
        with_query_sources(fn -> Transaction.decode_transactions([transaction], true, api?: true) end)

      assert [@decoded_set_10] = result
      assert Enum.filter(sources, &(&1 in @abi_sources)) == []
    end

    test "fetches the ABI when the smart contract was preloaded without it" do
      transaction =
        insert_transaction_to_verified_proxy()
        |> Repo.preload(to_address: [SmartContract.association_without_abi(), :proxy_implementations])

      {result, sources} =
        with_query_sources(fn -> Transaction.decode_transactions([transaction], true, api?: true) end)

      assert [@decoded_set_10] = result
      assert "smart_contracts" in sources
      refute "proxy_implementations" in sources
    end

    test "decodes input by contract_methods candidates consistently when the cache is enabled" do
      config = Application.get_env(:explorer, ContractMethodsCache) || []
      Application.put_env(:explorer, ContractMethodsCache, Keyword.merge(config, enabled: true))

      contract_method = insert(:contract_method)
      {:ok, method_id} = MethodIdentifier.cast(contract_method.identifier)

      on_exit(fn ->
        Application.put_env(:explorer, ContractMethodsCache, config)
        ConCache.delete(ContractMethodsCache.cache_name(), {:contract_method, method_id})
      end)

      input_data = "set(uint)" |> ABI.encode([10]) |> Base.encode16(case: :lower)

      transaction =
        :transaction
        |> insert(to_address: insert(:address, contract_code: nil), input: "0x" <> input_data)
        |> Repo.preload(to_address: [:smart_contract, :proxy_implementations])

      # the first call populates the cache, the second one is served from it
      assert [@decoded_set_10] = Transaction.decode_transactions([transaction], true, api?: true)

      {result, sources} =
        with_query_sources(fn -> Transaction.decode_transactions([transaction], true, api?: true) end)

      assert [@decoded_set_10] = result
      refute "contract_methods" in sources
    end
  end

  # a verified proxy whose own ABI lacks `set(uint256)`, delegating to a
  # verified implementation whose ABI has it
  defp insert_transaction_to_verified_proxy do
    proxy_smart_contract = :smart_contract |> insert(abi: []) |> Repo.preload(:address)
    implementation_smart_contract = insert(:smart_contract)

    insert(:proxy_implementation,
      proxy_address_hash: proxy_smart_contract.address_hash,
      proxy_type: :eip1967,
      address_hashes: [implementation_smart_contract.address_hash],
      names: [implementation_smart_contract.name]
    )

    input_data = "set(uint)" |> ABI.encode([10]) |> Base.encode16(case: :lower)

    insert(:transaction, to_address: proxy_smart_contract.address, input: "0x" <> input_data)
  end

  describe "preload_signed_authorizations/2" do
    test "loads the authorizations of a type 4 transaction that a block contains" do
      transaction = :transaction |> insert(type: 4) |> with_block()
      authorization = insert(:signed_authorization, transaction: transaction, index: 0)

      assert %Transaction{signed_authorizations: [loaded]} = Transaction.preload_signed_authorizations(transaction, [])
      assert loaded.authority == authorization.authority
    end

    test "returns an empty list for a pending type 4 transaction that has authorizations in the DB" do
      # A transaction that became pending after a reorg keeps the rows that the
      # import of the lost block wrote.
      transaction = insert(:transaction, type: 4)
      insert(:signed_authorization, transaction: transaction, index: 0, status: :ok)

      assert %Transaction{signed_authorizations: []} = Transaction.preload_signed_authorizations(transaction, [])
    end

    test "returns an empty list for a pending type 4 transaction with loaded authorizations" do
      transaction = insert(:transaction, type: 4)
      insert(:signed_authorization, transaction: transaction, index: 0, status: :ok)

      loaded_transaction = Repo.preload(transaction, :signed_authorizations)
      assert [_] = loaded_transaction.signed_authorizations

      assert %Transaction{signed_authorizations: []} =
               Transaction.preload_signed_authorizations(loaded_transaction, [])
    end
  end

  describe "preload_eip_8430_transaction/2" do
    test "loads the row of a mined EIP-8430 transaction and copies the resolved payer" do
      transaction = :transaction |> insert(type: 0x79, to_address: nil) |> with_block()
      row = insert(:eip_8430_transaction, transaction: transaction)

      assert %Transaction{eip_8430_transaction: loaded} =
               preloaded = Transaction.preload_eip_8430_transaction(transaction, [])

      assert loaded.transaction_hash == transaction.hash
      assert preloaded.resolved_payer_address_hash == row.resolved_payer_address_hash
      assert preloaded.resolved_payer_address == nil
    end

    test "loads the row of a pending EIP-8430 transaction" do
      transaction = insert(:transaction, type: 0x79, to_address: nil)

      insert(:eip_8430_transaction,
        transaction: transaction,
        resolved_payer_address_hash: nil,
        committed_phases_count: nil
      )

      assert %Transaction{eip_8430_transaction: loaded, resolved_payer_address_hash: nil} =
               Transaction.preload_eip_8430_transaction(transaction, [])

      assert loaded.transaction_hash == transaction.hash
    end

    test "removes the receipt values of a transaction that became pending after a reorg" do
      # A reorg sets the receipt values of the row to `NULL`, but a concurrent
      # import of the lost block can write them again.
      transaction = insert(:transaction, type: 0x79, to_address: nil)
      insert(:eip_8430_transaction, transaction: transaction, nonce_key: 5, committed_phases_count: 2)

      assert %Transaction{eip_8430_transaction: loaded, resolved_payer_address_hash: nil} =
               Transaction.preload_eip_8430_transaction(transaction, [])

      assert loaded.resolved_payer_address_hash == nil
      assert loaded.committed_phases_count == nil
      assert Decimal.eq?(loaded.nonce_key, 5)
    end

    test "writes nil for an EIP-8430 transaction without a row" do
      transaction = insert(:transaction, type: 0x79, to_address: nil)

      assert %Transaction{eip_8430_transaction: nil, resolved_payer_address_hash: nil} =
               Transaction.preload_eip_8430_transaction(transaction, [])
    end

    test "writes nil for a transaction of a different type and does not read the row" do
      # The row cannot exist for such a transaction after an import. The test inserts it
      # to show that the type of the transaction stops the query.
      transaction = insert(:transaction, type: 2)
      insert(:eip_8430_transaction, transaction: transaction)

      assert %Transaction{eip_8430_transaction: nil, resolved_payer_address_hash: nil} =
               Transaction.preload_eip_8430_transaction(transaction, [])
    end
  end

  describe "preload_eip_8430_transactions/2" do
    test "loads the rows of the EIP-8430 transactions of a list and keeps the order" do
      first = :transaction |> insert(type: 0x79, to_address: nil) |> with_block()
      first_row = insert(:eip_8430_transaction, transaction: first)
      regular = insert(:transaction, type: 2)
      second = :transaction |> insert(type: 0x79, to_address: nil) |> with_block()
      second_row = insert(:eip_8430_transaction, transaction: second)
      without_row = insert(:transaction, type: 0x79, to_address: nil)

      assert [preloaded_first, preloaded_regular, preloaded_second, preloaded_without_row] =
               Transaction.preload_eip_8430_transactions([first, regular, second, without_row], [])

      assert preloaded_first.hash == first.hash
      assert preloaded_first.eip_8430_transaction.transaction_hash == first.hash
      assert preloaded_first.resolved_payer_address_hash == first_row.resolved_payer_address_hash

      assert preloaded_regular.hash == regular.hash
      assert preloaded_regular.eip_8430_transaction == nil
      assert preloaded_regular.resolved_payer_address_hash == nil

      assert preloaded_second.hash == second.hash
      assert preloaded_second.eip_8430_transaction.transaction_hash == second.hash
      assert preloaded_second.resolved_payer_address_hash == second_row.resolved_payer_address_hash

      assert preloaded_without_row.hash == without_row.hash
      assert preloaded_without_row.eip_8430_transaction == nil
      assert preloaded_without_row.resolved_payer_address_hash == nil
    end

    test "removes the receipt values of a transaction that became pending after a reorg" do
      mined = :transaction |> insert(type: 0x79, to_address: nil) |> with_block()
      mined_row = insert(:eip_8430_transaction, transaction: mined, committed_phases_count: 2)
      pending = insert(:transaction, type: 0x79, to_address: nil)
      insert(:eip_8430_transaction, transaction: pending, nonce_key: 5, committed_phases_count: 2)

      assert [preloaded_mined, preloaded_pending] = Transaction.preload_eip_8430_transactions([mined, pending], [])

      assert preloaded_mined.resolved_payer_address_hash == mined_row.resolved_payer_address_hash
      assert preloaded_mined.eip_8430_transaction.committed_phases_count == 2

      assert preloaded_pending.resolved_payer_address_hash == nil
      assert preloaded_pending.eip_8430_transaction.resolved_payer_address_hash == nil
      assert preloaded_pending.eip_8430_transaction.committed_phases_count == nil
      assert Decimal.eq?(preloaded_pending.eip_8430_transaction.nonce_key, 5)
    end

    test "returns an item that is not a transaction without change" do
      transaction = insert(:transaction, type: 0x79, to_address: nil)
      insert(:eip_8430_transaction, transaction: transaction)
      other_item = {:emission_reward, :validator_reward}

      assert [^other_item, %Transaction{eip_8430_transaction: %{}}] =
               Transaction.preload_eip_8430_transactions([other_item, transaction], [])
    end

    test "returns an empty list for an empty list" do
      assert Transaction.preload_eip_8430_transactions([], []) == []
    end
  end

  describe "apply_filter_by_type_to_transactions/2" do
    test "the contract_creation filter does not select an EIP-8430 transaction" do
      insert(:transaction, type: 0x79, to_address: nil)
      creation_with_type = insert(:transaction, type: 2, to_address: nil)
      creation_without_type = insert(:transaction, type: nil, to_address: nil)
      insert(:transaction, type: 2)

      selected_hashes =
        Transaction
        |> Transaction.apply_filter_by_type_to_transactions([:contract_creation])
        |> Repo.all()
        |> Enum.map(& &1.hash)

      assert Enum.sort(selected_hashes) == Enum.sort([creation_with_type.hash, creation_without_type.hash])
    end
  end

  describe "Utils.JSON.encode!/1" do
    test "encodes transaction input" do
      assert %{
               insert(:transaction)
               | input: %Explorer.Chain.Data{
                   bytes:
                     <<169, 5, 156, 187, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 193, 108, 45, 196, 42, 228, 149, 239, 119,
                       191, 128, 248>>
                 }
             }
             |> Utils.JSON.encode!()
    end
  end

  describe "address_to_transactions_tasks_range_of_blocks/2" do
    test "returns empty extremums if no transactions" do
      address = insert(:address)

      extremums = Transaction.address_to_transactions_tasks_range_of_blocks(address.hash, [])

      assert extremums == %{
               :min_block_number => nil,
               :max_block_number => 0
             }
    end

    test "returns correct extremums for from_address" do
      address = insert(:address)

      :transaction
      |> insert(from_address: address)
      |> with_block(insert(:block, number: 1000))

      extremums = Transaction.address_to_transactions_tasks_range_of_blocks(address.hash, [])

      assert extremums == %{
               :min_block_number => 1000,
               :max_block_number => 1000
             }
    end

    test "returns correct extremums for to_address" do
      address = insert(:address)

      :transaction
      |> insert(to_address: address)
      |> with_block(insert(:block, number: 1000))

      extremums = Transaction.address_to_transactions_tasks_range_of_blocks(address.hash, [])

      assert extremums == %{
               :min_block_number => 1000,
               :max_block_number => 1000
             }
    end

    test "returns correct extremums for created_contract_address" do
      address = insert(:address)

      :transaction
      |> insert(created_contract_address: address)
      |> with_block(insert(:block, number: 1000))

      extremums = Transaction.address_to_transactions_tasks_range_of_blocks(address.hash, [])

      assert extremums == %{
               :min_block_number => 1000,
               :max_block_number => 1000
             }
    end

    test "returns correct extremums for multiple number of transactions" do
      address = insert(:address)

      :transaction
      |> insert(created_contract_address: address)
      |> with_block(insert(:block, number: 1000))

      :transaction
      |> insert(created_contract_address: address)
      |> with_block(insert(:block, number: 999))

      :transaction
      |> insert(created_contract_address: address)
      |> with_block(insert(:block, number: 1003))

      :transaction
      |> insert(from_address: address)
      |> with_block(insert(:block, number: 1001))

      :transaction
      |> insert(from_address: address)
      |> with_block(insert(:block, number: 1004))

      :transaction
      |> insert(to_address: address)
      |> with_block(insert(:block, number: 1002))

      :transaction
      |> insert(to_address: address)
      |> with_block(insert(:block, number: 998))

      extremums = Transaction.address_to_transactions_tasks_range_of_blocks(address.hash, [])

      assert extremums == %{
               :min_block_number => 998,
               :max_block_number => 1004
             }
    end
  end

  describe "address_to_transactions_with_rewards/2" do
    test "without transactions" do
      %Address{hash: address_hash} = insert(:address)

      assert Repo.aggregate(Transaction, :count, :hash) == 0

      assert [] == Transaction.address_to_transactions_with_rewards(address_hash)
    end

    test "with from transactions" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      assert [transaction] ==
               Transaction.address_to_transactions_with_rewards(address_hash, direction: :from)
               |> Repo.preload([:block, :to_address, :from_address])
    end

    test "with to transactions" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      assert [transaction] ==
               Transaction.address_to_transactions_with_rewards(address_hash, direction: :to)
               |> Repo.preload([:block, :to_address, :from_address])
    end

    test "with to and from transactions and direction: :from" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      # only contains "from" transaction
      assert [transaction] ==
               Transaction.address_to_transactions_with_rewards(address_hash, direction: :from)
               |> Repo.preload([:block, :to_address, :from_address])
    end

    test "with to and from transactions and direction: :to" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(to_address: address)
        |> with_block()

      assert [transaction] ==
               Transaction.address_to_transactions_with_rewards(address_hash, direction: :to)
               |> Repo.preload([:block, :to_address, :from_address])
    end

    test "with to and from transactions and no :direction option" do
      %Address{hash: address_hash} = address = insert(:address)
      block = insert(:block)

      transaction1 =
        :transaction
        |> insert(to_address: address)
        |> with_block(block)

      transaction2 =
        :transaction
        |> insert(from_address: address)
        |> with_block(block)

      assert [transaction2, transaction1] ==
               Transaction.address_to_transactions_with_rewards(address_hash)
               |> Repo.preload([:block, :to_address, :from_address])
    end

    test "does not include non-contract-creation parent transactions" do
      transaction =
        %Transaction{} =
        :transaction
        |> insert()
        |> with_block()

      %InternalTransaction{created_contract_address: address} =
        insert(:internal_transaction_create,
          index: 0,
          block_number: transaction.block_number,
          transaction_index: transaction.index
        )

      assert [] == Transaction.address_to_transactions_with_rewards(address.hash)
    end

    test "returns transactions that have token transfers for the given to_address" do
      %Address{hash: address_hash} = address = insert(:address)

      transaction =
        :transaction
        |> insert(to_address: address, to_address_hash: address.hash)
        |> with_block()

      insert(
        :token_transfer,
        to_address: address,
        transaction: transaction
      )

      assert [transaction.hash] ==
               Transaction.address_to_transactions_with_rewards(address_hash)
               |> Enum.map(& &1.hash)
    end

    test "with transactions can be paginated" do
      %Address{hash: address_hash} = address = insert(:address)

      second_page_hashes =
        2
        |> insert_list(:transaction, from_address: address)
        |> with_block()
        |> Enum.map(& &1.hash)

      %Transaction{block_number: block_number, index: index} =
        :transaction
        |> insert(from_address: address)
        |> with_block()

      assert second_page_hashes ==
               address_hash
               |> Transaction.address_to_transactions_with_rewards(
                 paging_options: %PagingOptions{
                   key: {block_number, index},
                   page_size: 2
                 }
               )
               |> Enum.map(& &1.hash)
               |> Enum.reverse()
    end

    test "returns results in reverse chronological order by block number and transaction index" do
      %Address{hash: address_hash} = address = insert(:address)

      a_block = insert(:block, number: 6000)

      %Transaction{hash: first} =
        :transaction
        |> insert(to_address: address)
        |> with_block(a_block)

      %Transaction{hash: second} =
        :transaction
        |> insert(to_address: address)
        |> with_block(a_block)

      %Transaction{hash: third} =
        :transaction
        |> insert(to_address: address)
        |> with_block(a_block)

      %Transaction{hash: fourth} =
        :transaction
        |> insert(to_address: address)
        |> with_block(a_block)

      b_block = insert(:block, number: 2000)

      %Transaction{hash: fifth} =
        :transaction
        |> insert(to_address: address)
        |> with_block(b_block)

      %Transaction{hash: sixth} =
        :transaction
        |> insert(to_address: address)
        |> with_block(b_block)

      result =
        address_hash
        |> Transaction.address_to_transactions_with_rewards()
        |> Enum.map(& &1.hash)

      assert [fourth, third, second, first, sixth, fifth] == result
    end

    test "with emission rewards" do
      Application.put_env(:block_scout_web, BlockScoutWeb.Chain, has_emission_funds: true)

      Application.put_env(:explorer, Explorer.Chain.Block.Reward,
        validators_contract_address: "0x0000000000000000000000000000000000000005",
        keys_manager_contract_address: "0x0000000000000000000000000000000000000006"
      )

      consumer_pid = start_supervised!(Explorer.Chain.Fetcher.FetchValidatorInfoOnDemand)
      :erlang.trace(consumer_pid, true, [:receive])

      block = insert(:block)

      block_miner_hash_string = Base.encode16(block.miner_hash.bytes, case: :lower)
      block_miner_hash = block.miner_hash

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :validator
      )

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :emission_funds
      )

      # isValidator => true
      expect(
        EthereumJSONRPC.Mox,
        :json_rpc,
        fn [%{id: id, method: _, params: [%{data: _, to: _}, _]}], _options ->
          {:ok,
           [%{id: id, jsonrpc: "2.0", result: "0x0000000000000000000000000000000000000000000000000000000000000001"}]}
        end
      )

      # getPayoutByMining => 0x0000000000000000000000000000000000000001
      expect(
        EthereumJSONRPC.Mox,
        :json_rpc,
        fn [%{id: id, method: _, params: [%{data: _, to: _}, _]}], _options ->
          {:ok, [%{id: id, result: "0x000000000000000000000000" <> block_miner_hash_string}]}
        end
      )

      res = Transaction.address_to_transactions_with_rewards(block.miner.hash)
      assert [{_, _}] = res

      assert_receive {:trace, ^consumer_pid, :receive, {:"$gen_cast", {:fetch_or_update, ^block_miner_hash}}}, 1000
      :timer.sleep(500)

      on_exit(fn ->
        Application.put_env(:block_scout_web, BlockScoutWeb.Chain, has_emission_funds: false)

        Application.put_env(:explorer, Explorer.Chain.Block.Reward,
          validators_contract_address: nil,
          keys_manager_contract_address: nil
        )
      end)
    end

    test "with emission rewards and transactions" do
      Application.put_env(:block_scout_web, BlockScoutWeb.Chain, has_emission_funds: true)

      Application.put_env(:explorer, Explorer.Chain.Block.Reward,
        validators_contract_address: "0x0000000000000000000000000000000000000005",
        keys_manager_contract_address: "0x0000000000000000000000000000000000000006"
      )

      consumer_pid = start_supervised!(Explorer.Chain.Fetcher.FetchValidatorInfoOnDemand)
      :erlang.trace(consumer_pid, true, [:receive])

      block = insert(:block)

      block_miner_hash_string = Base.encode16(block.miner_hash.bytes, case: :lower)
      block_miner_hash = block.miner_hash

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :validator
      )

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :emission_funds
      )

      :transaction
      |> insert(to_address: block.miner)
      |> with_block(block)
      |> Repo.preload(:token_transfers)

      # isValidator => true
      expect(
        EthereumJSONRPC.Mox,
        :json_rpc,
        fn [%{id: id, method: _, params: [%{data: _, to: _}, _]}], _options ->
          {:ok,
           [%{id: id, jsonrpc: "2.0", result: "0x0000000000000000000000000000000000000000000000000000000000000001"}]}
        end
      )

      # getPayoutByMining => 0x0000000000000000000000000000000000000001
      expect(
        EthereumJSONRPC.Mox,
        :json_rpc,
        fn [%{id: id, method: _, params: [%{data: _, to: _}, _]}], _options ->
          {:ok, [%{id: id, result: "0x000000000000000000000000" <> block_miner_hash_string}]}
        end
      )

      assert [_, {_, _}] = Transaction.address_to_transactions_with_rewards(block.miner.hash, direction: :to)

      assert_receive {:trace, ^consumer_pid, :receive, {:"$gen_cast", {:fetch_or_update, ^block_miner_hash}}}, 1000
      :timer.sleep(500)

      on_exit(fn ->
        Application.put_env(:block_scout_web, BlockScoutWeb.Chain, has_emission_funds: false)

        Application.put_env(:explorer, Explorer.Chain.Block.Reward,
          validators_contract_address: nil,
          keys_manager_contract_address: nil
        )
      end)
    end

    test "with transactions if rewards are not in the range of blocks" do
      Application.put_env(:block_scout_web, BlockScoutWeb.Chain, has_emission_funds: true)

      block = insert(:block)

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :validator
      )

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :emission_funds
      )

      :transaction
      |> insert(from_address: block.miner)
      |> with_block()
      |> Repo.preload(:token_transfers)

      assert [_] = Transaction.address_to_transactions_with_rewards(block.miner.hash, direction: :from)

      Application.put_env(:block_scout_web, BlockScoutWeb.Chain, has_emission_funds: false)
    end

    test "with emissions rewards, but feature disabled" do
      Application.put_env(:block_scout_web, BlockScoutWeb.Chain, has_emission_funds: false)

      block = insert(:block)

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :validator
      )

      insert(
        :reward,
        address_hash: block.miner_hash,
        block_hash: block.hash,
        address_type: :emission_funds
      )

      assert [] == Transaction.address_to_transactions_with_rewards(block.miner.hash)
    end
  end

  describe "fee/2" do
    test "is_nil(gas_price), is_nil(gas_used)" do
      assert {:maximum, nil} == Transaction.fee(%Transaction{gas: 100_500, gas_price: nil, gas_used: nil}, :wei)
    end

    test "not is_nil(gas_price), is_nil(gas_used)" do
      assert {:maximum, Decimal.new("20100000")} ==
               Transaction.fee(
                 %Transaction{gas: 100_500, gas_price: %Explorer.Chain.Wei{value: 200}, gas_used: nil},
                 :wei
               )
    end

    test "is_nil(gas_price), not is_nil(gas_used)" do
      transaction = %Transaction{
        gas_price: nil,
        max_priority_fee_per_gas: %Explorer.Chain.Wei{value: 10_000_000_000},
        max_fee_per_gas: %Explorer.Chain.Wei{value: 63_000_000_000},
        gas_used: Decimal.new(100),
        block: %{base_fee_per_gas: %Explorer.Chain.Wei{value: 42_000_000_000}}
      }

      if Application.get_env(:explorer, :chain_type) == :optimism do
        assert {:actual, nil} ==
                 Transaction.fee(
                   transaction,
                   :wei
                 )
      else
        assert {:actual, Decimal.new("5200000000000")} ==
                 Transaction.fee(
                   transaction,
                   :wei
                 )
      end
    end

    test "not is_nil(gas_price), not is_nil(gas_used)" do
      assert {:actual, Decimal.new("6")} ==
               Transaction.fee(
                 %Transaction{gas_price: %Explorer.Chain.Wei{value: 2}, gas_used: Decimal.new(3)},
                 :wei
               )
    end
  end

  if Application.compile_env(:explorer, :chain_type) == :eden do
    describe "calls_value_by_recipient/1" do
      test "sums up the values of the batched calls per recipient" do
        first_recipient = "0x11f60a633dd30a8d1a26dd6e20167a9293fb4647"
        second_recipient = "0xcfc096e58b1f858e5a3ee88ecaeccb2b464625b5"

        transaction = %Transaction{
          calls: [
            %{"to" => first_recipient, "value" => 1, "input" => "0x"},
            %{"to" => second_recipient, "value" => 2, "input" => "0x"},
            %{"to" => first_recipient, "value" => 3, "input" => "0x"}
          ]
        }

        assert %{} = values = Transaction.calls_value_by_recipient(transaction)

        assert Map.new(values, fn {address_hash, value} -> {to_string(address_hash), to_string(value.value)} end) ==
                 %{first_recipient => "4", second_recipient => "2"}
      end

      test "skips the calls without a recipient" do
        transaction = %Transaction{calls: [%{"to" => nil, "value" => 1, "input" => "0x"}]}

        assert Transaction.calls_value_by_recipient(transaction) == %{}
      end

      test "returns an empty map for the transactions which are not sponsored ones" do
        assert Transaction.calls_value_by_recipient(%Transaction{calls: nil}) == %{}
      end
    end
  end

  describe "get_method_name/1" do
    test "returns method name for transaction with input data starting with 0x" do
      transaction =
        :transaction |> insert(input: "0x3078f1140ab0ba")

      assert "0x3078f114" == Transaction.get_method_name(transaction)
    end
  end

  describe "recent_collated_transactions/1" do
    test "with no collated transactions it returns an empty list" do
      assert [] == Transaction.recent_collated_transactions(true)
    end

    test "it excludes pending transactions" do
      insert(:transaction)
      assert [] == Transaction.recent_collated_transactions(true)
    end

    test "returns a list of recent collated transactions" do
      newest_first_transactions =
        50
        |> insert_list(:transaction)
        |> with_block()
        |> Enum.reverse()

      oldest_seen = Enum.at(newest_first_transactions, 9)
      paging_options = %Explorer.PagingOptions{page_size: 10, key: {oldest_seen.block_number, oldest_seen.index}}

      recent_collated_transactions =
        Transaction.recent_collated_transactions(true, paging_options: paging_options)

      assert length(recent_collated_transactions) == 10
      assert hd(recent_collated_transactions).hash == Enum.at(newest_first_transactions, 10).hash
    end

    test "returns transactions with token_transfers preloaded" do
      address = insert(:address)
      token_contract_address = insert(:contract_address)
      token = insert(:token, contract_address: token_contract_address)

      transaction =
        :transaction
        |> insert()
        |> with_block()

      insert_list(
        2,
        :token_transfer,
        to_address: address,
        transaction: transaction,
        token_contract_address: token_contract_address,
        token: token,
        block: transaction.block
      )

      fetched_transaction = List.first(Explorer.Chain.Transaction.recent_collated_transactions(true))
      assert fetched_transaction.hash == transaction.hash
      assert length(fetched_transaction.token_transfers) == 2
    end
  end

  describe "update_replaced_transactions/2" do
    test "update replaced transactions" do
      replaced_transaction_hash = "0x2a263224a95275d77bc30a7e131bc64d948777946a790c0915ab293791fbcb61"

      address = insert(:address, hash: "0xb7cffe2ac19b9d5705a24cbe14fef5663af905a6")

      insert(:transaction,
        from_address: address,
        nonce: 1,
        block_hash: nil,
        index: nil,
        block_number: nil,
        hash: replaced_transaction_hash
      )

      mined_transaction_hash = "0x1a263224a95275d77bc30a7e131bc64d948777946a790c0915ab293791fbcb61"
      block = insert(:block)

      mined_transaction =
        insert(:transaction,
          from_address: address,
          nonce: 1,
          index: 0,
          block_hash: block.hash,
          block_number: block.number,
          cumulative_gas_used: 1,
          gas_used: 1,
          hash: mined_transaction_hash
        )

      second_mined_transaction_hash = "0x3a263224a95275d77bc30a7e131bc64d948777946a790c0915ab293791fbcb61"
      second_block = insert(:block)

      insert(:transaction,
        from_address: address,
        nonce: 1,
        index: 0,
        block_hash: second_block.hash,
        block_number: second_block.number,
        cumulative_gas_used: 1,
        gas_used: 1,
        hash: second_mined_transaction_hash
      )

      {1, _} =
        Transaction.update_replaced_transactions([
          %{
            block_hash: mined_transaction.block_hash,
            nonce: mined_transaction.nonce,
            from_address_hash: mined_transaction.from_address_hash,
            hash: mined_transaction.hash
          }
        ])

      replaced_transaction = Repo.get(Transaction, replaced_transaction_hash)

      assert replaced_transaction.status == :error
      assert replaced_transaction.error == "dropped/replaced"

      found_mined_transaction = Repo.get(Transaction, mined_transaction_hash)

      assert found_mined_transaction.status == nil
      assert found_mined_transaction.error == nil

      second_mined_transaction = Repo.get(Transaction, second_mined_transaction_hash)

      assert second_mined_transaction.status == nil
      assert second_mined_transaction.error == nil
    end

    for {description, pending_options, mined_options, expected} <- @nonce_channel_scenarios do
      test description do
        {pending, mined} = insert_replacement_candidates(unquote(pending_options), unquote(mined_options))

        assert replaced?(:update_replaced_transactions, pending, mined) == unquote(expected)
        assert %Transaction{error: nil} = Repo.get(Transaction, mined.hash)
      end
    end

    test "applies the rule for each of two mined transactions with the same nonce in different nonce channels" do
      address = insert(:address)

      mined_in_channel_1 = insert_replacement_candidate(:mined, address, type: 0x79, nonce_key: 1)
      mined_in_channel_2 = insert_replacement_candidate(:mined, address, type: 0x79, nonce_key: 2)

      pending_in_channel_1 = insert_replacement_candidate(:pending, address, type: 0x79, nonce_key: 1)
      pending_in_channel_2 = insert_replacement_candidate(:pending, address, type: 0x79, nonce_key: 2)
      pending_in_channel_3 = insert_replacement_candidate(:pending, address, type: 0x79, nonce_key: 3)

      assert {2, _} =
               Transaction.update_replaced_transactions([
                 mined_entry(mined_in_channel_1),
                 mined_entry(mined_in_channel_2)
               ])

      assert %Transaction{error: "dropped/replaced"} = Repo.get(Transaction, pending_in_channel_1.hash)
      assert %Transaction{error: "dropped/replaced"} = Repo.get(Transaction, pending_in_channel_2.hash)
      assert %Transaction{error: nil} = Repo.get(Transaction, pending_in_channel_3.hash)
    end

    test "does not apply the rule if the mined transaction is not in a block now" do
      address = insert(:address)
      block = insert(:block)

      # A reorg removed the block of this transaction after the entry was made.
      transaction_without_block = insert_replacement_candidate(:pending, address, [])
      pending = insert_replacement_candidate(:pending, address, [])

      assert {0, _} =
               Transaction.update_replaced_transactions([
                 %{
                   block_hash: block.hash,
                   nonce: transaction_without_block.nonce,
                   from_address_hash: transaction_without_block.from_address_hash,
                   hash: transaction_without_block.hash
                 }
               ])

      assert %Transaction{error: nil} = Repo.get(Transaction, pending.hash)
      assert %Transaction{error: nil} = Repo.get(Transaction, transaction_without_block.hash)
    end
  end

  describe "find_and_update_replaced_transactions/2" do
    for {description, pending_options, mined_options, expected} <- @nonce_channel_scenarios do
      test description do
        {pending, mined} = insert_replacement_candidates(unquote(pending_options), unquote(mined_options))

        assert replaced?(:find_and_update_replaced_transactions, pending, mined) == unquote(expected)
        assert %Transaction{error: nil} = Repo.get(Transaction, mined.hash)
      end
    end

    test "returns no updates for an empty list" do
      assert {0, []} = Transaction.find_and_update_replaced_transactions([])
    end
  end

  describe "replaced_pending_transactions_query/1" do
    for {description, pending_options, mined_options, expected} <- @nonce_channel_scenarios do
      test description do
        {pending, mined} = insert_replacement_candidates(unquote(pending_options), unquote(mined_options))

        assert replaced?(:replaced_pending_transactions_query, pending, mined) == unquote(expected)
      end
    end

    test "does not return a transaction that is marked as dropped/replaced" do
      {pending, _mined} = insert_replacement_candidates([], [])

      pending
      |> Changeset.change(error: "dropped/replaced", status: :error)
      |> Repo.update!()

      assert Transaction |> Transaction.replaced_pending_transactions_query() |> Repo.all() == []
    end
  end

  describe "pending_transactions/0" do
    test "without transactions" do
      assert [] = Transaction.recent_pending_transactions()
    end

    test "with transactions" do
      %Transaction{hash: hash} = insert(:transaction)

      assert [%Transaction{hash: ^hash}] = Transaction.recent_pending_transactions()
    end

    test "with transactions can be paginated" do
      second_page_hashes =
        50
        |> insert_list(:transaction)
        |> Enum.map(& &1.hash)

      %Transaction{inserted_at: inserted_at, hash: hash} = insert(:transaction)

      assert second_page_hashes ==
               [paging_options: %PagingOptions{key: {inserted_at, hash}, page_size: 50}]
               |> Transaction.recent_pending_transactions()
               |> Enum.map(& &1.hash)
               |> Enum.reverse()
    end
  end

  describe "filter_non_traceable_transactions/1" do
    test "does not raise when transaction params do not include type on zetachain" do
      chain_type = Application.get_env(:explorer, :chain_type)
      Application.put_env(:explorer, :chain_type, :zetachain)

      on_exit(fn -> Application.put_env(:explorer, :chain_type, chain_type) end)

      transaction_params = %{block_number: 13_393_871, hash: "0x123", index: 427}

      assert [transaction_params] == Transaction.filter_non_traceable_transactions([transaction_params])
    end
  end

  # Inserts a pending transaction and a mined transaction of one sender with the same `nonce`.
  # See `@nonce_channel_scenarios` for the options.
  defp insert_replacement_candidates(pending_options, mined_options) do
    address = insert(:address)

    pending = insert_replacement_candidate(:pending, address, pending_options)
    mined = insert_replacement_candidate(:mined, address, mined_options)

    {pending, mined}
  end

  defp insert_replacement_candidate(kind, address, options) do
    transaction =
      insert(:transaction,
        from_address: address,
        nonce: Keyword.get(options, :nonce, 7),
        type: Keyword.get(options, :type)
      )

    transaction =
      case kind do
        :pending -> transaction
        :mined -> with_block(transaction, status: :ok)
      end

    case Keyword.fetch(options, :nonce_key) do
      {:ok, nonce_key} -> insert(:eip_8430_transaction, transaction: transaction, nonce_key: nonce_key)
      :error -> :ok
    end

    transaction
  end

  # The entry of a mined transaction in the form that `Indexer.Fetcher.ReplacedTransaction` builds.
  defp mined_entry(%Transaction{} = mined) do
    Map.take(mined, [:block_hash, :nonce, :from_address_hash, :hash])
  end

  # Runs the given function of the `dropped/replaced` rule and tells if it selects the pending
  # transaction as replaced.
  defp replaced?(:update_replaced_transactions, pending, mined) do
    Transaction.update_replaced_transactions([mined_entry(mined)])

    Repo.get(Transaction, pending.hash).error == "dropped/replaced"
  end

  defp replaced?(:find_and_update_replaced_transactions, pending, _mined) do
    Transaction.find_and_update_replaced_transactions([Map.take(pending, [:hash, :nonce, :from_address_hash])])

    Repo.get(Transaction, pending.hash).error == "dropped/replaced"
  end

  defp replaced?(:replaced_pending_transactions_query, pending, _mined) do
    Transaction
    |> Transaction.replaced_pending_transactions_query()
    |> Repo.all()
    |> Enum.any?(&(&1.hash == pending.hash))
  end
end
