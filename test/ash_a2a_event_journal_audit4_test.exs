# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.EventJournalAudit4Test do
  @moduledoc """
  Audit S-a2a8: gap marker in an SSE journal replay range, trim vs gap-marker
  append, eviction vs same-task append (orphan rows), evict_loop skipping the
  kept task. Real ETS journal, real Plug.Test conn, real agent and task store.
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias AshA2A.Protocol.EventJournal
  alias AshA2A.TaskStore.EventJournalEts

  defmodule AskAgent do
    use AshA2A.Protocol.Agent,
      name: "audit4-ask",
      description: "leaves tasks input-required"

    @impl AshA2A.Protocol.Agent
    def handle_message(_message, _ctx),
      do: {:input_required, [AshA2A.Protocol.Part.Text.new("more?")]}
  end

  defp start_journal(opts) do
    name = :"ash_a2a_event_journal_audit4_#{System.unique_integer([:positive])}"
    start_supervised!({EventJournalEts, [name: name] ++ opts})
    {name, {EventJournalEts, name}}
  end

  defp count(name, pattern), do: :ets.select_count(name, [{pattern, [], [true]}])

  describe "SSE resubscribe with a gap marker in the replay range" do
    setup do
      store = :"audit4_store_#{System.unique_integer([:positive])}"

      start_supervised!(%{
        id: :store,
        start: {AshA2A.Protocol.TaskStore.ETS, :start_link, [[name: store]]}
      })

      spec = {AskAgent, task_store: {AshA2A.Protocol.TaskStore.ETS, store}}
      start_supervised!(spec)

      old = Application.get_all_env(:ash_a2a)
      Application.put_env(:ash_a2a, :resubscribe_orphan_grace_ms, 50)

      on_exit(fn ->
        for k <- [:event_journal, :resubscribe_orphan_grace_ms] do
          case Keyword.fetch(old, k) do
            {:ok, v} -> Application.put_env(:ash_a2a, k, v)
            :error -> Application.delete_env(:ash_a2a, k)
          end
        end
      end)

      {:ok, task} = AshA2A.Protocol.call(AskAgent, "hello")
      :ok = stop_supervised(AskAgent)
      start_supervised!(spec)

      %{task: task, gen: AshA2A.Protocol.Task.Generation.generation_of(task)}
    end

    defp status_event(task_id, gen, state) do
      %{
        "statusUpdate" => %{
          "taskId" => task_id,
          "status" => %{"state" => state},
          "generation" => gen
        }
      }
    end

    defp resubscribe(task_id, last_seen) do
      conn(:post, "/", "")
      |> AshA2A.Protocol.Plug.SSE.subscribe_task(AskAgent, task_id, 9, 1_000,
        params: %{"lastSeenGeneration" => last_seen},
        version: "1.1"
      )
    end

    test "healthy journal replays the event (control)", %{task: task, gen: gen} do
      {_name, j} = start_journal([])
      Application.put_env(:ash_a2a, :event_journal, j)

      :ok =
        EventJournal.append(
          j,
          task.id,
          gen + 1,
          status_event(task.id, gen + 1, "TASK_STATE_WORKING")
        )

      conn = resubscribe(task.id, gen)
      assert conn.resp_body =~ "TASK_STATE_WORKING"
    end

    test "a gap marker makes the journal unavailable: no partial replay, no crash",
         %{task: task, gen: gen} do
      {_name, j} = start_journal([])
      Application.put_env(:ash_a2a, :event_journal, j)

      :ok =
        EventJournal.append(
          j,
          task.id,
          gen + 2,
          status_event(task.id, gen + 2, "TASK_STATE_WORKING")
        )

      :ok =
        EventJournal.append(
          j,
          task.id,
          gen + 2,
          EventJournal.gap_marker(gen + 2, gen + 3, :disk_full)
        )

      # lastSeenGeneration != current generation, so the fallback is a
      # snapshot (a client already current resumes without one).
      conn = resubscribe(task.id, gen + 1)

      assert conn.state == :chunked
      # The incomplete journal is not served as if it were complete.
      # (the snapshot's own timeline legitimately mentions WORKING, so assert
      # on the replayed-event frame shape instead of the state string)
      refute conn.resp_body =~ "statusUpdate"
      refute conn.resp_body =~ "journalGap"
      # The fallback positively serves the task snapshot from the store.
      assert conn.resp_body =~ task.id
      assert conn.resp_body =~ "TASK_STATE_INPUT_REQUIRED"
    end
  end

  describe "bounded lock" do
    defp hold_lock(resource) do
      parent = self()

      pid =
        spawn_link(fn ->
          true = :global.set_lock({resource, self()}, [node()], 0)
          send(parent, {:locked, self()})

          receive do
            :release -> :ok
          end
        end)

      assert_receive {:locked, ^pid}, 5_000
      pid
    end

    test "a held task lock yields :journal_unavailable, bounded, not an infinite block" do
      {name, j} = start_journal(lock_retries: 1)
      holder = hold_lock({EventJournalEts, name, {:task, "locked"}})

      call = Task.async(fn -> EventJournal.append(j, "locked", 1, :x) end)
      assert {:error, :journal_unavailable} = Task.await(call, 10_000)

      # Another task is not serialized behind the held lock (cap :infinity).
      assert :ok = EventJournal.append(j, "free", 1, :y)

      send(holder, :release)
      ref = Process.monitor(holder)
      assert_receive {:DOWN, ^ref, :process, ^holder, _}, 5_000

      assert {:ok, []} = EventJournal.replay_after(j, "locked", 0)
      assert :ok = EventJournal.append(j, "locked", 1, :x)
    end

    test "a held table lock aborts appends and trims when the cap is finite" do
      {name, j} = start_journal(max_tasks: 2, lock_retries: 1)
      holder = hold_lock({EventJournalEts, name, :table})

      assert {:error, :journal_unavailable} =
               Task.await(Task.async(fn -> EventJournal.append(j, "a", 1, :x) end), 10_000)

      assert {:error, :journal_unavailable} =
               Task.await(Task.async(fn -> EventJournal.trim(j, "a", 1) end), 10_000)

      assert {:error, :journal_unavailable} =
               Task.await(Task.async(fn -> EventJournal.delete_task(j, "a") end), 10_000)

      send(holder, :release)
    end

    test "table_lock_retries bounds the table scope independently of lock_retries" do
      {name, j} = start_journal(max_tasks: 2, lock_retries: 50, table_lock_retries: 1)
      holder = hold_lock({EventJournalEts, name, :table})

      assert {:error, :journal_unavailable} =
               Task.await(Task.async(fn -> EventJournal.append(j, "a", 1, :x) end), 10_000)

      send(holder, :release)
      ref = Process.monitor(holder)
      assert_receive {:DOWN, ^ref, :process, ^holder, _}, 5_000

      assert :ok = EventJournal.append(j, "a", 1, :x)
    end

    test "lock_retries and table_lock_retries defaults and validation" do
      {name, _j} = start_journal([])
      assert [{_, 10}] = :ets.lookup(name, {:meta, :lock_retries})
      assert [{_, 100}] = :ets.lookup(name, {:meta, :table_lock_retries})

      {name2, _} = start_journal(lock_retries: 3)
      assert [{_, 3}] = :ets.lookup(name2, {:meta, :table_lock_retries})

      for bad <- [0, -1, :many, 1.5, nil] do
        assert_raise ArgumentError, ~r/:lock_retries/, fn ->
          EventJournalEts.start_link(name: :audit4_bad_lr, lock_retries: bad)
        end

        assert_raise ArgumentError, ~r/:table_lock_retries/, fn ->
          EventJournalEts.start_link(name: :audit4_bad_tlr, table_lock_retries: bad)
        end
      end
    end

    test "append re-scopes when the cap is lowered on a live table: no orphan rows" do
      {name, j} = start_journal([])
      for id <- ["a", "b", "c"], do: :ok = EventJournal.append(j, id, 1, id)

      true = :ets.insert(name, {{:meta, :max_tasks}, 1})
      assert :ok = EventJournal.append(j, "b", 2, "b2")

      assert {:ok, ["b", "b2"]} = EventJournal.replay_after(j, "b", 0)
      assert {:ok, []} = EventJournal.replay_after(j, "a", 0)
      assert {:ok, []} = EventJournal.replay_after(j, "c", 0)
      assert count(name, {{:task_seen, :_}, :_}) == 1
      assert count(name, {{:task_order, :_}, :_}) == 1
    end
  end

  describe "trim vs gap-marker append" do
    test "gap markers appended concurrently with trim never collide on {task, gen, seq}" do
      {name, j} = start_journal([])

      writer =
        Task.async(fn ->
          for g <- 1..150 do
            :ok = EventJournal.append(j, "t", g, g)
            :ok = EventJournal.append(j, "t", 1, EventJournal.gap_marker(1, g, :boom))
          end
        end)

      trimmer = Task.async(fn -> for _ <- 1..150, do: :ok = EventJournal.trim(j, "t", 5) end)

      Task.await(writer, 15_000)
      Task.await(trimmer, 15_000)

      # Quiescent: every further gap marker at the old generation must add
      # exactly one distinct row.
      before = count(name, {{"t", 1, :_}, :_})

      for i <- 1..20,
          do: :ok = EventJournal.append(j, "t", 1, EventJournal.gap_marker(1, i, :late))

      assert count(name, {{"t", 1, :_}, :_}) == before + 20

      keys = :ets.select(name, [{{{"t", 1, :"$1"}, :_}, [], [:"$1"]}])
      assert keys == Enum.uniq(keys)
    end

    test "a gap marker is dropped by trim once keep_last newer events exist" do
      {_name, j} = start_journal([])
      :ok = EventJournal.append(j, "t", 1, :one)
      :ok = EventJournal.append(j, "t", 1, EventJournal.gap_marker(1, 2, :boom))
      :ok = EventJournal.append(j, "t", 2, :two)
      :ok = EventJournal.append(j, "t", 3, :three)

      assert {:ok, replay} = EventJournal.replay_after(j, "t", 0)
      assert Enum.any?(replay, &EventJournal.gap_marker?/1)

      assert :ok = EventJournal.trim(j, "t", 2)
      assert {:ok, [:two, :three]} = EventJournal.replay_after(j, "t", 0)
    end

    test "trim keeps the counter of a generation that still has rows" do
      {name, j} = start_journal([])
      for g <- 1..6, do: :ok = EventJournal.append(j, "t", g, g)
      :ok = EventJournal.append(j, "t", 6, :six_b)
      assert :ok = EventJournal.trim(j, "t", 3)

      assert [{_, n}] = :ets.lookup(name, {:counter, "t", 6})
      assert n == 2
      assert {:ok, [5, 6, :six_b]} = EventJournal.replay_after(j, "t", 0)
    end
  end

  describe "eviction vs append of the same task" do
    test "no orphan rows: every event/counter row belongs to a registered task" do
      # Large table-lock budget: the stress asserts the no-orphan law, not
      # lock-timeout behavior, so a lock miss must not fail it.
      {name, j} = start_journal(max_tasks: 3, table_lock_retries: 2_000)

      ids = for i <- 1..6, do: "o#{i}"

      1..8
      |> Task.async_stream(
        fn w ->
          for round <- 1..60, id <- ids do
            :ok = EventJournal.append(j, id, round, {w, round})
            if rem(round, 17) == 0, do: :ok = EventJournal.delete_task(j, id)
          end
        end,
        max_concurrency: 8,
        timeout: 30_000
      )
      |> Enum.each(fn {:ok, _} -> :ok end)

      registered =
        :ets.select(name, [{{{:task_seen, :"$1"}, :_}, [], [:"$1"]}]) |> MapSet.new()

      assert MapSet.size(registered) <= 3

      event_tasks =
        :ets.select(name, [{{{:"$1", :_, :_}, :_}, [{:is_binary, :"$1"}], [:"$1"]}])

      counter_tasks = :ets.select(name, [{{{:counter, :"$1", :_}, :_}, [], [:"$1"]}])

      for t <- event_tasks ++ counter_tasks do
        assert MapSet.member?(registered, t), "orphan rows for unregistered task #{t}"
      end

      assert count(name, {{:task_order, :_}, :_}) == MapSet.size(registered)
    end
  end

  describe "evict_loop with the kept task as oldest" do
    test "younger victims are still evicted" do
      {name, j} = start_journal(max_tasks: 3)
      for id <- ["a", "b", "c"], do: :ok = EventJournal.append(j, id, 1, id)

      # Lower the cap on the live table, then append to the OLDEST task.
      true = :ets.insert(name, {{:meta, :max_tasks}, 1})
      :ok = EventJournal.append(j, "a", 2, "a2")

      assert {:ok, ["a", "a2"]} = EventJournal.replay_after(j, "a", 0)
      assert {:ok, []} = EventJournal.replay_after(j, "b", 0)
      assert {:ok, []} = EventJournal.replay_after(j, "c", 0)
      assert count(name, {{:task_seen, :_}, :_}) == 1
    end
  end

  describe "delete_task" do
    test "removes registry row and all rows" do
      {name, j} = start_journal([])
      for g <- 1..3, do: :ok = EventJournal.append(j, "d", g, g)
      assert :ok = EventJournal.delete_task(j, "d")
      assert :ets.lookup(name, {:task_seen, "d"}) == []
      assert count(name, {{"d", :_, :_}, :_}) == 0
      assert count(name, {{:counter, "d", :_}, :_}) == 0
    end
  end
end
