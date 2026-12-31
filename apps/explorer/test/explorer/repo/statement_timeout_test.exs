# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.Repo.StatementTimeoutTest do
  use Explorer.DataCase

  import ExUnit.CaptureLog

  alias Explorer.Repo.StatementTimeout

  describe "run/3" do
    test "returns the result of the function" do
      assert {:ok, [[1]]} = StatementTimeout.run(Repo, 1_000, & &1.query!("SELECT 1").rows)
    end

    test "returns an error and logs it when a query takes longer than the timeout" do
      log =
        capture_log(fn ->
          assert {:error, :statement_timeout} = StatementTimeout.run(Repo, 10, & &1.query!("SELECT pg_sleep(1)"))
        end)

      assert log =~ "aborted after running longer than 10 ms"

      # the connection is usable, and the timeout doesn't apply after the error
      assert %{rows: [[_]]} = Repo.query!("SELECT pg_sleep(0.05)")
    end

    test "raises the other database errors" do
      assert_raise Postgrex.Error, fn -> StatementTimeout.run(Repo, 1_000, & &1.query!("SELECT 1 / 0")) end
    end
  end
end
