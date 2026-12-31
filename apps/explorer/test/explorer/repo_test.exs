# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.RepoTest do
  use Explorer.DataCase

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Ecto.Changeset
  alias Explorer.Chain.InternalTransaction
  alias Explorer.Chain.InternalTransaction.DeleteQueue

  @moduletag :capture_log

  describe "safe_insert_all/3" do
    test "inserting duplicate rows in one chunk is logged before re-raising exception" do
      _transaction = insert(:transaction) |> with_block()

      params =
        params_for(
          :internal_transaction,
          from_address_hash: insert(:address).hash,
          to_address_hash: insert(:address).hash,
          index: 0,
          block_number: 35,
          transaction_index: 0
        )

      %Changeset{valid?: true, changes: changes} = InternalTransaction.changeset(%InternalTransaction{}, params)
      at = DateTime.utc_now()
      timestamped_changes = Map.merge(changes, %{inserted_at: at, updated_at: at})

      log =
        capture_log(fn ->
          assert_raise Postgrex.Error, fn ->
            Repo.safe_insert_all(
              InternalTransaction,
              [timestamped_changes, timestamped_changes],
              conflict_target: [:block_number, :transaction_index, :index],
              on_conflict: :replace_all
            )
          end
        end)

      assert log =~ "Chunk:\n"
      assert log =~ "index: 0"

      assert log =~
               "Options:\n\n[conflict_target: [:block_number, :transaction_index, :index], on_conflict: :replace_all]\n\n"

      assert log =~
               "Exception:\n\n** (Postgrex.Error) ERROR 21000 (cardinality_violation) ON CONFLICT DO UPDATE command cannot affect row a second time\n"
    end

    test "inserts all chunks" do
      assert {501, nil} = Repo.safe_insert_all(DeleteQueue, delete_queue_params(1..501), [])
      assert Repo.aggregate(DeleteQueue, :count) == 501
    end

    test "returns the rows of all chunks" do
      assert {501, inserted} =
               Repo.safe_insert_all(DeleteQueue, delete_queue_params(1..501), returning: true, timeout: :infinity)

      assert Enum.map(inserted, & &1.block_number) == Enum.to_list(1..501)
    end

    test "stores nothing when a later chunk fails" do
      params = Enum.concat(delete_queue_params(1..500), delete_queue_params([1]))

      assert_raise Postgrex.Error, fn -> Repo.safe_insert_all(DeleteQueue, params, []) end

      assert Repo.aggregate(DeleteQueue, :count) == 0
    end

    test "leaves the transaction of the caller usable when an exception is raised before reaching the database" do
      params = Enum.concat(delete_queue_params(1..500), delete_queue_params(["invalid"]))

      assert {:ok, :rescued} =
               Repo.transaction(fn ->
                 assert_raise Ecto.ChangeError, fn -> Repo.safe_insert_all(DeleteQueue, params, []) end
                 :rescued
               end)
    end
  end

  describe "run_atomically/3" do
    test "opens a transaction only for several statements" do
      refute Repo.run_atomically(0, &Repo.in_transaction?/0)
      refute Repo.run_atomically(1, &Repo.in_transaction?/0)
      assert Repo.run_atomically(2, &Repo.in_transaction?/0)
      assert Repo.run_atomically(2, &Repo.in_transaction?/0, timeout: :infinity)
    end
  end

  defp delete_queue_params(block_numbers) do
    now = DateTime.utc_now()

    Enum.map(block_numbers, &%{block_number: &1, inserted_at: now, updated_at: now})
  end
end
