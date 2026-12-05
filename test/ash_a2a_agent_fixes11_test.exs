# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AgentFixes11Test do
  @moduledoc """
  Skeptic findings on `AshA2A.Protocol.Agent`: the detached stream drainer is
  started and monitored atomically (a fast child is completion, never a
  failure), and the restart reconcile sweep neither overwrites a task that
  moved since it was read nor swallows page errors / truncation silently.
  Real agents and real ETS stores; waits are message receives, not sleeps.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshA2A.Protocol.Agent.State
  alias AshA2A.Protocol.{Message, Part, Task, TaskStore}

  defmodule FailingListStore do
    def put(table, task), do: TaskStore.ETS.put(table, task)
    def get(table, id), do: TaskStore.ETS.get(table, id)
    def list_all(_table, _opts), do: {:error, :boom}
  end

  defmodule PlainStore do
    def put(table, task), do: TaskStore.ETS.put(table, task)
    def get(table, id), do: TaskStore.ETS.get(table, id)
    def list_all(table, opts), do: TaskStore.ETS.list_all(table, opts)
  end

  defmodule StreamAgent do
    use AshA2A.Protocol.Agent,
      name: "fixes11_stream_agent",
      description: "returns a one-element stream"

    @impl AshA2A.Protocol.Agent
    def handle_message(_m, _ctx), do: {:stream, [Part.Text.new("x")]}
  end

  defp start_agent(name, extra) do
    start_supervised!(%{
      id: name,
      restart: :temporary,
      start: {StreamAgent, :start_link, [[name: name] ++ extra]}
    })
  end

  defp working_task(id) do
    Task.new(id: id) |> Map.put(:status, Task.Status.new(:working))
  end

  defp table do
    name = :"fixes11_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: name]}, id: name)
    name
  end

  defp await_terminal(task_id) do
    receive do
      {:a2a_task_event, ^task_id, %{status: %{state: s}} = t}
      when s in [:completed, :failed, :canceled, :rejected] ->
        t
    after
      5_000 -> flunk("no terminal event for #{task_id}")
    end
  end

  test "detached stream drainer completing fast yields completed, not failed" do
    pid = start_agent(:"fixes11_stream_#{System.unique_integer([:positive])}", [])

    for _ <- 1..20 do
      assert {:ok, admitted} =
               StreamAgent.call(pid, Message.new_user("go"),
                 return_immediately: true,
                 subscribe: self()
               )

      assert %{status: %{state: :completed}} = await_terminal(admitted.id)
    end
  end

  test "put_task_if_current refuses a write over a task that moved since the read" do
    table = table()
    state = %State{module: nil, task_store: {PlainStore, table}}

    read = working_task("moved-1")
    assert :ok = TaskStore.ETS.put(table, read)

    # A completion lands after the sweep's read.
    completed = State.transition(read, :completed)
    assert :ok = TaskStore.ETS.put(table, completed)

    failed = State.transition(read, :failed)
    assert {:error, :stale} = State.put_task_if_current(state, read, failed)
    assert {:ok, %{status: %{state: :completed}}} = TaskStore.ETS.get(table, "moved-1")

    # Unmoved task: write goes through.
    fresh = working_task("unmoved-1")
    assert :ok = TaskStore.ETS.put(table, fresh)

    assert {:ok, _} = State.put_task_if_current(state, fresh, State.transition(fresh, :failed))
    assert {:ok, %{status: %{state: :failed}}} = TaskStore.ETS.get(table, "unmoved-1")
  end

  test "list_by_status_checked reports truncation at the page cap" do
    table = table()
    state = %State{module: nil, task_store: {PlainStore, table}}
    for id <- ["t1", "t2", "t3"], do: :ok = TaskStore.ETS.put(table, working_task(id))

    assert {tasks, :truncated} =
             State.list_by_status_checked(state, :working, max_pages: 1, page_size: 1)

    assert length(tasks) == 1

    assert {all, nil} = State.list_by_status_checked(state, :working, page_size: 10)
    assert length(all) == 3
  end

  test "sweep with a failing page read warns and records the incomplete status" do
    table = table()
    name = :"fixes11_sweep_#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        pid = start_agent(name, task_store: {FailingListStore, table})
        # call is serialised behind the handle_continue sweep
        _ = StreamAgent.get_task(pid, "none")
        send(self(), {:pid, pid})
      end)

    assert_received {:pid, pid}
    assert log =~ "reconcile sweep incomplete"

    assert %{reconcile_sweep: %{incomplete: incomplete}} = :sys.get_state(pid).runtime
    assert {:submitted, :page_error} in incomplete
    assert {:working, :page_error} in incomplete
  end
end
