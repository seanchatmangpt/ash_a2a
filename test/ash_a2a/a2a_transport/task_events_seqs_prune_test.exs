# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.A2ATransport.TaskEventsSeqsPruneTest do
  use ExUnit.Case, async: false

  alias AshA2A.A2ATransport
  alias AshA2A.A2ATransport.{PushConfigStore, TaskEvents}

  @transport :W118Transport
  @cap 5

  setup do
    start_supervised!({Registry, keys: :duplicate, name: A2ATransport.registry_name(@transport)})

    start_supervised!(
      {PushConfigStore, name: A2ATransport.push_store_name(@transport), max_per_task: 4}
    )

    start_supervised!(
      {TaskEvents,
       name: A2ATransport.events_name(@transport),
       transport: @transport,
       retention_ms: 600_000,
       max_events: 100,
       max_tracked_tasks: @cap,
       push: [],
       event_log: nil}
    )

    :ok
  end

  defp status(task_id, state),
    do: %{"statusUpdate" => %{"taskId" => task_id, "status" => %{"state" => state}}}

  defp tracked_seqs do
    %{seqs: seqs} = :sys.get_state(A2ATransport.events_name(@transport))
    seqs
  end

  test "seqs size stays <= cap and newest tasks are retained" do
    n = @cap + 7

    for i <- 1..n do
      id = "t#{i}"
      TaskEvents.publish(@transport, id, "status-update", status(id, "working"))
    end

    seqs = tracked_seqs()
    assert map_size(seqs) <= @cap

    for i <- (n - @cap + 1)..n, do: assert(Map.has_key?(seqs, "t#{i}"))
    assert TaskEvents.backlog(@transport, "t1") == []
    assert [{1, _, _, _}] = TaskEvents.backlog(@transport, "t#{n}")
  end

  test "recently updated task survives eviction over older ones" do
    for i <- 1..@cap do
      id = "t#{i}"
      TaskEvents.publish(@transport, id, "status-update", status(id, "working"))
    end

    TaskEvents.publish(@transport, "t1", "status-update", status("t1", "working"))
    TaskEvents.publish(@transport, "new", "status-update", status("new", "working"))

    seqs = tracked_seqs()
    assert map_size(seqs) == @cap
    assert Map.has_key?(seqs, "t1")
    refute Map.has_key?(seqs, "t2")
  end

  test "a subscribed task is never evicted: seq continues and subscriber keeps receiving" do
    TaskEvents.subscribe(@transport, "A")
    assert 1 == TaskEvents.publish(@transport, "A", "status-update", status("A", "working"))
    assert_receive {:a2a_task_event, "A", 1, _, _, _}, 1_000

    for i <- 1..(@cap + 5) do
      id = "o#{i}"
      TaskEvents.publish(@transport, id, "status-update", status(id, "working"))
    end

    assert Map.has_key?(tracked_seqs(), "A")
    assert 2 == TaskEvents.publish(@transport, "A", "status-update", status("A", "working"))
    assert_receive {:a2a_task_event, "A", 2, _, _, _}, 1_000
    assert [{1, _, _, _}, {2, _, _, _}] = TaskEvents.backlog(@transport, "A")
  end

  test "a stale sweep timer from before an eviction does not purge a reused seq" do
    events = Process.whereis(A2ATransport.events_name(@transport))
    TaskEvents.publish(@transport, "done", "status-update", status("done", "completed"), true)

    for i <- 1..(@cap + 1) do
      id = "f#{i}"
      TaskEvents.publish(@transport, id, "status-update", status(id, "working"))
    end

    refute Map.has_key?(tracked_seqs(), "done")
    assert 1 == TaskEvents.publish(@transport, "done", "status-update", status("done", "working"))

    # The pre-eviction timer (epoch 0) fires now with the reused seq 1.
    send(events, {:sweep, "done", 1, 0})
    assert Map.has_key?(tracked_seqs(), "done")
  end

  test "terminal task is pruned by its retention sweep" do
    TaskEvents.publish(@transport, "done", "status-update", status("done", "completed"), true)
    assert Map.has_key?(tracked_seqs(), "done")

    send(Process.whereis(A2ATransport.events_name(@transport)), {:sweep, "done", 1})

    refute Map.has_key?(tracked_seqs(), "done")
    assert TaskEvents.backlog(@transport, "done") == []
  end
end
