# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.VerificationJobCleaner do
  @moduledoc """
  Deletes finished smart contract verification jobs from the `Que` storage.

  `Que` keeps completed and failed jobs forever, together with their arguments. The
  arguments of a verification job hold the whole submitted source code, and the storage
  is an in-memory Mnesia table, so without the cleanup every verification request takes
  up memory until the node is restarted.
  """

  alias Que.{Job, Persistence}

  @finished_statuses [:completed, :failed]

  @check_interval_in_milliseconds 50
  @max_checks 100

  # A finished job of this age has nothing left to run, so it is not cleaned up by its own
  # callback, e.g. because `on_failure/2` crashed.
  @stale_age_in_seconds 60

  @doc """
  Deletes the finished job, and the stale finished jobs of the same worker.

  It is meant to be called from the `on_teardown/1` callback of a worker. `Que` runs this
  callback after `on_success/1` or `on_failure/2`, so the verification status is saved by
  then, and `Explorer.Chain.SmartContract.VerificationStatus.fetch_status/1` doesn't need
  the job anymore.

  ## Parameters
  - `job`: The job passed to `on_teardown/1`.

  ## Returns
  - `:ok`
  """
  @spec clean(Job.t()) :: :ok
  def clean(%Job{id: id, worker: worker}) do
    delete_when_finished(id, @max_checks)
    delete_stale(worker)
  end

  # `Que` starts `on_teardown/1` before it stores the final status of the job. A job deleted
  # before that would be written back, so the final status has to be awaited.
  # A job which is not finished after all the checks is left for `delete_stale/1`.
  defp delete_when_finished(_id, 0), do: :ok

  defp delete_when_finished(id, checks_left) do
    case Persistence.find(id) do
      nil ->
        :ok

      %Job{status: status} when status in @finished_statuses ->
        Persistence.destroy(id)

      %Job{} ->
        Process.sleep(@check_interval_in_milliseconds)
        delete_when_finished(id, checks_left - 1)
    end
  end

  defp delete_stale(worker) do
    stale_before = NaiveDateTime.add(NaiveDateTime.utc_now(), -@stale_age_in_seconds, :second)

    worker
    |> Persistence.completed()
    |> Enum.concat(Persistence.failed(worker))
    |> Enum.filter(&(NaiveDateTime.compare(&1.updated_at, stale_before) == :lt))
    |> Enum.each(&Persistence.destroy(&1.id))
  end
end
