# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Chain.Import.WriteLockTest do
  # The tests must not write to the `logs` table before `with_table_locked/2`:
  # the sandbox transaction would hold its lock, and the locker would hang.
  use Explorer.DataCase

  alias Explorer.Chain.{Log, TokenTransfer}
  alias Explorer.Chain.Import.WriteLock

  defmodule MissingTable do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "deferred_write_lock_missing_table" do
      field(:id, :integer)
    end
  end

  setup do
    initial_config = Application.get_env(:explorer, WriteLock)
    reset_flags()

    on_exit(fn ->
      if is_nil(initial_config),
        do: Application.delete_env(:explorer, WriteLock),
        else: Application.put_env(:explorer, WriteLock, initial_config)

      reset_flags()
    end)

    :ok
  end

  describe "acquire/3" do
    test "takes the lock of a free table" do
      assert {:ok, :ok} = Repo.transaction(fn -> WriteLock.acquire(Repo, Log) end)
      refute WriteLock.locked?(Log)
    end

    test "gives up after the lock timeout, keeps the transaction usable and then doesn't wait at all" do
      put_lock_timeout(500)

      with_table_locked("logs", fn ->
        {:ok, results} =
          Repo.transaction(fn ->
            lock_timeout_before = show_lock_timeout()

            {first_time, first_result} = :timer.tc(fn -> WriteLock.acquire(Repo, Log) end, :millisecond)
            {second_time, second_result} = :timer.tc(fn -> WriteLock.acquire(Repo, Log) end, :millisecond)

            %{
              first: {first_time, first_result},
              second: {second_time, second_result},
              lock_timeout: {lock_timeout_before, show_lock_timeout()},
              select: Repo.query!("SELECT 1").rows
            }
          end)

        # the first probe waits for the lock timeout
        assert {first_time, :locked} = results.first
        assert first_time >= 400
        assert first_time < 500 + 5_000

        # the next probes don't wait since the table is known to be locked
        assert {second_time, :locked} = results.second
        assert second_time < 400

        # the transaction is still usable, and its lock timeout is reset
        assert results.select == [[1]]
        assert {lock_timeout, lock_timeout} = results.lock_timeout

        assert WriteLock.locked?(Log)
      end)
    end

    test "never waits when the lock timeout is 0" do
      put_lock_timeout(0)

      with_table_locked("logs", fn ->
        {time, {:ok, result}} =
          :timer.tc(fn -> Repo.transaction(fn -> WriteLock.acquire(Repo, Log) end) end, :millisecond)

        assert result == :locked
        assert time < 1_000
      end)
    end

    test "keeps the locked state of each table separately" do
      put_lock_timeout(100)

      with_table_locked("logs", fn ->
        assert {:ok, :locked} = Repo.transaction(fn -> WriteLock.acquire(Repo, Log) end)
        assert {:ok, :ok} = Repo.transaction(fn -> WriteLock.acquire(Repo, TokenTransfer) end)

        assert WriteLock.locked?(Log)
        refute WriteLock.locked?(TokenTransfer)
      end)
    end

    test "resets the locked state once the table is writable again" do
      put_lock_timeout(100)

      with_table_locked("logs", fn ->
        assert {:ok, :locked} = Repo.transaction(fn -> WriteLock.acquire(Repo, Log, nowait: true) end)
        assert WriteLock.locked?(Log)
      end)

      assert {:ok, :ok} = Repo.transaction(fn -> WriteLock.acquire(Repo, Log) end)
      refute WriteLock.locked?(Log)
    end

    test "raises the errors other than a lock conflict" do
      error =
        assert_raise Postgrex.Error, fn ->
          Repo.transaction(fn -> WriteLock.acquire(Repo, MissingTable) end)
        end

      assert %Postgrex.Error{postgres: %{code: :undefined_table}} = error
      refute WriteLock.locked?(MissingTable)
    end
  end

  defp put_lock_timeout(lock_timeout) do
    config = Application.get_env(:explorer, WriteLock) || []
    Application.put_env(:explorer, WriteLock, Keyword.merge(config, lock_timeout: lock_timeout))
  end

  defp show_lock_timeout do
    %Postgrex.Result{rows: [[value]]} = Repo.query!("SHOW lock_timeout")
    value
  end

  defp reset_flags do
    Enum.each([Log, TokenTransfer, MissingTable], fn schema ->
      :persistent_term.erase({WriteLock, schema.__schema__(:source)})
    end)
  end
end
