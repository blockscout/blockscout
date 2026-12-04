# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Fetcher.Arbitrum.Utils.HelperTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Indexer.Fetcher.Arbitrum.Utils.Helper

  @failure_interval_threshold :timer.minutes(1)
  @cooldown_interval :timer.minutes(10)

  describe "run_scheduled_task/3" do
    setup do
      test_pid = self()

      runners = %{
        some_task: fn state ->
          send(test_pid, {:runner_called, state})
          {:ok, Map.put(state, :ran, true)}
        end
      }

      state = %{config: %{failure_interval_threshold: @failure_interval_threshold}}

      %{runners: runners, state: state}
    end

    test "runs the task when its timeout has elapsed", %{runners: runners, state: state} do
      timeout = now() - 1_000

      assert {:ok, %{ran: true}} = Helper.run_scheduled_task({timeout, :some_task}, runners, state)
      assert_received {:runner_called, ^state}
    end

    test "returns the runner result unchanged", %{state: state} do
      retry_result = {:retry, [{123, :some_task}], state}
      runners = %{some_task: fn _ -> retry_result end}

      assert Helper.run_scheduled_task({now(), :some_task}, runners, state) == retry_result
    end

    test "returns the task with the same timeout when the timeout has not elapsed",
         %{runners: runners, state: state} do
      timeout = now() + :timer.minutes(1)

      assert {:retry, [{^timeout, :some_task}], ^state} =
               Helper.run_scheduled_task({timeout, :some_task}, runners, state)

      refute_received {:runner_called, _}
    end

    test "applies a cooldown when the task has been failing longer than the threshold",
         %{runners: runners, state: state} do
      timeout = now() - @failure_interval_threshold - 1_000

      before_call = now()

      log =
        capture_log(fn ->
          assert {:retry, [{new_timeout, :some_task}], ^state} =
                   Helper.run_scheduled_task({timeout, :some_task}, runners, state)

          send(self(), {:new_timeout, new_timeout})
        end)

      after_call = now()

      assert_received {:new_timeout, new_timeout}
      assert new_timeout >= before_call + @cooldown_interval
      assert new_timeout <= after_call + @cooldown_interval
      assert log =~ "Task some_task has been failing abnormally, applying cooldown for 600 seconds"
      refute_received {:runner_called, _}
    end

    test "checks the timeout before the failure threshold", %{runners: runners, state: state} do
      state = put_in(state.config.failure_interval_threshold, 0)
      timeout = now() + :timer.minutes(1)

      assert {:retry, [{^timeout, :some_task}], ^state} =
               Helper.run_scheduled_task({timeout, :some_task}, runners, state)
    end

    test "drops a task without a runner and logs a warning", %{runners: runners, state: state} do
      log =
        capture_log(fn ->
          assert {:ok, ^state} = Helper.run_scheduled_task({now(), :unknown_task}, runners, state)
        end)

      assert log =~ "Unknown task type: :unknown_task"
      refute_received {:runner_called, _}
    end
  end

  defp now, do: DateTime.to_unix(DateTime.utc_now(), :millisecond)
end
