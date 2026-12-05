# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.EventJournalFixTest do
  @moduledoc """
  Event journal fixes: `delete_task/2`, single-cutoff `trim/3`, shutdown
  exits pass through `record_task/3`. Real ETS table, real processes.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.EventJournal
  alias AshA2A.TaskStore.EventJournalEts

  defmodule ExitingJournal do
    @moduledoc false
    # A hand-written journal (no delete_task/2). The ref is {reason, path, pid}:
    # only the named path (:append | :trim) exits; every call reports itself
    # to pid so the test can assert which path ran.
    @behaviour AshA2A.Protocol.EventJournal
    def append({reason, path, pid}, _id, _gen, _event) do
      send(pid, {:called, :append})
      if path == :append, do: exit(reason), else: :ok
    end

    def replay_after(_ref, _id, _gen), do: {:ok, []}

    def trim({reason, path, pid}, _id, _keep) do
      send(pid, {:called, :trim})
      if path == :trim, do: exit(reason), else: :ok
    end
  end

  setup do
    name = :"ash_a2a_event_journal_fix_#{System.unique_integer([:positive])}"
    start_supervised!({EventJournalEts, name: name})
    %{name: name, journal: {EventJournalEts, name}}
  end

  test "delete_task removes one task's events and counters only", %{name: name, journal: j} do
    for g <- 1..3, do: :ok = EventJournal.append(j, "a", g, {:a, g})
    :ok = EventJournal.append(j, "b", 1, :b1)

    assert :ok = EventJournal.delete_task(j, "a")

    assert {:ok, []} = EventJournal.replay_after(j, "a", 0)
    assert {:ok, [:b1]} = EventJournal.replay_after(j, "b", 0)
    assert :ets.select_count(name, [{{{:counter, "a", :_}, :_}, [], [true]}]) == 0
    assert :ets.select_count(name, [{{{:counter, "b", :_}, :_}, [], [true]}]) == 1
  end

  test "delete_task is a no-op for a journal without the optional callback" do
    assert :ok = EventJournal.delete_task({ExitingJournal, {:shutdown, :trim, self()}}, "t")
  end

  test "trim keeps the newest keep_last across generations", %{name: name, journal: j} do
    for g <- 1..4, n <- 1..2, do: :ok = EventJournal.append(j, "t", g, {g, n})
    :ok = EventJournal.append(j, "other", 1, :o)

    assert :ok = EventJournal.trim(j, "t", 3)

    assert {:ok, [{3, 2}, {4, 1}, {4, 2}]} = EventJournal.replay_after(j, "t", 0)
    assert {:ok, [:o]} = EventJournal.replay_after(j, "other", 0)
    # Counters survive only for generations that still hold events.
    gens = :ets.select(name, [{{{:counter, "t", :"$1"}, :_}, [], [:"$1"]}]) |> Enum.sort()
    assert gens == [3, 4]
  end

  test "trim is a no-op under the limit and clears everything at zero", %{journal: j} do
    for n <- 1..3, do: :ok = EventJournal.append(j, "t", 1, n)
    assert :ok = EventJournal.trim(j, "t", 3)
    assert {:ok, [1, 2, 3]} = EventJournal.replay_after(j, "t", 0)
    assert :ok = EventJournal.trim(j, "t", 0)
    assert {:ok, []} = EventJournal.replay_after(j, "t", 0)
  end

  test "a large term is stored and replayed intact", %{journal: j} do
    blob = :crypto.strong_rand_bytes(200_000)
    event = %{blob: blob, nested: [1, {:two, 3}]}
    assert :ok = EventJournal.append(j, "t", 1, event)
    assert {:ok, [^event]} = EventJournal.replay_after(j, "t", 0)
  end

  test "trim tolerates a concurrent delete_task" do
    name = :"ash_a2a_event_journal_race_#{System.unique_integer([:positive])}"
    start_supervised!({EventJournalEts, name: name}, id: name)
    j = {EventJournalEts, name}
    for g <- 1..50, do: :ok = EventJournal.append(j, "t", g, g)

    trimmer = Task.async(fn -> for _ <- 1..200, do: EventJournal.trim(j, "t", 5) end)
    deleter = Task.async(fn -> for _ <- 1..200, do: EventJournal.delete_task(j, "t") end)

    assert Enum.all?(Task.await(trimmer), &(&1 == :ok))
    assert Enum.all?(Task.await(deleter), &(&1 == :ok))
  end

  for reason <- [:shutdown, {:shutdown, :because}] do
    test "record_task re-exits from the trim path on #{inspect(reason)}" do
      reason = unquote(Macro.escape(reason))
      task = AshA2A.Protocol.Task.new()
      me = self()

      {pid, ref} =
        spawn_monitor(fn ->
          EventJournal.record_task({ExitingJournal, {reason, :trim, me}}, nil, task)
        end)

      assert_receive {:DOWN, ^ref, :process, ^pid, ^reason}, 2_000
      # The exit came from trim, not append.
      assert_received {:called, :trim}
    end
  end

  test "record_task survives a dead journal (shutdown from GenServer.call)" do
    task = AshA2A.Protocol.Task.new()
    me = self()
    reason = {:shutdown, {GenServer, :call, [:journal, :req, 5000]}}

    {pid, ref} =
      spawn_monitor(fn ->
        EventJournal.record_task({ExitingJournal, {reason, :trim, me}}, nil, task)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert_received {:called, :trim}
  end

  test "record_task still swallows an ordinary exit" do
    task = AshA2A.Protocol.Task.new()
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        EventJournal.record_task({ExitingJournal, {:boom, :trim, me}}, nil, task)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert_received {:called, :trim}
  end
end
