# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Indexer.Helper.ReduceInPagesTest do
  use ExUnit.Case, async: false

  alias Explorer.BoundQueue
  alias Indexer.{BufferedTask, Helper}

  defmodule PagedTask do
    @moduledoc false
    @behaviour BufferedTask

    @impl BufferedTask
    def init(initial, reducer, test_pid) do
      Helper.reduce_in_pages(initial, reducer, __MODULE__, fn last_entry, page_size ->
        send(test_pid, {:page_requested, last_entry})
        Enum.slice(1..10, last_entry || 0, page_size)
      end)
    end

    @impl BufferedTask
    def run(entries, test_pid) do
      send(test_pid, {:run, self(), entries})

      receive do
        :finish -> :ok
      end
    end
  end

  setup do
    initial_page_size = Application.get_env(:indexer, :fetcher_init_page_size)
    Application.put_env(:indexer, :fetcher_init_page_size, 4)
    on_exit(fn -> Application.put_env(:indexer, :fetcher_init_page_size, initial_page_size) end)
  end

  test "reduces entries of all the pages in order" do
    fetch_page = fn last_entry, page_size -> Enum.slice(1..8, last_entry || 0, page_size) end

    assert Helper.reduce_in_pages([], &[&1 | &2], __MODULE__, fetch_page) == Enum.to_list(8..1//-1)
  end

  test "requests the next page only when the queue has room for it" do
    start_supervised!({Task.Supervisor, name: PagedTask.TaskSupervisor})

    start_supervised!(
      {BufferedTask,
       [
         {PagedTask,
          state: self(),
          task_supervisor: PagedTask.TaskSupervisor,
          flush_interval: 50,
          max_batch_size: 1,
          max_concurrency: 1,
          poll: false},
         [name: PagedTask]
       ]}
    )

    assert_receive {:page_requested, nil}
    assert_receive {:run, pid, [1]}

    # 3 entries are left in the queue, which is more than a half of the page
    refute_receive {:page_requested, _}, 700
    assert BufferedTask.queue_size(PagedTask) == {3, nil}

    send(pid, :finish)
    assert_receive {:run, pid, [2]}
    assert_receive {:page_requested, 4}, 1_000

    Enum.reduce(3..10, pid, fn entry, pid ->
      send(pid, :finish)
      assert_receive {:run, next_pid, [^entry]}, 1_500
      next_pid
    end)

    assert_receive {:page_requested, 8}
  end

  test "reports the maximum size of the shrunk queue" do
    {:ok, queue} =
      BoundQueue.push_back_until_maximum_size(%BoundQueue{}, [1, 2, 3, 4]) |> elem(0) |> BoundQueue.shrink()

    assert {:reply, {2, 2}, _state} =
             BufferedTask.handle_call(:queue_size, self(), %BufferedTask{
               bound_queue: queue,
               callback_module: nil,
               callback_module_state: nil,
               task_supervisor: nil,
               flush_interval: nil,
               max_batch_size: nil
             })
  end
end
