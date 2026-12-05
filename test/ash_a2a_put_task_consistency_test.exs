# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.PutTaskConsistencyTest do
  @moduledoc """
  A-state5: a task write the store rejected must never be announced.

  Real `use AshA2A.Agent` GenServer (transport runtime) over a hand-written
  real store that delegates to `AshA2A.Protocol.TaskStore.ETS` and raises on
  `put` once its switch is flipped. Asserts final state: no webhook, no
  subscriber event, `tasks/get` still shows the last stored state, and the
  caller received a typed internal error (no raw store term).
  """
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.{Message, PushNotificationConfig, TaskStore}

  @key {__MODULE__, :test_pid}

  # Real store: ETS-backed; `put` raises while the switch (atomics) is 1.
  defmodule SwitchStore do
    def put({table, switch}, task) do
      if :atomics.get(switch, 1) == 1, do: raise("disk_full_secret_marker")
      TaskStore.ETS.put(table, task)
    end

    def get({table, _switch}, id), do: TaskStore.ETS.get(table, id)
  end

  # Real sender: reports every delivery to the test process.
  defmodule RecorderSender do
    @behaviour AshA2A.Protocol.PushNotificationSender

    @impl true
    def deliver(config, payload, opts) do
      send(Keyword.fetch!(opts, :test), {:webhook, config.id, payload})
      :ok
    end
  end

  defmodule GateAgent do
    use AshA2A.Agent,
      resource_or_domain: AshA2A.Test.Fixture.Echo,
      name: "put_task_consistency_agent"

    @impl AshA2A.Protocol.Agent
    def handle_message(_m, ctx) do
      case :persistent_term.get({AshA2A.PutTaskConsistencyTest, :test_pid}, nil) do
        nil ->
          :ok

        pid ->
          send(pid, {:handler_started, ctx.task_id, self()})

          receive do
            :go -> :ok
          end
      end

      {:reply, [AshA2A.Protocol.Part.Text.new("done")]}
    end
  end

  setup do
    :persistent_term.put(@key, self())
    on_exit(fn -> :persistent_term.erase(@key) end)

    table = :"put_task_consistency_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: table]})
    switch = :atomics.new(1, [])

    {:ok, pid} =
      GateAgent.start_link(
        name: :"gate_agent_#{System.unique_integer([:positive])}",
        task_store: {SwitchStore, {table, switch}},
        push_sender: {RecorderSender, test: self()}
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    ref = make_ref()
    me = self()

    :telemetry.attach(
      {__MODULE__, ref},
      [:a2a, :task_store, :put_failed],
      fn _e, _m, meta, _c -> send(me, {:put_failed, meta.task_id}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    %{agent: pid, switch: switch}
  end

  defp assert_typed_internal(error) do
    assert %{code: :internal_error, ref: ref} = error
    assert is_binary(ref)
    refute inspect(error) =~ "disk_full_secret_marker"
    refute inspect(error) =~ "store_write_failed"
  end

  defp register_observers(agent, task_id) do
    cfg = %PushNotificationConfig{id: "c1", task_id: task_id, url: "https://x.test/h"}
    assert {:ok, _} = GenServer.call(agent, {:set_push_config, cfg})
    assert {:ok, _} = GenServer.call(agent, {:subscribe, task_id})
  end

  test "admission write failure: caller gets a typed error, nothing is stored", %{
    agent: agent,
    switch: switch
  } do
    :persistent_term.erase(@key)
    :atomics.put(switch, 1, 1)

    assert {:error, error} = GenServer.call(agent, {:message, Message.new_user("hi"), []})
    assert_typed_internal(error)

    assert_received {:put_failed, task_id}
    assert {:error, :not_found} = GenServer.call(agent, {:get_task, task_id})
    refute_received {:webhook, _, _}
  end

  test "completion write failure: no webhook, no subscriber event, get_task stays :working, caller errors",
       %{agent: agent, switch: switch} do
    caller =
      Elixir.Task.async(fn ->
        GenServer.call(agent, {:message, Message.new_user("hi"), []})
      end)

    assert_receive {:handler_started, task_id, handler}, 5_000
    register_observers(agent, task_id)

    :atomics.put(switch, 1, 1)
    send(handler, :go)

    assert {:error, error} = Elixir.Task.await(caller, 5_000)
    assert_typed_internal(error)

    assert_received {:put_failed, ^task_id}
    refute_received {:a2a_task_event, ^task_id, _}
    refute_received {:webhook, _, _}

    assert {:ok, stored} = GenServer.call(agent, {:get_task, task_id})
    assert stored.status.state == :working
  end

  test "detached (return_immediately) completion write failure is not announced", %{
    agent: agent,
    switch: switch
  } do
    assert {:ok, admitted} =
             GenServer.call(
               agent,
               {:message, Message.new_user("hi"), [return_immediately: true]}
             )

    assert_receive {:handler_started, task_id, handler}, 5_000
    assert task_id == admitted.id
    register_observers(agent, task_id)

    :atomics.put(switch, 1, 1)
    send(handler, :go)

    assert_receive {:put_failed, ^task_id}, 5_000

    # Serialised after the agent finished folding the worker's result.
    assert {:ok, stored} = GenServer.call(agent, {:get_task, task_id})
    assert stored.status.state in [:submitted, :working]
    refute_received {:a2a_task_event, ^task_id, _}
    refute_received {:webhook, _, _}
  end
end
