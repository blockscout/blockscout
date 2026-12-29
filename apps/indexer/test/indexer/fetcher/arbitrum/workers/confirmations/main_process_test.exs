# SPDX-License-Identifier: LicenseRef-Blockscout
if Application.get_env(:explorer, :chain_type) == :arbitrum do
  defmodule Indexer.Fetcher.Arbitrum.Workers.Confirmations.MainProcessTest do
    use Indexer.Fetcher.Arbitrum.Workers.Confirmations.TestCase

    import ExUnit.CaptureLog, only: [capture_log: 1]

    # See `Indexer.Fetcher.Arbitrum.Workers.Confirmations.TestCase` for the
    # conventions this suite of files follows.

    # The main process moves up the parent chain from its cursor. One run reads
    # one window: from the block after the cursor to the safe block, or to the
    # latest block when `finalized_confirmations` is `false`. After the window,
    # the cursor holds the last block of the window.
    #
    # Each test of this group examines the cursor and the rows after one run.
    describe "check_new/1 as the main process" do
      # The window holds no event. The cursor still moves to the end of the
      # window. Without this, a restart reads all empty windows again.
      test "moves the cursor to the end of a window without events", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_cursors()
        expect_parent_chain([])

        state = run_main(state(json_rpc_named_arguments))

        assert cursor(:main) == @safe_l1_block
        assert state.task_data.new_confirmations.cursor == @safe_l1_block
        assert rows() == []
      end

      # The window holds an event. The rows and the cursor change together.
      test "writes the rows and the cursor of a window with events", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()

        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain([
          build_send_root_updated_log(
            rollup_block_hash(blocks, 10),
            confirmation_transaction_hash,
            @confirmation_l1_block
          )
        ])

        state = run_main(state(json_rpc_named_arguments))

        assert cursor(:main) == @safe_l1_block
        assert state.task_data.new_confirmations.cursor == @safe_l1_block
        assert rows() == [{10, confirmation_transaction_hash}]
      end

      # The RPC node does not give the logs. The request gives an error after the
      # retries. The run fails, the cursor does not move, and the next run reads
      # the same window.
      test "does not move the cursor when an RPC request fails", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()

        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          logs_fail?: true
        )

        assert_raise(MatchError, fn -> run_main(state(json_rpc_named_arguments)) end)

        assert cursor(:main) == @main_cursor
        assert rows() == []
        assert is_nil(lifecycle_transaction(confirmation_transaction_hash))
      end

      # The discovery reads the same window again, for example after a restart
      # before the import. The second run changes nothing.
      test "changes nothing in a second run of the same window", %{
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
        rows_after_first_run = rows()
        confirmations_after_first_run = Repo.all(from(c in RollupBlockConfirmation, order_by: c.top))
        transactions_after_first_run = Repo.all(from(t in LifecycleTransaction, order_by: t.id))

        seed_cursors()
        run_main(state(json_rpc_named_arguments))

        assert cursor(:main) == @safe_l1_block
        assert rows() == rows_after_first_run
        assert Repo.all(from(c in RollupBlockConfirmation, order_by: c.top)) == confirmations_after_first_run
        assert Repo.all(from(t in LifecycleTransaction, order_by: t.id)) == transactions_after_first_run
      end

      # With `finalized_confirmations` set to `false`, the window starts at the
      # lower of the block after the cursor and the safe block, and it ends at the
      # latest block. Thus the process reads the blocks above the safe block again.
      # A re-org moved the confirmation transaction to a new block: the discovery
      # updates the block number of the transaction.
      test "reads the blocks above the safe block again when finalized_confirmations is false", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        # The cursor is above the safe block: the process reached the head before.
        seed_cursors(@confirmation_l1_block + 4)

        known_confirmation = insert_confirmation(@stale_confirmation_l1_block)
        known_confirmation_hash = to_string(known_confirmation.hash)
        insert_row(10, known_confirmation)

        expect_parent_chain(
          [build_send_root_updated_log(rollup_block_hash(blocks, 10), known_confirmation_hash, @confirmation_l1_block)],
          safe: @confirmation_l1_block,
          latest: @latest_l1_block
        )

        run_main(state(json_rpc_named_arguments, finalized_confirmations: false))

        assert cursor(:main) == @latest_l1_block
        assert rows() == [{10, known_confirmation_hash}]
        assert lifecycle_transaction(known_confirmation_hash).block_number == @confirmation_l1_block
      end

      # With `finalized_confirmations` set to `false`, the process reads the
      # blocks above the safe block again. A re-org replaced the confirmation
      # transaction of a known `top` with a different transaction: the row of
      # this `top` now points to the new transaction.
      test "replaces the transaction of a known top after a re-org when finalized_confirmations is false", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        # The cursor is above the safe block: the process reached the head before.
        seed_cursors(@confirmation_l1_block + 4)

        reorged_confirmation = insert_confirmation(@stale_confirmation_l1_block)
        insert_row(10, reorged_confirmation)

        new_confirmation_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(rollup_block_hash(blocks, 10), new_confirmation_hash, @confirmation_l1_block)],
          safe: @confirmation_l1_block,
          latest: @latest_l1_block
        )

        run_main(state(json_rpc_named_arguments, finalized_confirmations: false))

        assert cursor(:main) == @latest_l1_block
        assert rows() == [{10, new_confirmation_hash}]
        assert lifecycle_transaction(new_confirmation_hash).block_number == @confirmation_l1_block
      end

      # With `finalized_confirmations` set to `true`, the window ends at the safe
      # block. If the cursor is at the safe block, there is no window.
      test "does nothing when the cursor is at the safe block", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_cursors(@safe_l1_block)
        expect_parent_chain([])

        state = run_main(state(json_rpc_named_arguments))

        assert cursor(:main) == @safe_l1_block
        assert state.task_data.new_confirmations.cursor == @safe_l1_block
      end

      # The table of confirmations is empty, and the backfill cursor is above
      # `l1_rollup_init_block`. The main process waits for the first event of the
      # backfill process, and it sends no request.
      test "waits while the table is empty and the backfill process runs", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_cursors(@main_cursor, @backfill_cursor)
        expect_no_rpc()

        state = run_main(state(json_rpc_named_arguments))

        assert cursor(:main) == @main_cursor
        assert state.task_data.new_confirmations.cursor == @main_cursor
        assert state.task_data.historical_confirmations.cursor == @backfill_cursor
      end

      # The table of confirmations is empty, but the backfill cursor reached
      # `l1_rollup_init_block`. The rollup has no confirmation below the start
      # point. The main process reads its window.
      test "does not wait when the backfill process is complete", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_cursors()
        expect_parent_chain([])

        run_main(state(json_rpc_named_arguments))

        assert cursor(:main) == @safe_l1_block
      end

      # The table of confirmations has a row. The main process reads its window
      # while the backfill process runs.
      test "does not wait when the table has a row", %{json_rpc_named_arguments: json_rpc_named_arguments} do
        seed_cursors(@main_cursor, @backfill_cursor)
        insert_row(10, insert_confirmation(@earlier_confirmation_l1_block))
        expect_parent_chain([])

        run_main(state(json_rpc_named_arguments))

        assert cursor(:main) == @safe_l1_block
      end

      # The tests below hold an event with a block hash which the rollup RPC node
      # does not have. See the tests of the events of one window for the rule of
      # the block number. The tests seed the batches 7 (rollup blocks 1..8) and
      # 8 (rollup blocks 9..12), unless a test says otherwise.

      # Each event of the window is orphaned. The window gives no row, but the
      # cursor moves to the end of the window. Without this, the process reads
      # the same orphaned events again in each run.
      test "moves the cursor over a window where all events are orphaned", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        orphaned_block_hash = to_string(block_hash())
        orphaned_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(orphaned_block_hash, orphaned_transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(orphaned_transaction_hash, orphaned_block_hash, 8, 0)]
        )

        capture_log(fn ->
          state = run_main(state(json_rpc_named_arguments))
          assert state.task_data.new_confirmations.cursor == @safe_l1_block
        end)

        assert cursor(:main) == @safe_l1_block
        assert rows() == []
      end

      # The state of the event is in the batch 10, above the highest batch in
      # the database. The batch discovery adds the batches 9 and 10 later, so
      # the window is not ready. The process imports nothing, also not the row
      # of the other event, and it keeps its cursor.
      test "keeps the cursor when the batch of an event is above the highest batch", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @lower_confirmation_l1_block
            ),
            build_send_root_updated_log(block_hash, transaction_hash, @confirmation_l1_block)
          ],
          confirmed_states: [build_confirmed_state(transaction_hash, block_hash, 10, 0)]
        )

        log =
          capture_log(fn ->
            state = run_main(state(json_rpc_named_arguments))
            assert state.task_data.new_confirmations.cursor == @main_cursor
          end)

        assert log =~ "the batch #10 is not in the database yet"
        assert cursor(:main) == @main_cursor
        assert rows() == []
        assert is_nil(lifecycle_transaction(confirmation_transaction_hash))
      end

      # The database has the batches 5 and 8, and the state of the event is in
      # the batch 7. The batches 6 and 7 are a gap. The window is not ready until
      # the inspection for missing batches adds one of them.
      test "keeps the cursor when the batch of an event is in a gap between the batches", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..12)
        seed_cursors()
        seed_batch(5, 1, 4)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(transaction_hash, block_hash, 7, 0)]
        )

        # The gap gives the same result also after the discovery of historical
        # batches is complete.
        log = capture_log(fn -> run_main(state(json_rpc_named_arguments, historical_batches_completed?: true)) end)

        assert log =~ "the batch #7 is not in the database yet"
        assert cursor(:main) == @main_cursor
        assert rows() == []
      end

      # The block number of the state is 8, but the database and the rollup RPC
      # node do not have the block 8 yet. The window is not ready.
      test "keeps the cursor when the rollup node does not have the block at the computed number", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..5)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(transaction_hash, block_hash, 8, 0)]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "the rollup node does not have the block #8 yet"
        assert cursor(:main) == @main_cursor
        assert rows() == []
      end

      # The Rollup contract answers the call for the block of the creation with
      # an error that is not a revert. A later call can give the block, so the
      # window is not ready.
      test "keeps the cursor when the call for the block of the creation fails", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(transaction_hash, block_hash, 8, 0, creation_block_call: :failed)]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "cannot be handled now"
        assert log =~ "limit exceeded"
        assert cursor(:main) == @main_cursor
        assert rows() == []
      end

      # The data of the parent chain does not give the confirmed state of the
      # event, and a later run reads the same data. The process skips the event
      # and moves its cursor. Without this, the window stays not ready in every
      # run, and the discovery of confirmations stops.
      test "moves the cursor over an event with an unresolvable state", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [build_send_root_updated_log(block_hash, transaction_hash, @confirmation_l1_block)],
          confirmed_states: [build_confirmed_state(transaction_hash, block_hash, 8, 0, confirmation_event?: false)]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments)) end)

        assert log =~ "is skipped"
        assert log =~ "is not an AssertionConfirmed or a NodeConfirmed event"
        assert cursor(:main) == @safe_l1_block
        assert rows() == []
      end

      # The state of the event is in the batch 3, below the lowest batch in the
      # database, and the discovery of historical batches is complete. No batch
      # discovery adds the batch 3 later. The event confirms only rollup blocks
      # which the instance does not index. The main process skips the event,
      # imports the row of the other event, and moves its cursor.
      test "skips an event below the lowest batch and moves the cursor", %{
        json_rpc_named_arguments: json_rpc_named_arguments
      } do
        blocks = seed_blocks(1..12)
        seed_cursors()
        seed_batch(7, 1, 8)
        seed_batch(8, 9, 12)

        block_hash = to_string(block_hash())
        transaction_hash = to_string(transaction_hash())
        confirmation_transaction_hash = to_string(transaction_hash())

        expect_parent_chain(
          [
            build_send_root_updated_log(block_hash, transaction_hash, @lower_confirmation_l1_block),
            build_send_root_updated_log(
              rollup_block_hash(blocks, 10),
              confirmation_transaction_hash,
              @confirmation_l1_block
            )
          ],
          confirmed_states: [build_confirmed_state(transaction_hash, block_hash, 3, 0)]
        )

        log = capture_log(fn -> run_main(state(json_rpc_named_arguments, historical_batches_completed?: true)) end)

        assert log =~ "the batch #3 is below the batches that the instance indexes"
        assert cursor(:main) == @safe_l1_block
        assert rows() == [{10, confirmation_transaction_hash}]
        assert is_nil(lifecycle_transaction(transaction_hash))
      end
    end
  end
end
