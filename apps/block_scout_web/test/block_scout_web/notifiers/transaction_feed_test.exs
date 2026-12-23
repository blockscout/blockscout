# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Notifiers.TransactionFeedTest do
  use BlockScoutWeb.ChannelCase,
    # the configuration of `BlockScoutWeb.Notifier` is changed
    async: false

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Explorer.QuerySources, only: [with_query_sources: 1]

  alias BlockScoutWeb.Notifier
  alias BlockScoutWeb.Notifiers.TransactionFeed
  alias BlockScoutWeb.V2.UserSocket
  alias Explorer.Chain.{Block, Transaction}
  alias Explorer.Repo
  alias Phoenix.Socket.Broadcast

  @feed_topic "transactions:new_transaction_feed"
  @pending_feed_topic "transactions:new_pending_transaction_feed"

  setup do
    old_notifier = Application.get_env(:block_scout_web, Notifier, [])
    on_exit(fn -> Application.put_env(:block_scout_web, Notifier, old_notifier) end)

    :ok
  end

  describe "join" do
    test "is rejected for the feed topics by default" do
      for topic <- [@feed_topic, @pending_feed_topic] do
        assert {:error, %{reason: "disabled"}} =
                 UserSocket |> socket("no_id", %{}) |> subscribe_and_join(topic)
      end
    end

    test "is accepted for the feed topics when the transactions are broadcast" do
      configure(transaction_broadcast_type: :transaction)

      for topic <- [@feed_topic, @pending_feed_topic] do
        assert {:ok, %{}, _socket} = UserSocket |> socket("no_id", %{}) |> subscribe_and_join(topic)
      end
    end
  end

  describe "feed" do
    setup do
      configure(transaction_broadcast_type: :transaction)
    end

    test "pushes a single transaction right away, the way the address topic gets it" do
      address = insert(:address)
      address_topic = "addresses:#{address.hash}"
      @endpoint.subscribe(@feed_topic)
      @endpoint.subscribe(address_topic)

      [transaction] = collated_transactions(1, to_address: address)
      # The feed does not load the token transfers, though its item is the same
      insert_token_transfers(transaction, 2)

      Notifier.handle_event({:chain_event, :transactions, :realtime, [transaction]})

      assert_receive %Broadcast{topic: @feed_topic, event: "transaction", payload: %{transactions: [feed_item]}},
                     :timer.seconds(5)

      assert_receive %Broadcast{topic: ^address_topic, event: "transaction", payload: %{transactions: [address_item]}},
                     :timer.seconds(5)

      assert feed_item["hash"] == transaction.hash
      assert feed_item["block_number"] == transaction.block_number
      assert :token_transfer in feed_item["transaction_types"]
      assert feed_item == address_item
    end

    test "pushes the transactions that fit into a batch as one message" do
      @endpoint.subscribe(@feed_topic)

      transactions = collated_transactions(7)

      Notifier.handle_event({:chain_event, :transactions, :realtime, Enum.shuffle(transactions)})

      assert_receive %Broadcast{topic: @feed_topic, event: "transaction", payload: %{transactions: items}},
                     :timer.seconds(5)

      assert Enum.map(items, & &1["hash"]) == Enum.map(transactions, & &1.hash)
      refute_receive %Broadcast{topic: @feed_topic}, 100
    end

    test "splits the transactions exceeding the batch size into several messages, none is lost" do
      configure(transaction_broadcast_batch_size: 2)
      @endpoint.subscribe(@feed_topic)

      transactions = collated_transactions(5)

      Notifier.handle_event({:chain_event, :transactions, :realtime, Enum.shuffle(transactions)})

      batches =
        for _ <- 1..3 do
          assert_receive %Broadcast{topic: @feed_topic, event: "transaction", payload: %{transactions: items}},
                         :timer.seconds(5)

          Enum.map(items, & &1["hash"])
        end

      assert Enum.map(batches, &length/1) == [2, 2, 1]
      # The messages go from the oldest transactions to the newest ones
      assert Enum.concat(batches) == Enum.map(transactions, & &1.hash)
      refute_receive %Broadcast{topic: @feed_topic}, 100
    end

    test "pushes pending transactions to their own topic" do
      @endpoint.subscribe(@feed_topic)
      @endpoint.subscribe(@pending_feed_topic)

      pending = :transaction |> insert() |> without_associations()

      Notifier.handle_event({:chain_event, :transactions, :realtime, [pending]})

      assert_receive %Broadcast{
                       topic: @pending_feed_topic,
                       event: "pending_transaction",
                       payload: %{transactions: [item]}
                     },
                     :timer.seconds(5)

      assert item["hash"] == pending.hash
      assert is_nil(item["block_number"])
      refute_receive %Broadcast{topic: @feed_topic}, 100
    end

    test "keeps the number of transactions on the count topic" do
      count_topic = "transactions:new_transaction"
      @endpoint.subscribe(@feed_topic)
      @endpoint.subscribe(count_topic)

      transactions = collated_transactions(3)

      Notifier.handle_event({:chain_event, :transactions, :realtime, transactions})

      assert_receive %Broadcast{topic: ^count_topic, event: "transaction", payload: %{transaction: 3}},
                     :timer.seconds(5)

      assert_receive %Broadcast{topic: @feed_topic, event: "transaction", payload: %{transactions: [_, _, _]}},
                     :timer.seconds(5)
    end

    test "survives a batch that cannot be rendered" do
      @endpoint.subscribe(@feed_topic)
      feed_pid = Process.whereis(TransactionFeed)

      log =
        capture_log(fn ->
          TransactionFeed.broadcast([%{block_number: 1, index: 0}], @feed_topic, "transaction")
          # Waits until the feed process handles the message
          :sys.get_state(TransactionFeed)
        end)

      assert log =~ "Failed to push 1 transactions to #{@feed_topic} topic"
      assert Process.whereis(TransactionFeed) == feed_pid

      [transaction] = collated_transactions(1)
      Notifier.handle_event({:chain_event, :transactions, :realtime, [transaction]})

      assert_receive %Broadcast{topic: @feed_topic, event: "transaction", payload: %{transactions: [_]}},
                     :timer.seconds(5)
    end
  end

  test "drops the oldest hand-overs when too many of them are waiting" do
    @endpoint.subscribe(@feed_topic)
    [transaction] = collated_transactions(1)

    :sys.suspend(TransactionFeed)
    for _ <- 1..103, do: TransactionFeed.broadcast([transaction], @feed_topic, "transaction")

    log =
      capture_log(fn ->
        :sys.resume(TransactionFeed)
        :sys.get_state(TransactionFeed)
      end)

    # 102 and 101 hand-overs are waiting behind the first two of them. The
    # third one is dropped as well if the call above is already in the mailbox.
    dropped = (log |> String.split("Dropped 1 transactions of #{@feed_topic} topic") |> length()) - 1
    assert dropped in [2, 3]

    for _ <- 1..(103 - dropped) do
      assert_receive %Broadcast{topic: @feed_topic, event: "transaction", payload: %{transactions: [_]}},
                     :timer.seconds(5)
    end

    refute_receive %Broadcast{topic: @feed_topic}, 100
  end

  test "feed topic gets nothing unless the transactions are broadcast" do
    # Subscribes directly, bypassing the join that is rejected in this mode
    @endpoint.subscribe(@feed_topic)

    Notifier.handle_event({:chain_event, :transactions, :realtime, collated_transactions(1)})

    refute_receive %Broadcast{topic: @feed_topic}, 200
  end

  test "rendering a batch makes as many queries as rendering a single transaction" do
    [transaction | batch] = collated_transactions(5)

    {[_], transaction_query_sources} =
      with_query_sources(fn -> Notifier.render_transactions_for_broadcast([transaction]) end)

    {[_, _, _, _], batch_query_sources} =
      with_query_sources(fn -> Notifier.render_transactions_for_broadcast(batch) end)

    assert "addresses" in transaction_query_sources
    assert Enum.frequencies(batch_query_sources) == Enum.frequencies(transaction_query_sources)
  end

  test "rendering for the feed does not load the token transfers" do
    [with_transfers, without_transfers] = collated_transactions(2)
    pending = :transaction |> insert() |> without_associations()
    insert_token_transfers(with_transfers, 3)

    {items, query_sources} =
      with_query_sources(fn ->
        Notifier.render_transactions_for_broadcast([with_transfers, without_transfers, pending],
          preload_token_transfers?: false
        )
      end)

    refute "token_transfers" in query_sources
    refute "tokens" in query_sources

    assert [true, false, false] == Enum.map(items, &(:token_transfer in &1["transaction_types"]))

    assert items ==
             Notifier.render_transactions_for_broadcast([with_transfers, without_transfers, pending])
  end

  defp configure(options) do
    old_notifier = Application.get_env(:block_scout_web, Notifier, [])
    Application.put_env(:block_scout_web, Notifier, Keyword.merge(old_notifier, options))
  end

  # Collated transactions of one block, in the order of their indexes
  defp collated_transactions(count, attrs \\ []) do
    block = insert(:block)

    for index <- 0..(count - 1) do
      :transaction
      |> insert(attrs)
      |> with_block(block, index: index)
      |> without_associations()
    end
  end

  defp insert_token_transfers(transaction, count) do
    insert_list(count, :token_transfer,
      transaction: transaction,
      block: Repo.get!(Block, transaction.block_hash),
      block_number: transaction.block_number
    )
  end

  # The transactions of a chain event come without loaded associations
  defp without_associations(transaction), do: Repo.get!(Transaction, transaction.hash)
end
