# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AgentReconcile9Test do
  @moduledoc """
  Armstrong-audit H2: after an agent crash + restart over a durable store, a
  task left `:working` is failed with reason `agent_restarted`; terminal tasks
  are untouched; `reconcile_on_start: false` opts out.

  Real `use AshA2A.Protocol.Agent` GenServer over a hand-written real store
  delegating to `AshA2A.Protocol.TaskStore.ETS`. `GenServer.call` is serialised
  behind the `handle_continue` sweep, so no sleeps or polls are needed to
  observe its outcome.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.{Message, Part, Task, TaskStore}

  @key {__MODULE__, :test_pid}

  defmodule Store do
    def put(table, task), do: TaskStore.ETS.put(table, task)
    def get(table, id), do: TaskStore.ETS.get(table, id)
    def list_all(table, opts), do: TaskStore.ETS.list_all(table, opts)
  end

  defmodule BlockAgent do
    use AshA2A.Protocol.Agent,
      name: "reconcile9_agent",
      description: "blocks on demand"

    @impl AshA2A.Protocol.Agent
    def handle_message(m, ctx) do
      with "block" <- Message.text(m),
           pid when is_pid(pid) <-
             :persistent_term.get({AshA2A.AgentReconcile9Test, :test_pid}, nil) do
        send(pid, {:handler_started, ctx.task_id, self()})

        receive do
          :go -> :ok
        end
      end

      {:reply, [Part.Text.new("done")]}
    end
  end

  setup do
    :persistent_term.put(@key, self())
    on_exit(fn -> :persistent_term.erase(@key) end)

    table = :"reconcile9_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: table]})
    %{table: table, name: :"reconcile9_agent_#{System.unique_integer([:positive])}"}
  end

  defp start_agent(id, name, table, extra \\ []) do
    spec = %{
      id: id,
      restart: :temporary,
      start: {BlockAgent, :start_link, [[name: name, task_store: {Store, table}] ++ extra]}
    }

    start_supervised!(spec)
  end

  defp kill_agent(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
  end

  defp seed_working_then_crash(table, name) do
    pid = start_agent(:first, name, table)

    assert {:ok, admitted} =
             BlockAgent.call(pid, Message.new_user("block"), return_immediately: true)

    assert_receive {:handler_started, task_id, _handler}, 5_000
    assert task_id == admitted.id

    # `return_immediately` stores a new task `:submitted`; the agent does not
    # persist `:working` before the handler runs. Record the in-flight state a
    # durable worker would have written, so the crash leaves a `:working` row.
    assert {:ok, stored} = TaskStore.ETS.get(table, task_id)
    working = AshA2A.Protocol.Agent.State.transition(stored, :working)
    assert :ok = TaskStore.ETS.put(table, working)
    assert {:ok, %{status: %{state: :working}}} = TaskStore.ETS.get(table, task_id)

    kill_agent(pid)
    task_id
  end

  test "working task becomes failed(agent_restarted) after crash + restart", %{
    table: table,
    name: name
  } do
    task_id = seed_working_then_crash(table, name)

    pid = start_agent(:second, name, table)

    assert {:ok, task} = BlockAgent.get_task(pid, task_id)
    assert task.status.state == :failed
    assert task.metadata[:failure_reason] == "agent_restarted"
    assert {:ok, %{status: %{state: :failed}}} = TaskStore.ETS.get(table, task_id)
  end

  test "terminal tasks are untouched by the sweep", %{table: table, name: name} do
    done =
      Task.new(id: "done-1")
      |> Map.put(:status, Task.Status.new(:completed))

    canceled =
      Task.new(id: "canceled-1")
      |> Map.put(:status, Task.Status.new(:canceled))

    assert :ok = TaskStore.ETS.put(table, done)
    assert :ok = TaskStore.ETS.put(table, canceled)

    pid = start_agent(:only, name, table)

    assert {:ok, %{status: %{state: :completed}} = d} = BlockAgent.get_task(pid, "done-1")
    assert {:ok, %{status: %{state: :canceled}} = c} = BlockAgent.get_task(pid, "canceled-1")
    assert d.generation == done.generation
    assert c.generation == canceled.generation
  end

  test "reconcile_on_start: false leaves the working task alone", %{table: table, name: name} do
    task_id = seed_working_then_crash(table, name)

    pid = start_agent(:optout, name, table, reconcile_on_start: false)

    assert {:ok, task} = BlockAgent.get_task(pid, task_id)
    assert task.status.state == :working
  end
end
