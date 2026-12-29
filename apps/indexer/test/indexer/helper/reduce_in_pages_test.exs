# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Helper.ReduceInPagesTest do
  use ExUnit.Case, async: false

  alias Explorer.BoundQueue
  alias Indexer.{BufferedTask, Helper}

  @moduletag :capture_log

  @page_size 4

  defmodule PagedTask do
    @moduledoc false
    @behaviour BufferedTask

    # `pending` is an agent with the entries that still have to be processed, as a DB table would be
    @impl BufferedTask
    def init(initial, reducer, %{test_pid: test_pid, pending: pending}) do
      Helper.reduce_in_pages(initial, reducer, __MODULE__, fn last_entry, limit ->
        send(test_pid, {:page_requested, last_entry, limit})

        pending
        |> Agent.get(& &1)
        |> Enum.filter(&(&1 > (last_entry || 0)))
        |> Enum.take(limit)
      end)
    end

    @impl BufferedTask
    def run(entries, %{test_pid: test_pid, pending: pending} = state) do
      send(test_pid, {:run, self(), entries})

      if state[:manual?] do
        receive do
          :finish -> :ok
        end
      end

      case Enum.filter(entries, &(&1 in Map.get(state, :failing, []))) do
        [] ->
          Agent.update(pending, &(&1 -- entries))
          :ok

        failed ->
          # do not spin too fast
          Process.sleep(5)
          {:retry, failed}
      end
    end
  end

  defmodule LossyQueue do
    @moduledoc false
    # Acts as `BufferedTask` that loses entries between any two checks
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)

    @impl GenServer
    def init(dropped_count), do: {:ok, dropped_count}

    @impl GenServer
    def handle_call({:make_room, count}, _from, dropped_count), do: {:reply, count, dropped_count}

    def handle_call(:await_queued_entries, _from, dropped_count), do: {:reply, 0, dropped_count}

    def handle_call(:queue_progress, _from, dropped_count),
      do: {:reply, %{size: 0, awaited_count: 0, dropped_count: dropped_count}, dropped_count + 1}
  end

  setup do
    initial_page_size = Application.get_env(:indexer, :fetcher_init_page_size)
    Application.put_env(:indexer, :fetcher_init_page_size, @page_size)
    on_exit(fn -> Application.put_env(:indexer, :fetcher_init_page_size, initial_page_size) end)
  end

  defp start_task(entries, state) do
    pending = start_supervised!({Agent, fn -> Enum.to_list(entries) end})
    start_supervised!({Task.Supervisor, name: PagedTask.TaskSupervisor})

    start_supervised!(
      {BufferedTask,
       [
         {PagedTask,
          state: Map.merge(%{test_pid: self(), pending: pending}, state),
          task_supervisor: PagedTask.TaskSupervisor,
          flush_interval: 50,
          max_batch_size: 1,
          max_concurrency: 1,
          poll: false},
         [name: PagedTask]
       ]}
    )

    pending
  end

  defp finish(entry) do
    assert_receive {:run, pid, [^entry]}, 1_500
    send(pid, :finish)
  end

  test "reduces entries of all the pages in order" do
    fetch_page = fn last_entry, limit -> Enum.slice(1..8, last_entry || 0, limit) end

    assert Helper.reduce_in_pages([], &[&1 | &2], __MODULE__, fetch_page) == Enum.to_list(8..1//-1)
  end

  test "requests the next page only when the previous one is taken from the queue" do
    start_task(1..6, %{manual?: true})

    assert_receive {:page_requested, nil, @page_size}
    Enum.each(1..2, &finish/1)
    refute_receive {:page_requested, _, _}, 700

    Enum.each(3..4, &finish/1)
    assert_receive {:page_requested, 4, @page_size}, 1_500
    Enum.each(5..6, &finish/1)
  end

  test "loads the rest of the pages when a whole page constantly fails" do
    pending = start_task(1..10, %{failing: 1..4})

    assert_receive {:run, _pid, [10]}, 5_000
    assert Enum.take(Agent.get(pending, & &1), 4) == [1, 2, 3, 4]
  end

  test "requests the pages again when the queue is shrunk" do
    pending = start_task(1..4, %{manual?: true})

    assert_receive {:run, pid, [1]}
    assert wait_for(fn -> BufferedTask.queue_progress(PagedTask).size == 3 end)
    assert :ok = GenServer.call(PagedTask, :shrink)
    assert %{size: 1, dropped_count: 2} = BufferedTask.queue_progress(PagedTask)

    send(pid, :finish)
    # 3 and 4 are lost, so they are loaded by the second pass
    Enum.each(2..4, &finish/1)

    assert wait_for(fn -> Agent.get(pending, & &1) == [] end)
  end

  test "does not request the pages again more than `max_replays` times" do
    start_supervised!(LossyQueue)
    fetch_page = fn last_entry, limit -> Enum.slice(1..6, last_entry || 0, limit) end

    # the first pass and two replays
    assert [] |> Helper.reduce_in_pages(&[&1 | &2], LossyQueue, fetch_page, max_replays: 2) |> Enum.frequencies() ==
             Map.new(1..6, &{&1, 3})

    assert [] |> Helper.reduce_in_pages(&[&1 | &2], LossyQueue, fetch_page, max_replays: 0) |> Enum.reverse() ==
             Enum.to_list(1..6)
  end

  test "loads new entries when the shrunk queue is full of constantly retried ones" do
    pending = start_task(1..10, %{failing: 1..4})
    assert wait_for(fn -> BufferedTask.queue_progress(PagedTask).size >= 2 end)
    assert :ok = GenServer.call(PagedTask, :shrink)

    assert wait_for(fn -> Agent.get(pending, & &1) == [1, 2, 3, 4] end, 10_000)
  end

  describe "BufferedTask queue accounting" do
    setup do
      start_supervised!({Task.Supervisor, name: PagedTask.TaskSupervisor})
      :ok
    end

    test "entries pushed to the front are awaited only while they are ahead of the awaited ones" do
      state = awaiting_state([1, 2])

      {:reply, :ok, state} = BufferedTask.handle_call({:push_front, [3]}, self(), state)
      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, [4]}, self(), state)
      assert %{size: 4, awaited_count: 3} = progress(state)

      state = take(state, 3)
      assert %{size: 1, awaited_count: 0} = progress(state)

      # all the awaited entries have been taken, so the new ones do not matter
      {:reply, :ok, state} = BufferedTask.handle_call({:push_front, [5, 6]}, self(), state)
      assert %{size: 3, awaited_count: 0} = progress(state)
    end

    test "entries removed by shrinking are not awaited" do
      state = awaiting_state([1, 2, 3, 4])

      {:reply, :ok, state, :hibernate} = BufferedTask.handle_call(:shrink, self(), state)
      assert %{size: 2, awaited_count: 2, dropped_count: 2} = progress(state)

      state = take(state, 1)
      # a retried entry keeps the queue nonempty
      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, [1]}, self(), state)
      assert %{size: 2, awaited_count: 1} = progress(state)

      assert %{size: 1, awaited_count: 0} = state |> take(1) |> progress()
    end

    test "shrinking does not raise the maximum size of the queue which is over it" do
      queue = Enum.reduce(1..30, %BoundQueue{}, fn i, queue -> queue |> BoundQueue.push_back(i) |> elem(1) end)

      assert {:ok, %BoundQueue{size: 2, maximum_size: 2}} = BoundQueue.shrink(%{queue | maximum_size: 2})
      assert {:ok, %BoundQueue{size: 15, maximum_size: 15}} = BoundQueue.shrink(%{queue | maximum_size: 20})
      assert {:ok, %BoundQueue{size: 15, maximum_size: 15}} = BoundQueue.shrink(queue)
    end

    test "rejected entries are counted as dropped" do
      state = state(%BoundQueue{maximum_size: 1})

      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, [1, 2, 3]}, self(), state)

      assert {:reply, %{size: 1, dropped_count: 2}, _state} =
               BufferedTask.handle_call(:queue_progress, self(), state)
    end

    test "the last batch of the initial streaming is accepted by the full queue" do
      state = state(%BoundQueue{maximum_size: 1})

      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, [1]}, self(), state)
      {:reply, :ok, state} = BufferedTask.handle_call({:push_back_last, [2]}, self(), state)

      assert {:reply, %{size: 2, dropped_count: 0}, _state} =
               BufferedTask.handle_call(:queue_progress, self(), state)
    end

    test "only the initial streaming may exceed the maximum size of the shrunk queue" do
      state = state(%BoundQueue{maximum_size: 2})
      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, [1, 2]}, self(), state)

      {:reply, 1, state} = BufferedTask.handle_call({:make_room, 4}, self(), %{state | max_concurrency: 1})
      state = %{state | max_concurrency: 0}

      # one entry and one more batch are allowed
      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, [3, 4]}, self(), state)
      assert %{bound_queue: %{size: 4, maximum_size: 2}, dropped_count: 0} = state

      # the allowance is used up
      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, [5]}, self(), state)
      assert %{bound_queue: %{size: 4, maximum_size: 2}, dropped_count: 1} = state

      # the other producers can't use the exceeded limit
      {:reply, :ok, state} = BufferedTask.handle_call({:push_front, [6]}, self(), state)
      {:reply, :ok, state} = BufferedTask.handle_call({:buffer, [7], false}, self(), state)
      {:noreply, state} = BufferedTask.handle_info(:flush, state)

      assert %{bound_queue: %{size: 4, maximum_size: 2}, dropped_count: 3} = state
    end

    defp awaiting_state(entries) do
      {:reply, :ok, state} = BufferedTask.handle_call({:push_back, entries}, self(), state(%BoundQueue{}))
      {:reply, count, state} = BufferedTask.handle_call(:await_queued_entries, self(), state)
      assert count == length(entries)
      state
    end

    defp progress(state) do
      {:reply, progress, _state} = BufferedTask.handle_call(:queue_progress, self(), state)
      progress
    end

    # starts a task with a batch of `count` entries, as a flush of the empty buffer does
    defp take(state, count) do
      {:noreply, new_state} =
        BufferedTask.handle_info(:flush, %{
          state
          | max_batch_size: count,
            max_concurrency: map_size(state.task_ref_to_batch) + 1
        })

      %{new_state | max_batch_size: 1, max_concurrency: 0}
    end

    # no tasks are started, as `max_concurrency` is 0
    defp state(bound_queue) do
      %BufferedTask{
        bound_queue: bound_queue,
        callback_module: PagedTask,
        callback_module_state: %{test_pid: self(), pending: start_supervised!({Agent, fn -> [] end}, id: make_ref())},
        task_supervisor: PagedTask.TaskSupervisor,
        flush_interval: :infinity,
        max_batch_size: 1,
        max_concurrency: 0
      }
    end
  end

  defp wait_for(condition, timeout \\ 5_000) do
    cond do
      condition.() ->
        true

      timeout <= 0 ->
        false

      true ->
        Process.sleep(20)
        wait_for(condition, timeout - 20)
    end
  end
end
