# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Migrator.HeavyDbIndexOperation.CreateInternalTransactionsToAddressIdNonzeroPartialIndexTest do
  use Explorer.DataCase, async: false

  alias Explorer.Chain.InternalTransaction
  alias Explorer.Migrator.{FillInternalTransactionsAddressIds, HeavyDbIndexOperation, MigrationStatus}

  alias Explorer.Migrator.HeavyDbIndexOperation.{
    CreateInternalTransactionsToAddressIdNonzeroPartialIndex,
    CreateInternalTransactionsToAddressIdPartialIndex,
    DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex,
    Helper
  }

  @index_name "internal_transactions_to_address_id_nonzero_partial_index"

  setup do
    configuration = Application.get_env(:explorer, HeavyDbIndexOperation)
    Application.put_env(:explorer, HeavyDbIndexOperation, Keyword.merge(configuration || [], check_interval: 50))

    on_exit(fn ->
      Application.put_env(:explorer, HeavyDbIndexOperation, configuration)
    end)

    :ok
  end

  test "creates the index only after all the dependencies are completed" do
    # with blocks in the DB `init/1` leaves the operation to the status checks
    insert(:block)
    migration_name = CreateInternalTransactionsToAddressIdNonzeroPartialIndex.migration_name()

    {:ok, pid} = CreateInternalTransactionsToAddressIdNonzeroPartialIndex.start_link([])
    ref = Process.monitor(pid)

    for dependency <- [
          FillInternalTransactionsAddressIds,
          CreateInternalTransactionsToAddressIdPartialIndex,
          DropInternalTransactionsBlockNumberDescTransactionIndexDescIndexDescIndex
        ] do
      refute_receive {:DOWN, ^ref, :process, ^pid, _}, 150
      assert MigrationStatus.get_status(migration_name) == nil
      assert Helper.db_index_exists_and_valid?(@index_name) == %{exists?: false, valid?: nil}

      insert(:db_migration_status, migration_name: dependency.migration_name(), status: "completed")
    end

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert MigrationStatus.get_status(migration_name) == "completed"
    assert Helper.db_index_exists_and_valid?(@index_name) == %{exists?: true, valid?: true}
  end

  test "the index covers the conditions of the internal transactions query without zero-value calls" do
    :ok = CreateInternalTransactionsToAddressIdNonzeroPartialIndex.db_index_operation()

    query =
      InternalTransaction
      |> where([it], it.to_address_id == ^1)
      |> InternalTransaction.where_is_different_from_parent_transaction()
      |> InternalTransaction.include_zero_value(false)
      |> order_by([it], desc: it.block_number, desc: it.transaction_index, desc: it.index)
      |> limit(51)
      |> select([it], it.index)

    # the zero is a literal
    {sql, _params} = Repo.to_sql(:all, query)
    assert sql =~ ~s("value" > 0)

    # the table is empty, so the planner has to be told not to scan it
    Repo.query!("SET LOCAL enable_seqscan = off")
    plan = Repo.explain(:all, query)

    assert plan =~ @index_name
    # the predicate of the index implies all the conditions but the address
    refute plan =~ "Filter"
    refute plan =~ "Sort"
  end
end
