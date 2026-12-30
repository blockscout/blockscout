# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Explorer.SmartContract.VerificationQueue do
  @moduledoc """
  Adds smart contract verification jobs to the `Que` queue, unless they exceed the limits.

  `Que` keeps the unfinished jobs in memory together with the submitted source code, so
  their total size and number are limited.
  """

  require Logger

  alias Explorer.SmartContract.VerificationLimits
  alias Que.Persistence

  # Limits the overhead of small jobs, which is not covered by the total size.
  @max_jobs 1_000

  @remote_call_timeout to_timeout(second: 5)

  @doc """
  Adds the verification job to the queue.

  The size of the queue is checked before the job is added, not atomically with it, so
  concurrent requests can slightly exceed the limit.

  ## Parameters
  - `worker`: The `Que.Worker` module processing the job.
  - `args`: The arguments of the job.

  ## Returns
  - `:ok` if the job is added.
  - `{:error, :source_too_large}` if the submitted data exceeds the limit.
  - `{:error, :queue_full}` if there are too many unfinished jobs.
  """
  @spec add(module(), tuple()) :: :ok | {:error, :source_too_large | :queue_full}
  def add(worker, args) do
    with :ok <- VerificationLimits.check_payload(args),
         :ok <- check_capacity(worker, VerificationLimits.payload_size(args)) do
      {:ok, _job} = Que.add(worker, args)
      :ok
    end
  end

  @doc """
  Returns the number and the total size of the unfinished jobs stored on the current node.
  """
  @spec usage() :: {non_neg_integer(), non_neg_integer()}
  def usage do
    Enum.reduce(Persistence.incomplete(), {0, 0}, fn job, {count, size} ->
      {count + 1, size + VerificationLimits.payload_size(job.arguments)}
    end)
  end

  defp check_capacity(worker, size) do
    {jobs_count, jobs_size} = worker |> storage_node() |> usage_on_node()

    if jobs_count < @max_jobs and jobs_size + size <= VerificationLimits.limit(:max_queue_size) do
      :ok
    else
      Logger.warning(
        "Smart-contract verification request is rejected: #{jobs_count} unfinished jobs take up #{jobs_size} bytes"
      )

      {:error, :queue_full}
    end
  end

  # `Que` registers the server of a worker globally, and the jobs are stored on its node.
  defp storage_node(worker) do
    case :global.whereis_name({Que.Server, worker}) do
      pid when is_pid(pid) -> node(pid)
      :undefined -> node()
    end
  end

  defp usage_on_node(node) when node == node(), do: usage()

  defp usage_on_node(node) do
    :erpc.call(node, __MODULE__, :usage, [], @remote_call_timeout)
  rescue
    # e.g. the other node runs the previous version, which has no such function
    error in ErlangError ->
      Logger.warning("Failed to get the size of the verification queue on #{node}: #{inspect(error)}")
      {0, 0}
  end
end
