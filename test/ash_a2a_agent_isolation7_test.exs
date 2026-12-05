# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AgentIsolation7Test do
  @moduledoc """
  Armstrong-audit H1/H3/H4: a stray message, a raising user `handle_cancel/1`
  and a raising store `get` must never crash the protocol agent; failures are
  typed internal errors (opaque ref, no raw terms).

  Real `use AshA2A.Protocol.Agent` GenServer over a hand-written real store
  delegating to `AshA2A.Protocol.TaskStore.ETS`.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.{Message, Part, TaskStore}

  @key {__MODULE__, :test_pid}

  defmodule SwitchStore do
    def put({table, _switch}, task), do: TaskStore.ETS.put(table, task)

    def get({table, switch}, id) do
      if :atomics.get(switch, 1) == 1, do: raise("get_secret_marker")
      TaskStore.ETS.get(table, id)
    end
  end

  defmodule CancelAgent do
    use AshA2A.Protocol.Agent,
      name: "isolation7_agent",
      description: "blocks on demand; handle_cancel always raises"

    @impl AshA2A.Protocol.Agent
    def handle_message(m, ctx) do
      with "block" <- Message.text(m),
           pid when is_pid(pid) <-
             :persistent_term.get({AshA2A.AgentIsolation7Test, :test_pid}, nil) do
        send(pid, {:handler_started, ctx.task_id, self()})

        receive do
          :go -> :ok
        end
      end

      {:reply, [Part.Text.new("done")]}
    end

    @impl AshA2A.Protocol.Agent
    def handle_cancel(_ctx), do: raise("cancel_secret_marker")
  end

  setup do
    :persistent_term.put(@key, self())
    on_exit(fn -> :persistent_term.erase(@key) end)

    table = :"isolation7_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: table]})
    switch = :atomics.new(1, [])

    {:ok, pid} =
      CancelAgent.start_link(
        name: :"isolation7_agent_#{System.unique_integer([:positive])}",
        task_store: {SwitchStore, {table, switch}}
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    %{agent: pid, switch: switch}
  end

  defp assert_typed_internal(error, marker) do
    assert %{code: :internal_error, ref: ref} = error
    assert is_binary(ref)
    refute inspect(error) =~ marker
  end

  test "stray messages do not kill the agent", %{agent: agent} do
    send(agent, :totally_unexpected)
    send(agent, {:random, make_ref()})

    # GenServer.call is serialised after both stray messages were handled.
    assert {:error, :not_found} = CancelAgent.get_task(agent, "missing")
    assert Process.alive?(agent)
  end

  test "raising handle_cancel yields a typed error and the agent survives", %{agent: agent} do
    assert {:ok, admitted} =
             CancelAgent.call(agent, Message.new_user("block"), return_immediately: true)

    assert_receive {:handler_started, task_id, handler}, 5_000
    assert task_id == admitted.id

    assert {:error, error} = CancelAgent.cancel(agent, task_id)
    assert_typed_internal(error, "cancel_secret_marker")
    assert Process.alive?(agent)

    assert {:ok, stored} = CancelAgent.get_task(agent, task_id)
    refute AshA2A.Protocol.Task.terminal?(stored)

    send(handler, :go)
  end

  test "store raising on get yields a typed error, not an agent crash", %{
    agent: agent,
    switch: switch
  } do
    :atomics.put(switch, 1, 1)

    assert {:error, error} = CancelAgent.get_task(agent, "not-in-memory")
    assert_typed_internal(error, "get_secret_marker")
    assert Process.alive?(agent)

    :atomics.put(switch, 1, 0)
    assert {:error, :not_found} = CancelAgent.get_task(agent, "not-in-memory")
  end
end
