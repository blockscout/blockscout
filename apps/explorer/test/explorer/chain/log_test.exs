# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.LogTest do
  use Explorer.DataCase

  import Mox

  alias Ecto.Changeset
  alias Explorer.Chain
  alias Explorer.Chain.{Address, Data, Log, SmartContract}
  alias Explorer.SmartContract.SigProviderInterface
  alias Explorer.Utility.LogFirstTopic

  @first_topic_hex_string_1 "0x7fcf532c15f0a6db0bd6d0e038bea71d30d808c7d98cb3bf7268a95bf5081b65"
  @transfer_topic "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
  @unknown_topic "0x1111111111111111111111111111111111111111111111111111111111111111"

  defp topic(topic_hex_string) do
    {:ok, topic} = Explorer.Chain.Hash.Full.cast(topic_hex_string)
    topic
  end

  setup :set_mox_from_context

  doctest Log

  setup :verify_on_exit!

  describe "changeset/2" do
    test "accepts valid attributes" do
      params =
        params_for(:log,
          address_hash: build(:address).hash,
          transaction_hash: build(:transaction).hash,
          block_hash: build(:block).hash
        )

      assert %Changeset{valid?: true} = Log.changeset(%Log{}, params)
    end

    test "rejects missing attributes" do
      params = params_for(:log, compressed_data: nil)
      changeset = Log.changeset(%Log{}, params)
      refute changeset.valid?
    end

    test "accepts optional attributes" do
      %LogFirstTopic{id: first_topic_id} = LogFirstTopic.find_or_create(topic(@first_topic_hex_string_1))

      params = Map.put(params_for(:log, address_hash: build(:address).hash), :first_topic_id, first_topic_id)

      result = Log.changeset(%Log{}, params)

      assert result.valid? == true
      assert result.changes.first_topic_id == first_topic_id
    end

    test "assigns optional attributes" do
      params = Map.put(params_for(:log), :second_topic, topic(@first_topic_hex_string_1))
      changeset = Log.changeset(%Log{}, params)
      assert changeset.changes.second_topic === topic(@first_topic_hex_string_1)
    end
  end

  describe "decode/2" do
    test "that a contract call transaction that has no verified contract returns a commensurate error" do
      transaction =
        :transaction
        |> insert(to_address: insert(:contract_address))
        |> Repo.preload(to_address: :smart_contract)

      log = insert(:log, transaction: transaction)

      assert {{:error, :could_not_decode}, _} = Log.decode(log, transaction, [], false, false, [])
    end

    test "that a contract call transaction that has a verified contract returns the decoded input data" do
      to_address = insert(:address, contract_code: "0x")

      abi = [
        %{
          "anonymous" => false,
          "inputs" => [
            %{"indexed" => true, "name" => "_from_human", "type" => "string"},
            %{"indexed" => false, "name" => "_number", "type" => "uint256"},
            %{"indexed" => true, "name" => "_belly", "type" => "bool"}
          ],
          "name" => "WantsPets",
          "type" => "event"
        }
      ]

      insert(:smart_contract,
        abi: abi,
        address_hash: to_address.hash,
        contract_code_md5: "123"
      )

      topic1_bytes = ExKeccak.hash_256("WantsPets(string,uint256,bool)")
      topic1 = "0x" <> Base.encode16(topic1_bytes, case: :lower)
      topic2_bytes = ExKeccak.hash_256("bob")
      topic2 = "0x" <> Base.encode16(topic2_bytes, case: :lower)
      topic3 = "0x0000000000000000000000000000000000000000000000000000000000000001"
      data = "0x0000000000000000000000000000000000000000000000000000000000000000"

      transaction =
        :transaction_to_verified_contract
        |> insert(to_address: to_address)
        |> Repo.preload(to_address: :smart_contract)

      log =
        insert(:log,
          address: to_address,
          transaction: transaction,
          first_topic: topic(topic1),
          second_topic: topic(topic2),
          third_topic: topic(topic3),
          fourth_topic: nil,
          data: data
        )

      assert {{:ok, "eb9b3c4c", "WantsPets(string indexed _from_human, uint256 _number, bool indexed _belly)",
               [
                 {"_from_human", "string", true,
                  {:dynamic,
                   <<56, 228, 122, 123, 113, 157, 206, 99, 102, 42, 234, 244, 52, 64, 50, 111, 85, 27, 138, 126, 225,
                     152, 206, 227, 92, 181, 213, 23, 242, 210, 150, 162>>}},
                 {"_number", "uint256", false, 0},
                 {"_belly", "bool", true, true}
               ]}, _} = Log.decode(log, transaction, [], false, false, abi)
    end

    test "replace arg names with argN if it's empty string" do
      to_address = insert(:address, contract_code: "0x")

      abi = [
        %{
          "anonymous" => false,
          "inputs" => [
            %{"indexed" => true, "name" => "", "type" => "string"},
            %{"indexed" => false, "name" => "", "type" => "uint256"},
            %{"indexed" => true, "name" => "", "type" => "bool"}
          ],
          "name" => "WantsPets",
          "type" => "event"
        }
      ]

      insert(:smart_contract,
        abi: abi,
        address_hash: to_address.hash,
        contract_code_md5: "123"
      )

      topic1_bytes = ExKeccak.hash_256("WantsPets(string,uint256,bool)")
      topic1 = "0x" <> Base.encode16(topic1_bytes, case: :lower)
      topic2_bytes = ExKeccak.hash_256("bob")
      topic2 = "0x" <> Base.encode16(topic2_bytes, case: :lower)
      topic3 = "0x0000000000000000000000000000000000000000000000000000000000000001"
      data = "0x0000000000000000000000000000000000000000000000000000000000000000"

      transaction =
        :transaction_to_verified_contract
        |> insert(to_address: to_address)
        |> Repo.preload(to_address: :smart_contract)

      log =
        insert(:log,
          address: to_address,
          transaction: transaction,
          first_topic: topic(topic1),
          second_topic: topic(topic2),
          third_topic: topic(topic3),
          fourth_topic: nil,
          data: data
        )

      assert {{:ok, "eb9b3c4c", "WantsPets(string indexed arg0, uint256 arg1, bool indexed arg2)",
               [
                 {"arg0", "string", true,
                  {:dynamic,
                   <<56, 228, 122, 123, 113, 157, 206, 99, 102, 42, 234, 244, 52, 64, 50, 111, 85, 27, 138, 126, 225,
                     152, 206, 227, 92, 181, 213, 23, 242, 210, 150, 162>>}},
                 {"arg1", "uint256", false, 0},
                 {"arg2", "bool", true, true}
               ]}, _} = Log.decode(log, transaction, [], false, false, abi)
    end

    test "finds decoding candidates" do
      abi = [
        %{
          "anonymous" => false,
          "inputs" => [
            %{"indexed" => true, "name" => "_from_human", "type" => "string"},
            %{"indexed" => false, "name" => "_number", "type" => "uint256"},
            %{"indexed" => true, "name" => "_belly", "type" => "bool"}
          ],
          "name" => "WantsPets",
          "type" => "event"
        }
      ]

      params =
        params_for(:smart_contract, %{
          abi: abi
        })

      # changeset has a callback to insert contract methods
      %SmartContract{}
      |> SmartContract.changeset(params)
      |> Repo.insert!()

      topic1_bytes = ExKeccak.hash_256("WantsPets(string,uint256,bool)")
      topic1 = "0x" <> Base.encode16(topic1_bytes, case: :lower)
      topic2_bytes = ExKeccak.hash_256("bob")
      topic2 = "0x" <> Base.encode16(topic2_bytes, case: :lower)
      topic3 = "0x0000000000000000000000000000000000000000000000000000000000000001"
      data = "0x0000000000000000000000000000000000000000000000000000000000000000"

      transaction = insert(:transaction)

      log =
        insert(:log,
          transaction: transaction,
          first_topic: topic(topic1),
          second_topic: topic(topic2),
          third_topic: topic(topic3),
          fourth_topic: nil,
          data: data
        )

      assert {{:ok, "eb9b3c4c", "WantsPets(string indexed _from_human, uint256 _number, bool indexed _belly)",
               [
                 {"_from_human", "string", true,
                  {:dynamic,
                   <<56, 228, 122, 123, 113, 157, 206, 99, 102, 42, 234, 244, 52, 64, 50, 111, 85, 27, 138, 126, 225,
                     152, 206, 227, 92, 181, 213, 23, 242, 210, 150, 162>>}},
                 {"_number", "uint256", false, 0},
                 {"_belly", "bool", true, true}
               ]}, _} = Log.decode(log, transaction, [], false, false, abi)
    end
  end

  describe "fetch_logs_by_transactions_and_first_topic/3" do
    test "returns one log per transaction, the one with the lowest index" do
      block = insert(:block)

      [with_log, with_two_logs, without_log] =
        for index <- 0..2, do: :transaction |> insert() |> with_block(block, index: index)

      pending = insert(:transaction)
      %Address{hash: address_hash} = address = insert(:address)
      first_topic = topic(@first_topic_hex_string_1)
      data = %Data{bytes: <<1, 2, 3>>}

      insert_optimized_log(with_log, address, first_topic, data)

      for index <- 10..11 do
        insert(:log,
          transaction: with_two_logs,
          block: block,
          block_number: block.number,
          index: index,
          first_topic: first_topic
        )
      end

      insert(:log, transaction: without_log, block: block, block_number: block.number, index: 20)

      logs =
        Log.fetch_logs_by_transactions_and_first_topic([with_log, with_two_logs, without_log, pending], first_topic,
          api?: true
        )

      assert Enum.sort(Map.keys(logs)) == Enum.sort([with_log.hash, with_two_logs.hash])
      assert %Log{address_hash: ^address_hash, first_topic: ^first_topic, data: ^data} = logs[with_log.hash]
      assert %Log{index: 10, first_topic: ^first_topic} = logs[with_two_logs.hash]
    end

    test "makes no query for pending transactions" do
      assert %{} ==
               Log.fetch_logs_by_transactions_and_first_topic([insert(:transaction)], topic(@first_topic_hex_string_1))
    end
  end

  describe "fetch_log_by_transaction_and_first_topic/3" do
    test "restores the fields of a log stored in the optimized format" do
      transaction = :transaction |> insert() |> with_block()
      %Address{hash: address_hash} = address = insert(:address)
      first_topic = topic(@first_topic_hex_string_1)
      data = %Data{bytes: <<1, 2, 3>>}

      insert_optimized_log(transaction, address, first_topic, data)

      assert %Log{address_hash: ^address_hash, first_topic: ^first_topic, data: ^data} =
               Log.fetch_log_by_transaction_and_first_topic(transaction, first_topic, api?: true)
    end

    test "returns nil when there is no such log" do
      transaction = :transaction |> insert() |> with_block()

      assert is_nil(Log.fetch_log_by_transaction_and_first_topic(transaction, topic(@first_topic_hex_string_1)))
    end
  end

  describe "Chain.transactions_to_logs/2 with log index ranges" do
    test "restores the fields of logs stored in the optimized format" do
      transaction = :transaction |> insert() |> with_block() |> Repo.preload(:block)
      %Address{hash: address_hash} = address = insert(:address)
      first_topic = topic(@first_topic_hex_string_1)
      data = %Data{bytes: <<1, 2, 3>>}

      log = insert_optimized_log(transaction, address, first_topic, data)
      logs = Chain.transactions_to_logs([transaction], log_index_ranges: [log.index..log.index], api?: true)

      assert [%Log{address_hash: ^address_hash, first_topic: ^first_topic, data: ^data}] = logs[transaction.hash]
    end
  end

  describe "prepare_optimized_fields/2" do
    test "restores the fields of logs stored in the optimized format" do
      transaction = :transaction |> insert() |> with_block()
      %Address{hash: address_hash} = address = insert(:address)
      first_topic = topic(@first_topic_hex_string_1)
      data = %Data{bytes: <<1, 2, 3>>}

      insert_optimized_log(transaction, address, first_topic, data)
      insert_optimized_log(transaction, address, first_topic, data)

      assert [
               %Log{address_hash: nil, first_topic: nil, data: nil},
               %Log{address_hash: nil, first_topic: nil, data: nil}
             ] =
               logs = Log |> order_by(:index) |> Repo.all()

      assert [
               %Log{address_hash: ^address_hash, first_topic: ^first_topic, data: ^data},
               %Log{address_hash: ^address_hash, first_topic: ^first_topic, data: ^data}
             ] = Log.prepare_optimized_fields(logs)
    end

    test "accepts a single log and nil" do
      transaction = :transaction |> insert() |> with_block()
      %Address{hash: address_hash} = address = insert(:address)
      first_topic = topic(@first_topic_hex_string_1)
      data = %Data{bytes: <<1, 2, 3>>}

      insert_optimized_log(transaction, address, first_topic, data)

      assert %Log{address_hash: ^address_hash, first_topic: ^first_topic, data: ^data} =
               Log |> Repo.one() |> Log.prepare_optimized_fields(api?: true)

      assert is_nil(Log.prepare_optimized_fields(nil))
    end
  end

  describe "decode_events_batch_via_sig_provider/2" do
    setup do
      old_env = Application.get_env(:explorer, SigProviderInterface)

      Application.put_env(
        :explorer,
        SigProviderInterface,
        Keyword.merge(old_env || [], service_url: "http://localhost:4000", enabled: true)
      )

      on_exit(fn ->
        Application.put_env(:explorer, SigProviderInterface, old_env)
      end)
    end

    test "sends the events in requests of at most 50 events" do
      test_pid = self()

      expect(Explorer.Mock.TeslaAdapter, :call, 2, fn %{body: body}, _opts ->
        %{"requests" => requests} = Jason.decode!(body)
        send(test_pid, {:sig_provider_request_size, length(requests)})
        {:ok, %Tesla.Env{status: 200, body: Jason.encode!(Enum.map(requests, &sig_provider_response/1))}}
      end)

      # only the last event, which is in the second request, is known to Sig-provider
      input =
        for index <- 0..50, do: sig_provider_input(index, if(index == 50, do: @transfer_topic, else: @unknown_topic))

      results = Log.decode_events_batch_via_sig_provider(input, false)

      assert_received {:sig_provider_request_size, 50}
      assert_received {:sig_provider_request_size, 1}
      assert Enum.map(results, &elem(&1, 0)) == Enum.to_list(0..50)
      assert results |> Enum.take(50) |> Enum.all?(&match?({_, {:error, :could_not_decode}}, &1))

      assert {50,
              {:error, :contract_not_verified,
               [{:ok, "ddf252ad", "Transfer(address indexed from, address indexed to, uint256 value)", _mapping}]}} =
               List.last(results)
    end

    @tag :capture_log
    test "leaves only the events of a failed request not decoded" do
      expect(Explorer.Mock.TeslaAdapter, :call, 2, fn %{body: body}, _opts ->
        case Jason.decode!(body) do
          %{"requests" => [_]} ->
            {:ok, %Tesla.Env{status: 500, body: ""}}

          %{"requests" => requests} ->
            {:ok, %Tesla.Env{status: 200, body: Jason.encode!(Enum.map(requests, &sig_provider_response/1))}}
        end
      end)

      # the first event is known to Sig-provider and is in the successful request
      input =
        for index <- 0..50, do: sig_provider_input(index, if(index == 0, do: @transfer_topic, else: @unknown_topic))

      assert [{0, {:error, :contract_not_verified, [{:ok, "ddf252ad", _, _}]}} | rest] =
               Log.decode_events_batch_via_sig_provider(input, false)

      assert Enum.all?(rest, &match?({_, {:error, :could_not_decode}}, &1))
      assert List.last(rest) == {50, {:error, :could_not_decode}}
    end
  end

  defp sig_provider_input(index, first_topic) do
    log = %Log{
      first_topic: topic(first_topic),
      second_topic: topic("0x0000000000000000000000000000000000000000000000000000000000000001"),
      third_topic: topic("0x0000000000000000000000000000000000000000000000000000000000000002"),
      fourth_topic: nil,
      data: %Data{bytes: <<3::256>>}
    }

    {index, %{log: log, transaction_hash: nil}}
  end

  # The response item shape is taken from Sig-provider.
  defp sig_provider_response(%{"topics" => @transfer_topic <> _}) do
    %{
      "abi" => [
        %{
          "name" => "Transfer",
          "inputs" => [
            %{"name" => "from", "type" => "address", "components" => [], "indexed" => true},
            %{"name" => "to", "type" => "address", "components" => [], "indexed" => true},
            %{"name" => "value", "type" => "uint256", "components" => [], "indexed" => false}
          ]
        }
      ]
    }
  end

  defp sig_provider_response(_request), do: %{"abi" => []}

  # Inserts a log whose `address_hash`, `first_topic` and `data` are left unset,
  # so they have to be restored from `address_id`, `first_topic_id` and
  # `compressed_data`.
  defp insert_optimized_log(transaction, address, first_topic, data) do
    insert(:log,
      transaction: transaction,
      block: transaction.block,
      block_number: transaction.block_number,
      address: address,
      address_hash: nil,
      first_topic: nil,
      first_topic_id: LogFirstTopic.find_or_create(first_topic).id,
      data: nil,
      compressed_data: data
    )
  end

  describe "lookups by transaction" do
    # A transaction of a block that lost consensus keeps its `{block_number, index}` position, which is taken here by
    # a consensus transaction with a log.
    setup do
      non_consensus_block = insert(:block)

      non_consensus_transaction =
        :transaction
        |> insert()
        |> with_block(non_consensus_block, index: 0, block_consensus: false)

      non_consensus_block |> Changeset.change(consensus: false) |> Repo.update!()

      transaction =
        :transaction
        |> insert()
        |> with_block(insert(:block, number: non_consensus_block.number), index: 0)

      log =
        insert(:log,
          transaction: transaction,
          block: transaction.block,
          block_number: transaction.block_number,
          first_topic: @first_topic_hex_string_1
        )

      %{non_consensus_transaction: non_consensus_transaction, transaction: transaction, log: log}
    end

    test "fetch_logs_by_transaction/2 skips a non-consensus transaction", %{
      non_consensus_transaction: non_consensus_transaction,
      transaction: transaction,
      log: %Log{index: index}
    } do
      assert [] == Log.fetch_logs_by_transaction(non_consensus_transaction)
      assert [%Log{index: ^index}] = Log.fetch_logs_by_transaction(transaction)
    end

    test "fetch_log_by_transaction_and_first_topic/3 skips a non-consensus transaction", %{
      non_consensus_transaction: non_consensus_transaction,
      transaction: transaction,
      log: %Log{index: index}
    } do
      assert is_nil(Log.fetch_log_by_transaction_and_first_topic(non_consensus_transaction, @first_topic_hex_string_1))

      assert %Log{index: ^index} = Log.fetch_log_by_transaction_and_first_topic(transaction, @first_topic_hex_string_1)
    end

    test "fetch_logs_by_transactions_and_first_topic/3 skips a non-consensus transaction", %{
      non_consensus_transaction: non_consensus_transaction,
      transaction: transaction,
      log: %Log{index: index}
    } do
      assert %{} ==
               Log.fetch_logs_by_transactions_and_first_topic([non_consensus_transaction], @first_topic_hex_string_1)

      # the non-consensus transaction comes last, so that its position would win if it was not skipped
      logs =
        Log.fetch_logs_by_transactions_and_first_topic(
          [transaction, non_consensus_transaction],
          @first_topic_hex_string_1
        )

      assert [{transaction_hash, %Log{index: ^index}}] = Map.to_list(logs)
      assert transaction_hash == transaction.hash
    end

    test "Chain.transactions_to_logs/2 skips a non-consensus transaction", %{
      non_consensus_transaction: non_consensus_transaction,
      transaction: transaction,
      log: %Log{index: index}
    } do
      transactions = Repo.preload([non_consensus_transaction, transaction], :block)

      assert [{transaction_hash, [%Log{index: ^index}]}] =
               transactions |> Chain.transactions_to_logs([]) |> Map.to_list()

      assert transaction_hash == transaction.hash
    end

    test "preload_transaction/4 attaches the consensus transaction", %{
      non_consensus_transaction: non_consensus_transaction,
      transaction: %{hash: transaction_hash},
      log: log
    } do
      # rewrites the row of the non-consensus transaction, so that it is read after the consensus one
      non_consensus_transaction |> Changeset.change() |> Repo.update!(force: true)

      assert [%Log{transaction: %{hash: ^transaction_hash}, transaction_hash: ^transaction_hash}] =
               Log.preload_transaction([log])
    end
  end
end
