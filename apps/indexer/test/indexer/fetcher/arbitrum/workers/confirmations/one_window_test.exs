# SPDX-License-Identifier: LicenseRef-Blockscout
if Application.get_env(:explorer, :chain_type) == :arbitrum do
  defmodule Indexer.Fetcher.Arbitrum.Workers.Confirmations.OneWindowTest do
    use Indexer.Fetcher.Arbitrum.Workers.Confirmations.TestCase

    import ExUnit.CaptureLog, only: [capture_log: 1]

    # See `Indexer.Fetcher.Arbitrum.Workers.Confirmations.TestCase` for the
    # conventions this suite of files follows.

    # A `SendRootUpdated` event on the parent chain confirms one rollup block. The
    # event also confirms all rollup blocks below that block. The discovery writes
    # one row with the confirmed block `top` for each event. The order of `top`
    # gives the owner of each rollup block: the row with the lowest `top` which is
    # not below the block.
    #
    # Each test of this group gives the main process one window with a set of
    # events, and it examines the rows and the owners after the window. The
    # position of an event in the parent chain does not change the result. Thus
    # the tests of two events hold the events in one parent chain block, in the
    # normal order, and in the inverted order.
    #
    # Most tests of this group seed no batch. The discovery reads the number of a
    # confirmed rollup block from the indexed blocks, and it does not read the
    # batches. Thus each of these tests also holds the case of an indexed rollup
    # block without a link to a batch. The last tests of the group hold an event
    # with a block hash which the rollup RPC node does not have. Only for such
    # an event, the discovery reads the batches.
    describe "check_new/1 with the events of one window" do
      # The database has the rollup blocks 1..12 and no confirmation. The event
      # points to the rollup block 10.
      #
      # The row owns the blocks from 0, also the block 0 which the instance does
      # not index. The discovery also changes the status of the L2-to-L1
      # messages. A message sent in the block 10 or below becomes `:confirmed`. A
      # message from a higher block keeps the status `:sent`.
      test "confirms every rollup block up to the confirmed block and the L2-to-L1 messages", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()

        confirmation_transaction_hash = to_string(transaction_hash())
        confirmed_message = insert_sent_message_from_l2(9)
        # The top confirmed block belongs to the confirmation too. Thus a
        # message sent in that block must also change its status.
        boundary_message = insert_sent_message_from_l2(10)
        not_yet_confirmed_message = insert_sent_message_from_l2(11)

        expect_parent_chain([
          build_send_root_updated_log(
            rollup_block_hash(blocks, 10),
            confirmation_transaction_hash,
            @confirmation_l1_block
          )
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}]

        assert owners(0..12) ==
                 Map.merge(owned_by(0..10, confirmation_transaction_hash), owned_by(11..12, nil))

        confirmation_transaction = lifecycle_transaction(confirmation_transaction_hash)
        assert confirmation_transaction.block_number == @confirmation_l1_block
        assert DateTime.to_unix(confirmation_transaction.timestamp) == @confirmation_l1_timestamp
        assert confirmation_transaction.status == :unfinalized

        assert message_status(confirmed_message) == :confirmed
        assert message_status(boundary_message) == :confirmed
        assert message_status(not_yet_confirmed_message) == :sent
      end

      # The `top` of the event is above the highest block of the committed
      # batches, for example when the batch discovery is behind. The messages of
      # the blocks up to `top` are still `:initiated`. The discovery marks them
      # `:confirmed` too. Without this, the messages stay `:sent` after the batch
      # discovery, until the next event with a higher `top`.
      test "confirms the L2-to-L1 messages which are not in a committed batch yet", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()

        confirmation_transaction_hash = to_string(transaction_hash())
        initiated_message = insert_initiated_message_from_l2(9)
        boundary_initiated_message = insert_initiated_message_from_l2(10)
        sent_message = insert_sent_message_from_l2(8)
        not_yet_confirmed_message = insert_initiated_message_from_l2(11)

        expect_parent_chain([
          build_send_root_updated_log(
            rollup_block_hash(blocks, 10),
            confirmation_transaction_hash,
            @confirmation_l1_block
          )
        ])

        run_main(state(json_rpc_named_arguments))

        assert message_status(initiated_message) == :confirmed
        assert message_status(boundary_initiated_message) == :confirmed
        assert message_status(sent_message) == :confirmed
        assert message_status(not_yet_confirmed_message) == :initiated
      end

      # The database knows the parent chain transaction of the event already, but
      # the table of confirmations has no row for it. This is the state after the
      # switch to the table of confirmations.
      #
      # The discovery writes the row. A re-org moved the transaction: the database
      # holds an older parent chain block for it. The discovery updates the block
      # number and the timestamp of the transaction, and it keeps the status
      # `:finalized`.
      test "writes the row of a known confirmation transaction and updates its position", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()

        known_confirmation = insert_confirmation(@stale_confirmation_l1_block)
        known_confirmation_hash = to_string(known_confirmation.hash)

        expect_parent_chain([
          build_send_root_updated_log(rollup_block_hash(blocks, 10), known_confirmation_hash, @confirmation_l1_block)
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, known_confirmation_hash}]
        assert owners(0..12) == Map.merge(owned_by(0..10, known_confirmation_hash), owned_by(11..12, nil))

        updated_confirmation = lifecycle_transaction(known_confirmation_hash)
        assert updated_confirmation.id == known_confirmation.id
        assert updated_confirmation.block_number == @confirmation_l1_block
        assert DateTime.to_unix(updated_confirmation.timestamp) == @confirmation_l1_timestamp
        assert updated_confirmation.status == :finalized
      end

      # Two events in the normal order: the lower confirmation is in an older
      # parent chain block. The lower row owns the blocks up to its `top`, and the
      # upper row owns the blocks above it.
      test "splits the rollup blocks between two confirmations in the normal order", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..22)
        seed_cursors()

        lower_hash = to_string(transaction_hash())
        upper_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(rollup_block_hash(blocks, 10), lower_hash, @lower_confirmation_l1_block),
          build_send_root_updated_log(rollup_block_hash(blocks, 20), upper_hash, @confirmation_l1_block)
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, lower_hash}, {20, upper_hash}]

        assert owners(0..22) ==
                 owned_by(0..10, lower_hash)
                 |> Map.merge(owned_by(11..20, upper_hash))
                 |> Map.merge(owned_by(21..22, nil))
      end

      # Two events in one parent chain block. The result is the same as in the
      # normal order.
      test "splits the rollup blocks between two confirmations of one parent chain block", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..22)
        seed_cursors()

        lower_hash = to_string(transaction_hash())
        upper_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(rollup_block_hash(blocks, 10), lower_hash, @confirmation_l1_block,
            transaction_index: 0
          ),
          build_send_root_updated_log(rollup_block_hash(blocks, 20), upper_hash, @confirmation_l1_block,
            transaction_index: 1
          )
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, lower_hash}, {20, upper_hash}]

        assert owners(0..22) ==
                 owned_by(0..10, lower_hash)
                 |> Map.merge(owned_by(11..20, upper_hash))
                 |> Map.merge(owned_by(21..22, nil))
      end

      # Two events in the inverted order: the older parent chain block holds the
      # confirmation of the higher rollup block. An AnyTrust chain gives this
      # order. The result is the same as in the normal order, because the owner
      # follows only the order of `top`.
      test "splits the rollup blocks between two confirmations in the inverted order", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..22)
        seed_cursors()

        lower_hash = to_string(transaction_hash())
        upper_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(rollup_block_hash(blocks, 20), upper_hash, @lower_confirmation_l1_block),
          build_send_root_updated_log(rollup_block_hash(blocks, 10), lower_hash, @confirmation_l1_block)
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, lower_hash}, {20, upper_hash}]

        assert owners(0..22) ==
                 owned_by(0..10, lower_hash)
                 |> Map.merge(owned_by(11..20, upper_hash))
                 |> Map.merge(owned_by(21..22, nil))
      end

      # One parent chain transaction emits two events. Each event gets its own row,
      # and both rows refer to one lifecycle transaction.
      test "writes two rows for two events of one parent chain transaction", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..22)
        seed_cursors()

        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(
            rollup_block_hash(blocks, 10),
            confirmation_transaction_hash,
            @confirmation_l1_block,
            log_index: 0
          ),
          build_send_root_updated_log(
            rollup_block_hash(blocks, 20),
            confirmation_transaction_hash,
            @confirmation_l1_block,
            log_index: 1
          )
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}, {20, confirmation_transaction_hash}]
        assert owners(0..22) == Map.merge(owned_by(0..20, confirmation_transaction_hash), owned_by(21..22, nil))
        assert Repo.aggregate(LifecycleTransaction, :count) == 1
      end

      # Three events, and the RPC node gives the logs in a different order than
      # the order of the parent chain blocks. The result does not depend on the
      # order of the logs.
      test "does not depend on the order of the logs in the response", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..32)
        seed_cursors()

        lowest_hash = to_string(transaction_hash())
        middle_hash = to_string(transaction_hash())
        highest_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(rollup_block_hash(blocks, 30), highest_hash, @confirmation_l1_block),
          build_send_root_updated_log(rollup_block_hash(blocks, 10), lowest_hash, @lowest_confirmation_l1_block),
          build_send_root_updated_log(rollup_block_hash(blocks, 20), middle_hash, @lower_confirmation_l1_block)
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, lowest_hash}, {20, middle_hash}, {30, highest_hash}]

        assert owners(0..32) ==
                 owned_by(0..10, lowest_hash)
                 |> Map.merge(owned_by(11..20, middle_hash))
                 |> Map.merge(owned_by(21..30, highest_hash))
                 |> Map.merge(owned_by(31..32, nil))
      end

      # The RPC node gives the same event twice. The repeated event changes
      # nothing.
      test "writes one row for a repeated event", %{json_rpc_named_arguments: json_rpc_named_arguments} do
        blocks = seed_blocks(1..12)
        seed_cursors()

        confirmation_transaction_hash = to_string(transaction_hash())

        log =
          build_send_root_updated_log(
            rollup_block_hash(blocks, 10),
            confirmation_transaction_hash,
            @confirmation_l1_block
          )

        expect_parent_chain([log, log])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}]
        assert Repo.aggregate(LifecycleTransaction, :count) == 1
      end

      # Two different parent chain transactions confirm the same rollup block. The
      # row keeps the event which the discovery wrote first. The lifecycle
      # transaction of the second event stays in the database, but no row refers
      # to it.
      test "keeps the first event of two events with the same top", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()

        first_hash = to_string(transaction_hash())
        second_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(rollup_block_hash(blocks, 10), first_hash, @lower_confirmation_l1_block),
          build_send_root_updated_log(rollup_block_hash(blocks, 10), second_hash, @confirmation_l1_block)
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, first_hash}]
        assert owners(0..12) == Map.merge(owned_by(0..10, first_hash), owned_by(11..12, nil))
        assert not is_nil(lifecycle_transaction(second_hash))
      end

      # The table has a row for the rollup block 10. An event confirms the rollup
      # block 0. The new row takes the block 0 from the row of the block 10.
      test "writes a row for the rollup block 0", %{json_rpc_named_arguments: json_rpc_named_arguments} do
        blocks = seed_blocks(0..12)
        seed_cursors()

        known_confirmation = insert_confirmation(@earlier_confirmation_l1_block)
        known_confirmation_hash = to_string(known_confirmation.hash)
        insert_row(10, known_confirmation)

        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(
            rollup_block_hash(blocks, 0),
            confirmation_transaction_hash,
            @confirmation_l1_block
          )
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{0, confirmation_transaction_hash}, {10, known_confirmation_hash}]

        assert owners(0..12) ==
                 owned_by(0..0, confirmation_transaction_hash)
                 |> Map.merge(owned_by(1..10, known_confirmation_hash))
                 |> Map.merge(owned_by(11..12, nil))
      end

      # The table has a row for the rollup block 20. An event confirms the rollup
      # block 10, which is below the highest `top`. The new row takes the lower
      # part of the blocks of the row of the block 20. The statuses of the
      # L2-to-L1 messages do not change, because the highest `top` does not
      # change.
      test "writes a row below the highest top and keeps the marks of the messages", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..22)
        seed_cursors()

        known_confirmation = insert_confirmation(@earlier_confirmation_l1_block)
        known_confirmation_hash = to_string(known_confirmation.hash)
        insert_row(20, known_confirmation)

        # This message has the status `:sent` although its block is confirmed. The
        # message fetcher indexed it late. The discovery does not examine the
        # messages when the highest `top` does not change.
        late_message = insert_sent_message_from_l2(5)

        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(
            rollup_block_hash(blocks, 10),
            confirmation_transaction_hash,
            @confirmation_l1_block
          )
        ])

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}, {20, known_confirmation_hash}]

        assert owners(0..22) ==
                 owned_by(0..10, confirmation_transaction_hash)
                 |> Map.merge(owned_by(11..20, known_confirmation_hash))
                 |> Map.merge(owned_by(21..22, nil))

        assert message_status(late_message) == :sent
      end

      # The confirmed rollup block is not indexed yet. The discovery gets its
      # number from the rollup RPC node.
      test "gets the number of a rollup block which is not indexed from the rollup RPC node", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..9)
        seed_cursors()

        unindexed_block_hash = to_string(block_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(unindexed_block_hash, confirmation_transaction_hash, @confirmation_l1_block)],
          rollup_blocks: %{unindexed_block_hash => 10}
        )

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}]
        assert owners(0..12) == Map.merge(owned_by(0..10, confirmation_transaction_hash), owned_by(11..12, nil))
      end

      # The size of a window does not change the result. With a short size, the
      # main process reads the same parent chain blocks in several windows, one
      # window in each run.
      test "gives the same rows when the events are in several windows", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..22)
        seed_cursors()

        lower_hash = to_string(transaction_hash())
        upper_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(rollup_block_hash(blocks, 10), lower_hash, @lowest_confirmation_l1_block),
          build_send_root_updated_log(rollup_block_hash(blocks, 20), upper_hash, @confirmation_l1_block)
        ])

        state = state(json_rpc_named_arguments, logs_block_range: @short_logs_block_range)

        Enum.reduce_while(1..10, state, fn _, state ->
          state = run_main(state)

          if cursor(:main) == @safe_l1_block, do: {:halt, state}, else: {:cont, state}
        end)

        assert cursor(:main) == @safe_l1_block
        assert rows() == [{10, lower_hash}, {20, upper_hash}]

        assert owners(0..22) ==
                 owned_by(0..10, lower_hash)
                 |> Map.merge(owned_by(11..20, upper_hash))
                 |> Map.merge(owned_by(21..22, nil))
      end

      # The tests below hold an event with a block hash which the rollup RPC node
      # does not have. The discovery then reads the state of the rollup which
      # the Rollup contract confirmed in the transaction of the event: the batch
      # number and the position in the batch. The rollup block number of this
      # state is the last block of the batch before plus the position in the
      # batch. The discovery compares the hash of the canonical rollup block at
      # this number with the hash of the event.
      #
      # These tests seed the batches 7 (rollup blocks 1..8) and 8 (rollup blocks
      # 9..12), unless a test says otherwise.

      # The Rollup contract confirmed a block hash which is not on the rollup
      # chain. The state of the event is the start of the batch 8, so its block
      # number is 8. The canonical block 8 has a different hash. The event is
      # orphaned: the discovery skips it with a warning and writes no row and
      # no lifecycle transaction for it. The other event of the window gives
      # its row.
      test "skips an orphaned event with a warning", %{json_rpc_named_arguments: json_rpc_named_arguments} do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        orphaned_block_hash = to_string(block_hash())
        orphaned_transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(orphaned_block_hash, orphaned_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [build_confirmed_state(orphaned_transaction_hash, orphaned_block_hash, 8, 0)]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "is skipped"
        assert log =~ orphaned_block_hash
        assert log =~ orphaned_transaction_hash
        assert log =~ rollup_block_hash(blocks, 8)

        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(orphaned_transaction_hash))
        assert owners(0..12) == Map.merge(owned_by(0..10, confirmation_transaction_hash), owned_by(11..12, nil))
      end

      # The database has two blocks with the number 8: the block of the rollup
      # chain, and a block that a reorganization of the chain replaced. The
      # event holds the hash of the replaced block. The discovery does not take
      # the number from the replaced block. The rollup RPC node does not have
      # this hash, and the canonical block 8 has a different hash, so the event
      # is orphaned.
      test "skips an event with the hash of a replaced rollup block", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        replaced_block = insert(:block, number: 8, consensus: false)
        replaced_block_hash = to_string(replaced_block.hash)
        orphaned_transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(replaced_block_hash, orphaned_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [build_confirmed_state(orphaned_transaction_hash, replaced_block_hash, 8, 0)]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "is skipped"
        assert log =~ replaced_block_hash
        assert log =~ rollup_block_hash(blocks, 8)

        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(orphaned_transaction_hash))
      end

      # Each event of the window is orphaned. The window gives no row, and the
      # status of no message changes.
      test "writes no row when all events of the window are orphaned", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        first_block_hash = to_string(block_hash())
        first_transaction_hash = to_string(transaction_hash())
        second_block_hash = to_string(block_hash())
        second_transaction_hash = to_string(transaction_hash())
        message = insert_sent_message_from_l2(5)

        expect_parent_chain(
          [
            build_send_root_updated_log(first_block_hash, first_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(second_block_hash, second_transaction_hash, @confirmation_l1_block)
          ],
          confirmed_states: [
            build_confirmed_state(first_transaction_hash, first_block_hash, 8, 0),
            build_confirmed_state(second_transaction_hash, second_block_hash, 8, 2)
          ]
        )

        capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert rows() == []
        assert is_nil(lifecycle_transaction(first_transaction_hash))
        assert is_nil(lifecycle_transaction(second_transaction_hash))
        assert message_status(message) == :sent
      end

      # The rollup RPC node did not find the block by its hash, but it gives the
      # same hash for the computed block number. For example, the node got the
      # block between the two requests. The event is not orphaned: the computed
      # number is its `top`.
      test "writes the row when the rollup block at the computed number has the hash of the event", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..5)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, confirmation_transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(confirmation_transaction_hash, block_hash, 8, 0)],
          rollup_block_hashes: %{8 => block_hash}
        )

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{8, confirmation_transaction_hash}]
      end

      # The state of the event is 3 messages after the start of the batch 8. One
      # message gives one rollup block, so the block number is 8 + 3.
      test "adds the position in the batch to the computed block number", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..5)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, confirmation_transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(confirmation_transaction_hash, block_hash, 8, 3)],
          rollup_block_hashes: %{11 => block_hash}
        )

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{11, confirmation_transaction_hash}]
      end

      # The rollup uses the legacy protocol. The Rollup contract confirms a
      # rollup node with the `NodeConfirmed` event, and the `NodeCreated` event
      # holds the state. The result is the same as for an assertion of the BoLD
      # protocol. The batch 8 holds the rollup blocks 9..14 here, so the block
      # 13 of the second event is in the batch.
      test "reads the confirmed state of a rollup node of the legacy protocol", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 14)

        orphaned_block_hash = to_string(block_hash())
        orphaned_transaction_hash = to_string(transaction_hash())
        block_hash = to_string(block_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(orphaned_block_hash, orphaned_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(block_hash, confirmation_transaction_hash, @confirmation_l1_block)
          ],
          confirmed_states: [
            build_confirmed_state(orphaned_transaction_hash, orphaned_block_hash, 8, 0, protocol: :legacy),
            build_confirmed_state(confirmation_transaction_hash, block_hash, 8, 5, protocol: :legacy)
          ],
          rollup_block_hashes: %{13 => block_hash}
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "is skipped"
        assert log =~ rollup_block_hash(blocks, 8)
        assert rows() == [{13, confirmation_transaction_hash}]
      end

      # The database has the batch 8 of the state, but not the batch 7 before
      # it. The block before the first block of the batch 8 is the last block of
      # the batch 7. Thus the block number is 9 - 1 + 2.
      test "computes the block number from the batch of the state when the batch before is not in the database", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..5)
        seed_cursors()
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, confirmation_transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(confirmation_transaction_hash, block_hash, 8, 2)],
          rollup_block_hashes: %{10 => block_hash}
        )

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}]
      end

      # The state of the event is 5,000,000 messages after the start of the
      # batch 8, but the batch holds only 4 rollup blocks. The block number of
      # the state is above the last block of the batch, so the state is not on
      # the rollup chain. The rollup chain does not have a block with this
      # number, and the discovery must not wait for it. The event is orphaned:
      # the discovery skips it with a warning, and the other event of the
      # window gives its row.
      test "skips an event with a position above the end of its batch", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        orphaned_block_hash = to_string(block_hash())
        orphaned_transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(orphaned_block_hash, orphaned_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [build_confirmed_state(orphaned_transaction_hash, orphaned_block_hash, 8, 5_000_000)]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "is skipped"
        assert log =~ orphaned_transaction_hash
        assert log =~ "the batch ends at the rollup block #12"

        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(orphaned_transaction_hash))
        assert cursor(:main) > @main_cursor
      end

      # The database has the batch 7, but not the batch 8 of the state yet. The
      # discovery cannot compare the block number 8 + 2 with the end of the
      # batch 8. It continues with the number, and the rollup RPC node gives the
      # hash of the event for this number.
      test "writes the row when the batch of the state is not in the database", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..5)
        seed_cursors()
        seed_batch(7, 1, 8)

        block_hash = to_string(block_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, confirmation_transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(confirmation_transaction_hash, block_hash, 8, 2)],
          rollup_block_hashes: %{10 => block_hash}
        )

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}]
      end

      # The next four tests give an event with an unresolvable state. The rollup
      # RPC node does not have the block hash of the event, and the data of the
      # parent chain does not give the confirmed state. A later run reads the
      # same data. The discovery skips the event with an error in the log and
      # writes no row and no lifecycle transaction for it. The other event of
      # the window gives its row.

      # The log after the `SendRootUpdated` log in the receipt is not the
      # confirmation event of the Rollup contract.
      test "skips an event when the receipt has no confirmation event after it", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        skipped_block_hash = to_string(block_hash())
        skipped_transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(skipped_block_hash, skipped_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [
            build_confirmed_state(skipped_transaction_hash, skipped_block_hash, 8, 0, confirmation_event?: false)
          ]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "[error]"
        assert log =~ "is skipped"
        assert log =~ skipped_transaction_hash
        assert log =~ "is not an AssertionConfirmed or a NodeConfirmed event"

        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(skipped_transaction_hash))
      end

      # The Rollup contract reverts the call for the block of the creation. A
      # Rollup contract of the legacy protocol before nitro-contracts v1.1.0
      # does this, because it does not have the method.
      test "skips an event when the Rollup contract reverts the call for the block of the creation", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        skipped_block_hash = to_string(block_hash())
        skipped_transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(skipped_block_hash, skipped_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [
            build_confirmed_state(skipped_transaction_hash, skipped_block_hash, 8, 0,
              protocol: :legacy,
              creation_block_call: :reverted
            )
          ]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "[error]"
        assert log =~ "is skipped"
        assert log =~ skipped_transaction_hash
        assert log =~ "failed in the contract"

        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(skipped_transaction_hash))
      end

      # The block that the Rollup contract names does not hold the creation
      # event.
      test "skips an event when the block of the creation has no creation event", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        skipped_block_hash = to_string(block_hash())
        skipped_transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(skipped_block_hash, skipped_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [
            build_confirmed_state(skipped_transaction_hash, skipped_block_hash, 8, 0, creation_event?: false)
          ]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "[error]"
        assert log =~ "is skipped"
        assert log =~ skipped_transaction_hash
        assert log =~ "has no creation event"

        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(skipped_transaction_hash))
      end

      # The creation event holds a rollup block hash that differs from the hash
      # of the confirmation.
      test "skips an event when the creation event holds a different block hash", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        skipped_block_hash = to_string(block_hash())
        skipped_transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(skipped_block_hash, skipped_transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [
            build_confirmed_state(skipped_transaction_hash, skipped_block_hash, 8, 0,
              created_rollup_block_hash: "0x" <> String.duplicate("ab", 32)
            )
          ]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "[error]"
        assert log =~ "is skipped"
        assert log =~ skipped_transaction_hash
        assert log =~ "the created state holds the rollup block"

        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(skipped_transaction_hash))
      end

      # A contract that is not the Rollup contract emits a log with the topics
      # and the data of the confirmation event, and then it calls the Rollup
      # contract. The receipt holds this log before the `SendRootUpdated` log.
      # The discovery reads only the log after the `SendRootUpdated` log, so it
      # sends its requests to the Rollup contract. The mock does not answer a
      # request to another address.
      test "reads the confirmation event at the position after the SendRootUpdated event", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..5)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(block_hash, confirmation_transaction_hash, @confirmation_l1_block, log_index: 1)
          ],
          confirmed_states: [
            build_confirmed_state(confirmation_transaction_hash, block_hash, 8, 2,
              log_index: 1,
              false_confirmation_event?: true
            )
          ],
          rollup_block_hashes: %{10 => block_hash}
        )

        run_main(state(json_rpc_named_arguments))

        assert rows() == [{10, confirmation_transaction_hash}]
      end
    end
  end
end
