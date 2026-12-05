# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.EventJournalAudit3Test do
  @moduledoc """
  Audit F11 (retention + delete_task), F13 (typed gap marker on append
  failure), F14 (one-pass trim). Real ETS tables, real telemetry handlers.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.EventJournal
  alias AshA2A.TaskStore.EventJournalEts

  defmodule FailingJournal do
    @moduledoc false
    # Hand-written real journal: refuses every event except gap markers,
    # which land in the ETS table `ref`. Reports each attempt to `pid`.
    @behaviour AshA2A.Protocol.EventJournal
    def append({table, pid}, id, gen, event) do
      if AshA2A.Protocol.EventJournal.gap_marker?(event) do
        :ets.insert(table, {{id, gen, :marker}, event})
        :ok
      else
        send(pid, {:attempt, id, gen})
        {:error, :disk_full}
      end
    end

    def replay_after({table, _pid}, id, gen),
      do: {:ok, :ets.select(table, [{{{id, :"$1", :_}, :"$2"}, [{:>, :"$1", gen}], [:"$2"]}])}

    def trim(_ref, _id, _keep), do: :ok
  end

  setup do
    name = :"ash_a2a_event_journal_audit3_#{System.unique_integer([:positive])}"
    %{name: name}
  end

  defp start_journal(name, opts) do
    start_supervised!({EventJournalEts, [name: name] ++ opts})
    {EventJournalEts, name}
  end

  # A task whose generation advanced past the initial one, so the real
  # record_task path (Delta.events) yields a statusUpdate to journal.
  defp working_task do
    AshA2A.Protocol.Task.Generation.append_status(
      AshA2A.Protocol.Task.new(),
      AshA2A.Protocol.Task.Status.new(:working)
    )
  end

  # Bounded deadline poll on an observable (no fixed sleeps).
  defp eventually(fun, deadline_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      truthy when truthy not in [nil, false] ->
        truthy

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition not met before deadline")
        else
          :erlang.yield()
          poll(fun, deadline)
        end
    end
  end

  describe "F11 delete_task and max_tasks retention" do
    test "delete_task removes events and registry rows, re-append works", %{name: name} do
      j = start_journal(name, [])
      :ok = EventJournal.append(j, "a", 1, :a1)
      :ok = EventJournal.append(j, "b", 1, :b1)

      assert :ok = EventJournal.delete_task(j, "a")

      assert {:ok, []} = EventJournal.replay_after(j, "a", 0)
      assert {:ok, [:b1]} = EventJournal.replay_after(j, "b", 0)
      assert :ets.lookup(name, {:task_seen, "a"}) == []
      assert :ets.select_count(name, [{{{:task_seen, :_}, :_}, [], [true]}]) == 1
      assert :ets.select_count(name, [{{{:task_order, :_}, :_}, [], [true]}]) == 1

      :ok = EventJournal.append(j, "a", 2, :a2)
      assert {:ok, [:a2]} = EventJournal.replay_after(j, "a", 0)
    end

    test "max_tasks evicts the oldest whole-task journal FIFO with telemetry", %{name: name} do
      me = self()
      handler = {__MODULE__, name}

      :telemetry.attach(
        handler,
        [:ash_a2a, :event_journal, :evicted],
        fn _event, measures, meta, _ -> send(me, {:evicted, measures, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      j = start_journal(name, max_tasks: 2)

      for id <- ["t1", "t2"], g <- 1..3, do: :ok = EventJournal.append(j, id, g, {id, g})
      refute_received {:evicted, _, _}

      :ok = EventJournal.append(j, "t3", 1, {"t3", 1})

      assert_receive {:evicted, %{count: 1}, %{task_id: "t1", max_tasks: 2}}, 2_000
      assert {:ok, []} = EventJournal.replay_after(j, "t1", 0)
      assert {:ok, [_, _, _]} = EventJournal.replay_after(j, "t2", 0)
      assert {:ok, [{"t3", 1}]} = EventJournal.replay_after(j, "t3", 0)
      assert :ets.select_count(name, [{{{:counter, "t1", :_}, :_}, [], [true]}]) == 0

      # Appending to an already-registered task never evicts.
      :ok = EventJournal.append(j, "t2", 4, {"t2", 4})
      refute_received {:evicted, _, _}

      :ok = EventJournal.append(j, "t4", 1, {"t4", 1})
      assert_receive {:evicted, _, %{task_id: "t2"}}, 2_000
    end

    test "max_tasks: 1 never evicts the task being appended", %{name: name} do
      j = start_journal(name, max_tasks: 1)
      :ok = EventJournal.append(j, "x", 1, :x1)
      :ok = EventJournal.append(j, "y", 1, :y1)

      assert {:ok, []} = EventJournal.replay_after(j, "x", 0)
      assert {:ok, [:y1]} = EventJournal.replay_after(j, "y", 0)
    end

    test "concurrent registration across many tasks respects the cap", %{name: name} do
      j = start_journal(name, max_tasks: 5)

      1..40
      |> Task.async_stream(fn i -> EventJournal.append(j, "c#{i}", 1, i) end,
        max_concurrency: 8,
        timeout: 5_000
      )
      |> Enum.each(fn {:ok, r} -> assert r == :ok end)

      eventually(fn ->
        :ets.select_count(name, [{{{:task_seen, :_}, :_}, [], [true]}]) <= 5
      end)

      remaining = :ets.select_count(name, [{{{:counter, :_, :_}, :_}, [], [true]}])
      assert remaining <= 5
    end
  end

  describe "F13 gap marker" do
    test "failed append records a typed gap marker at the failure generation" do
      table = :ets.new(:audit3_gap, [:ordered_set, :public])
      me = self()
      task = working_task()

      assert :ok = EventJournal.record_task({FailingJournal, {table, me}}, nil, task)

      assert_receive {:attempt, id, gen}, 2_000
      assert id == task.id

      assert {:ok, [marker | _]} = FailingJournal.replay_after({table, me}, id, gen - 1)
      assert EventJournal.gap_marker?(marker)
      assert %{"journalGap" => %{"fromGeneration" => ^gen, "toGeneration" => to}} = marker
      assert to >= gen
      assert marker["journalGap"]["reason"] =~ "disk_full"
    end

    test "gap_marker/3 is typed and gap_marker?/1 rejects other terms" do
      m = EventJournal.gap_marker(3, 5, :boom)
      assert EventJournal.gap_marker?(m)
      refute EventJournal.gap_marker?(%{"statusUpdate" => %{}})
      refute EventJournal.gap_marker?(:nope)
    end

    test "a healthy write appends no gap marker", %{name: name} do
      j = start_journal(name, [])
      task = working_task()
      assert :ok = EventJournal.record_task(j, nil, task)

      {:ok, events} = EventJournal.replay_after(j, task.id, 0)
      assert events != []
      refute Enum.any?(events, &EventJournal.gap_marker?/1)
    end
  end

  describe "F14 one-pass trim" do
    test "trim keeps exactly the newest keep_last events", %{name: name} do
      j = start_journal(name, [])
      for g <- 1..10, do: :ok = EventJournal.append(j, "t", g, g)

      assert :ok = EventJournal.trim(j, "t", 4)
      assert {:ok, [7, 8, 9, 10]} = EventJournal.replay_after(j, "t", 0)
      assert :ets.select_count(name, [{{{:counter, "t", :_}, :_}, [], [true]}]) == 4

      assert :ok = EventJournal.trim(j, "t", 100)
      assert {:ok, [7, 8, 9, 10]} = EventJournal.replay_after(j, "t", 0)
    end

    test "trim to zero deletes the task and its registry row", %{name: name} do
      j = start_journal(name, [])
      for g <- 1..3, do: :ok = EventJournal.append(j, "t", g, g)
      assert :ok = EventJournal.trim(j, "t", 0)
      assert {:ok, []} = EventJournal.replay_after(j, "t", 0)
      assert :ets.lookup(name, {:task_seen, "t"}) == []
    end

    test "concurrent append and trim never crash and keep order", %{name: name} do
      j = start_journal(name, [])

      writer =
        Task.async(fn -> for g <- 1..200, do: :ok = EventJournal.append(j, "t", g, g) end)

      trimmer =
        Task.async(fn -> for _ <- 1..200, do: :ok = EventJournal.trim(j, "t", 10) end)

      Task.await(writer, 10_000)
      Task.await(trimmer, 10_000)
      :ok = EventJournal.trim(j, "t", 10)

      {:ok, events} = EventJournal.replay_after(j, "t", 0)
      assert length(events) == 10
      assert events == Enum.sort(events)
      assert List.last(events) == 200
    end
  end
end
