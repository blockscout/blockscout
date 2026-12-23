# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Utility.DeferredImportQueueTest do
  use Explorer.DataCase

  alias Explorer.Chain.Log
  alias Explorer.Utility.DeferredImportQueue

  describe "enqueue/4" do
    test "is idempotent and keeps inserted_at of the existing rows" do
      first_timestamps = timestamps(~U[2026-01-01 00:00:00.000000Z])
      second_timestamps = timestamps(~U[2026-01-02 00:00:00.000000Z])

      assert :ok = DeferredImportQueue.enqueue(Repo, :logs, [2, 1, 2], first_timestamps)
      assert :ok = DeferredImportQueue.enqueue(Repo, :logs, [2, 3], second_timestamps)

      rows = DeferredImportQueue |> order_by(asc: :block_number) |> Repo.all()

      assert [
               %DeferredImportQueue{block_number: 1, kind: :logs},
               %DeferredImportQueue{block_number: 2, kind: :logs} = updated,
               %DeferredImportQueue{block_number: 3, kind: :logs}
             ] = rows

      assert updated.inserted_at == first_timestamps.inserted_at
      assert updated.updated_at == second_timestamps.updated_at
    end

    test "does nothing for an empty list" do
      assert :ok = DeferredImportQueue.enqueue(Repo, :logs, [], timestamps(DateTime.utc_now()))
      assert Repo.aggregate(DeferredImportQueue, :count) == 0
    end
  end

  describe "kinds" do
    test "the ZRC-2 kind is processed only on Zilliqa" do
      initial_chain_type = Application.get_env(:explorer, :chain_type)
      on_exit(fn -> Application.put_env(:explorer, :chain_type, initial_chain_type) end)

      Application.put_env(:explorer, :chain_type, :default)
      assert DeferredImportQueue.kinds() == [:logs]

      Application.put_env(:explorer, :chain_type, :zilliqa)
      assert DeferredImportQueue.kinds() == [:logs, :zilliqa_zrc2_tokens]
    end

    test "the rows of other kinds are not visible for :logs" do
      DeferredImportQueue.enqueue(Repo, :logs, [10], timestamps(DateTime.utc_now()))
      DeferredImportQueue.enqueue(Repo, :zilliqa_zrc2_tokens, [10, 20], timestamps(DateTime.utc_now()))

      insert(:block, number: 10, consensus: true)
      insert(:block, number: 20, consensus: true)

      assert DeferredImportQueue.batch(:logs, 10) == [10]
      assert DeferredImportQueue.block_numbers_pending?(:logs, [20]) == false
      assert DeferredImportQueue.block_range_pending?(:logs, 15, nil) == false
      assert {1, %DateTime{}} = DeferredImportQueue.stats(:logs)

      assert :ok = DeferredImportQueue.dequeue(Repo, :logs, [10, 20])

      assert DeferredImportQueue.stats(:logs) == {0, nil}

      assert %Postgrex.Result{rows: [[10, "zilliqa_zrc2_tokens"], [20, "zilliqa_zrc2_tokens"]]} =
               Repo.query!("SELECT block_number, kind FROM deferred_import_queue ORDER BY block_number")
    end

    test "only the known kinds can be stored" do
      assert_raise Postgrex.Error, ~r/invalid input value for enum deferred_import_queue_kind/, fn ->
        Repo.query!(
          "INSERT INTO deferred_import_queue (block_number, kind, inserted_at, updated_at) VALUES (10, 'other', now(), now())"
        )
      end
    end
  end

  describe "batch/2" do
    test "returns the heights with a consensus block not waiting for a refetch, from the highest one" do
      insert(:block, number: 10, consensus: true)
      insert(:block, number: 11, consensus: true)
      insert(:block, number: 12, consensus: true)
      insert(:block, number: 13, consensus: false)
      insert(:block, number: 15, consensus: true, refetch_needed: true)

      DeferredImportQueue.enqueue(Repo, :logs, Enum.to_list(10..15), timestamps(DateTime.utc_now()))

      assert DeferredImportQueue.batch(:logs, 2) == [12, 11]
      assert DeferredImportQueue.batch(:logs, 10) == [12, 11, 10]
    end

    test "doesn't return the heights still queued for the kinds the data of the kind is derived from" do
      insert(:block, number: 10, consensus: true)
      insert(:block, number: 11, consensus: true)

      DeferredImportQueue.enqueue(Repo, :zilliqa_zrc2_tokens, [10, 11], timestamps(DateTime.utc_now()))
      DeferredImportQueue.enqueue(Repo, :logs, [11], timestamps(DateTime.utc_now()))

      # the ZRC-2 token transfers are derived from the logs, so they wait for the logs of the height
      assert DeferredImportQueue.batch(:zilliqa_zrc2_tokens, 10) == [10]
      assert DeferredImportQueue.batch(:logs, 10) == [11]

      DeferredImportQueue.dequeue(Repo, :logs, [11])

      assert DeferredImportQueue.batch(:zilliqa_zrc2_tokens, 10) == [11, 10]
    end
  end

  describe "exclude_queued_heights/3" do
    test "excludes the rows at the heights queued for the kind" do
      Enum.each([10, 11, 12], &insert(:log, block: insert(:block, number: &1), block_number: &1))

      DeferredImportQueue.enqueue(Repo, :logs, [11], timestamps(DateTime.utc_now()))
      DeferredImportQueue.enqueue(Repo, :zilliqa_zrc2_tokens, [12], timestamps(DateTime.utc_now()))

      block_numbers = fn query -> query |> Repo.all() |> Enum.map(& &1.block_number) |> Enum.sort() end

      assert Log |> DeferredImportQueue.exclude_queued_heights(:logs) |> block_numbers.() == [10, 12]
    end

    test "returns the query as is when nothing has to be excluded" do
      assert DeferredImportQueue.exclude_queued_heights(Log, :logs, false) == Log
      assert DeferredImportQueue.exclude_queued_heights(Log, :logs, nil) == Log
    end

    test "keeps OFFSET 0 in the filter" do
      {sql, _params} = Repo.to_sql(:all, DeferredImportQueue.exclude_queued_heights(Log, :logs))

      # Without OFFSET 0 PostgreSQL turns the filter into an anti-join and may underestimate its result
      assert sql =~ ~r/NOT \(exists\(\(SELECT 1 .* OFFSET 0\)\)\)/
    end
  end

  describe "pending checks" do
    setup do
      DeferredImportQueue.enqueue(Repo, :logs, [100], timestamps(DateTime.utc_now()))
      :ok
    end

    test "block_range_pending?/4 supports open bounds" do
      assert DeferredImportQueue.block_range_pending?(:logs, nil, nil)
      assert DeferredImportQueue.block_range_pending?(:logs, nil, 100)
      refute DeferredImportQueue.block_range_pending?(:logs, nil, 99)
      assert DeferredImportQueue.block_range_pending?(:logs, 100, nil)
      refute DeferredImportQueue.block_range_pending?(:logs, 101, nil)
      assert DeferredImportQueue.block_range_pending?(:logs, 90, 110, api?: true)
      refute DeferredImportQueue.block_range_pending?(:logs, 90, 99, api?: true)
    end

    test "highest_block_number/3 supports an open upper bound" do
      DeferredImportQueue.enqueue(Repo, :logs, [90], timestamps(DateTime.utc_now()))
      DeferredImportQueue.enqueue(Repo, :zilliqa_zrc2_tokens, [95, 110], timestamps(DateTime.utc_now()))

      assert DeferredImportQueue.highest_block_number(:logs, nil) == 100
      assert DeferredImportQueue.highest_block_number(:logs, 100, api?: true) == 100
      assert DeferredImportQueue.highest_block_number(:logs, 99) == 90
      assert DeferredImportQueue.highest_block_number(:logs, 89) == nil
    end

    test "block_numbers_pending?/3" do
      refute DeferredImportQueue.block_numbers_pending?(:logs, [])
      refute DeferredImportQueue.block_numbers_pending?(:logs, [99])
      assert DeferredImportQueue.block_numbers_pending?(:logs, [99, 100], api?: true)
    end

    test "stats/1 returns the count and the oldest inserted_at" do
      oldest = ~U[2026-01-01 00:00:00.000000Z]
      DeferredImportQueue.enqueue(Repo, :logs, [101], timestamps(oldest))

      assert {2, ^oldest} = DeferredImportQueue.stats(:logs)
    end
  end

  test "pending_message/1" do
    assert DeferredImportQueue.pending_message(:logs) ==
             "Some logs within this block range have not yet been processed"
  end

  defp timestamps(datetime), do: %{inserted_at: datetime, updated_at: datetime}
end
