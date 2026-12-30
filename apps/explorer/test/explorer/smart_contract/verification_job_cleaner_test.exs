# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.VerificationJobCleanerTest do
  # not async because the job storage is shared
  use Explorer.DataCase, async: false

  import ExUnit.CaptureLog

  alias Explorer.SmartContract.Solidity.PublisherWorker, as: SolidityPublisherWorker
  alias Explorer.SmartContract.Stylus.PublisherWorker, as: StylusPublisherWorker
  alias Explorer.SmartContract.VerificationJobCleaner
  alias Explorer.SmartContract.Vyper.PublisherWorker, as: VyperPublisherWorker
  alias Que.{Job, Persistence}

  defmodule TestWorker do
    use Que.Worker

    # The sleep lets Que monitor the job process before it exits.
    def perform({:succeed, _source}), do: Process.sleep(50)

    def perform({:crash, _source}) do
      Process.sleep(50)
      raise "boom"
    end

    def on_teardown(job), do: VerificationJobCleaner.clean(job)
  end

  setup do
    workers = [TestWorker, SolidityPublisherWorker, StylusPublisherWorker, VyperPublisherWorker]
    delete_jobs = fn -> workers |> Enum.flat_map(&Persistence.all/1) |> Enum.each(&Persistence.destroy(&1.id)) end

    delete_jobs.()
    on_exit(delete_jobs)
  end

  test "deletes completed and failed jobs" do
    capture_log(fn ->
      {:ok, %Job{id: completed_id}} = Que.add(TestWorker, {:succeed, "source"})
      {:ok, %Job{id: failed_id}} = Que.add(TestWorker, {:crash, "source"})

      assert %Job{} = Persistence.find(failed_id)

      wait_until(fn -> is_nil(Persistence.find(completed_id)) and is_nil(Persistence.find(failed_id)) end)
    end)

    # the server doesn't write the jobs back
    Process.sleep(200)
    assert Persistence.all(TestWorker) == []
  end

  test "is used by all the verification workers" do
    capture_log(fn ->
      for worker <- [SolidityPublisherWorker, StylusPublisherWorker, VyperPublisherWorker] do
        # no `perform/1` clause matches these arguments, so the job fails
        {:ok, %Job{id: id}} = Que.add(worker, {:unknown})

        wait_until(fn -> is_nil(Persistence.find(id)) end)
      end
    end)
  end

  test "waits for the final status of the job" do
    %Job{} = job = insert_job(:started)
    task = Task.async(fn -> VerificationJobCleaner.clean(job) end)

    refute Task.yield(task, 200)
    assert %Job{status: :started} = Persistence.find(job.id)

    Persistence.update(%Job{job | status: :completed})

    assert Task.await(task) == :ok
    assert is_nil(Persistence.find(job.id))
  end

  test "deletes only the stale ones of the other finished jobs" do
    stale_completed = :completed |> insert_job() |> make_stale()
    stale_failed = :failed |> insert_job() |> make_stale()
    stale_queued = :queued |> insert_job() |> make_stale()
    recent_failed = insert_job(:failed)

    :completed |> insert_job() |> VerificationJobCleaner.clean()

    assert is_nil(Persistence.find(stale_completed.id))
    assert is_nil(Persistence.find(stale_failed.id))
    assert %Job{} = Persistence.find(stale_queued.id)
    assert %Job{} = Persistence.find(recent_failed.id)
  end

  defp insert_job(status) do
    TestWorker |> Job.new({:succeed, "source"}) |> Job.set_status(status) |> Persistence.insert()
  end

  # `Que.Persistence.update/1` always sets the current time, so the record is written directly.
  defp make_stale(%Job{id: id} = job) do
    updated_at = NaiveDateTime.add(NaiveDateTime.utc_now(), -120, :second)

    Memento.transaction!(fn ->
      Que.Persistence.Mnesia.DB.Jobs
      |> Memento.Query.read(id)
      |> Map.put(:updated_at, updated_at)
      |> Memento.Query.write()
    end)

    job
  end

  defp wait_until(condition, attempts \\ 100) do
    cond do
      condition.() ->
        :ok

      attempts == 0 ->
        flunk("the condition is not met in time")

      true ->
        Process.sleep(50)
        wait_until(condition, attempts - 1)
    end
  end
end
