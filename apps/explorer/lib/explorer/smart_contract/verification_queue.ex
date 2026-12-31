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

  # The private data of `conn` read by `Phoenix.Router.Helpers` and the generated helpers
  @route_helpers_keys [:phoenix_endpoint, :phoenix_router, :phoenix_router_url, :phoenix_static_url]

  # The number of retries takes up to a few seconds, see `:global.set_lock/3`.
  @lock_retries 5

  # Limits the overhead of small jobs, which is not covered by the total size.
  @max_jobs 1_000

  @remote_call_timeout to_timeout(second: 5)

  @doc """
  Adds the verification job to the queue.

  The size of the queue is checked and the job is added under a lock shared by all the
  workers storing jobs on the same node, so concurrent requests can't exceed the limit. If
  the lock can't be taken in a few seconds, or the size can't be read from the node storing
  the jobs, the queue is considered full.

  The rest of the request is not kept with the job, see `detach_from_request/1`.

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
    with :ok <- VerificationLimits.check_payload(args) do
      add_under_lock(worker, detach_from_request(args), storage_node(worker))
    end
  end

  defp add_under_lock(worker, args, node) do
    case :global.trans({__MODULE__, self()}, fn -> check_and_add(worker, args, node) end, [node], @lock_retries) do
      :aborted ->
        # not a full queue, but the request has to be repeated as well
        Logger.warning("Smart-contract verification request is rejected: the lock of the queue is not released")
        {:error, :queue_full}

      result ->
        result
    end
  end

  defp check_and_add(worker, args, node) do
    with :ok <- check_capacity(node, VerificationLimits.payload_size(args)) do
      {:ok, _job} = Que.add(worker, args)
      :ok
    end
  end

  # Removes the references to the request data which is not a part of the job, otherwise it
  # stays in memory uncounted: `conn`, and the whole JSON body, which the decoded strings are
  # parts of. Only the data needed to render an old UI form with the result is kept in `conn`:
  # the parameter selecting the form and the data used by the route helpers.
  defp detach_from_request(%Plug.Conn{params: params, private: private, script_name: script_name}) do
    # a longer value can't be a known verification type, and it wouldn't be counted
    kept_params =
      case params do
        %{"verification_type" => type} when is_binary(type) and byte_size(type) <= 64 ->
          %{"verification_type" => :binary.copy(type)}

        _ ->
          %{}
      end

    %Plug.Conn{
      params: kept_params,
      private: private |> Map.filter(&route_helpers_data?/1) |> detach_from_request(),
      script_name: detach_from_request(script_name)
    }
  end

  defp detach_from_request(term) when is_binary(term) do
    if :binary.referenced_byte_size(term) > byte_size(term), do: :binary.copy(term), else: term
  end

  defp detach_from_request(term) when is_struct(term), do: term
  defp detach_from_request(term) when is_list(term), do: Enum.map(term, &detach_from_request/1)

  defp detach_from_request(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> detach_from_request() |> List.to_tuple()

  defp detach_from_request(term) when is_map(term),
    do: Map.new(term, fn {key, value} -> {detach_from_request(key), detach_from_request(value)} end)

  defp detach_from_request(term), do: term

  defp route_helpers_data?({key, _value}) when key in @route_helpers_keys, do: true
  # the paths the routers are mounted on, stored by the router module
  defp route_helpers_data?({_router, {script_name, forwards}}) when is_list(script_name) and is_map(forwards), do: true
  defp route_helpers_data?(_), do: false

  @doc """
  Returns the number and the total size of the unfinished jobs stored on the current node.
  """
  @spec usage() :: {non_neg_integer(), non_neg_integer()}
  def usage do
    Enum.reduce(Persistence.incomplete(), {0, 0}, fn job, {count, size} ->
      {count + 1, size + VerificationLimits.payload_size(job.arguments)}
    end)
  end

  @doc false
  # Public only to be tested with an unavailable node
  @spec check_capacity(node(), non_neg_integer()) :: :ok | {:error, :queue_full}
  def check_capacity(node, size) do
    max_size = VerificationLimits.limit(:max_queue_size)

    case usage_on_node(node) do
      {:ok, {jobs_count, jobs_size}} when jobs_count < @max_jobs and jobs_size + size <= max_size ->
        :ok

      {:ok, {jobs_count, jobs_size}} ->
        Logger.warning(
          "Smart-contract verification request is rejected: #{jobs_count} unfinished jobs take up #{jobs_size} bytes"
        )

        {:error, :queue_full}

      :error ->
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

  defp usage_on_node(node) when node == node(), do: {:ok, usage()}

  defp usage_on_node(node) do
    {:ok, :erpc.call(node, __MODULE__, :usage, [], @remote_call_timeout)}
  rescue
    error in ErlangError ->
      Logger.warning("Failed to get the size of the verification queue on #{node}: #{inspect(error)}")

      case error.original do
        # During a rolling update the other node can run the previous version, which has no
        # such function. The requests should not be rejected until it is updated.
        {:exception, :undef, [{__MODULE__, :usage, [], _} | _]} -> {:ok, {0, 0}}
        _ -> :error
      end
  end
end
