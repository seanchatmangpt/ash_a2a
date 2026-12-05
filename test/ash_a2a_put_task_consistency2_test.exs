# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.PutTaskConsistency2Test do
  @moduledoc """
  A-state6: protocol-agent paths (`AshA2A.Protocol.Agent`) must never return
  the raw `{:store_write_failed, reason}` term and never announce a write the
  store rejected.

  Real `use AshA2A.Protocol.Agent` GenServer over a hand-written real store
  that delegates to `AshA2A.Protocol.TaskStore.ETS` and raises on `put` once
  its switch is flipped (same pattern as `ash_a2a_put_task_consistency_test`).
  Asserts final state: typed internal error with an opaque ref, no store term
  in `inspect(error)`, no webhook, no subscriber event, `get_task` still at
  its last stored state.

  Documented behaviour: a failed write on a detached path (no caller waiting)
  leaves the task at its last stored state and is only logged.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.{Artifact, Message, Part, PushNotificationConfig, Task, TaskStore}

  @key {__MODULE__, :test_pid}

  defmodule SwitchStore do
    def put({table, switch}, task) do
      if :atomics.get(switch, 1) == 1, do: raise("disk_full_secret_marker")
      TaskStore.ETS.put(table, task)
    end

    def get({table, _switch}, id), do: TaskStore.ETS.get(table, id)
  end

  defmodule RecorderSender do
    @behaviour AshA2A.Protocol.PushNotificationSender

    @impl true
    def deliver(config, payload, opts) do
      send(Keyword.fetch!(opts, :test), {:webhook, config.id, payload})
      :ok
    end
  end

  defmodule GateAgent do
    use AshA2A.Protocol.Agent,
      name: "put_task_consistency2_agent",
      description: "blocks on demand so tests can fail the store mid-flight",
      capabilities: %{user_artifacts: true}

    @impl AshA2A.Protocol.Agent
    def handle_message(m, ctx) do
      text = Message.text(m)

      case :persistent_term.get({AshA2A.PutTaskConsistency2Test, :test_pid}, nil) do
        pid when is_pid(pid) and text in ["block", "crash"] ->
          send(pid, {:handler_started, ctx.task_id, self()})

          receive do
            :go -> :ok
          end

          if text == "crash", do: raise("handler_crash_marker")

        _ ->
          :ok
      end

      {:reply, [Part.Text.new("done")]}
    end
  end

  setup do
    :persistent_term.put(@key, self())
    on_exit(fn -> :persistent_term.erase(@key) end)

    table = :"put_task_consistency2_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: table]})
    switch = :atomics.new(1, [])

    {:ok, pid} =
      GateAgent.start_link(
        name: :"gate2_agent_#{System.unique_integer([:positive])}",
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

  # Webhooks are delivered from processes under PushTaskSupervisor, so a bare
  # refute_received can pass before delivery ran. Fence: wait (deadline-based,
  # no fixed sleep) until every in-flight delivery process has exited -- each
  # sends its {:webhook, ...} message before exiting -- then refute, with a
  # bounded refute_receive as the final check.
  defp refute_webhook do
    deadline = System.monotonic_time(:millisecond) + 5_000
    await_push_idle(deadline)
    refute_receive {:webhook, _, _}, 50
  end

  defp await_push_idle(deadline) do
    cond do
      Elixir.Task.Supervisor.children(AshA2A.Protocol.PushTaskSupervisor) == [] ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("push deliveries still in flight after 5s")

      true ->
        :erlang.yield()
        await_push_idle(deadline)
    end
  end

  defp register_observers(agent, task_id) do
    cfg = %PushNotificationConfig{id: "c1", task_id: task_id, url: "https://x.test/h"}
    assert {:ok, _} = GenServer.call(agent, {:set_push_config, cfg})
    assert {:ok, _} = GenServer.call(agent, {:subscribe, task_id})
  end

  # Admit a blocked task (stored before its worker starts); returns the
  # pending caller, task id and handler pid.
  defp admit_blocked(agent, text) do
    caller =
      Elixir.Task.async(fn ->
        GateAgent.call(agent, Message.new_user(text), admit_first: true)
      end)

    assert_receive {:handler_started, task_id, handler}, 5_000
    {caller, task_id, handler}
  end

  test "positive control: webhook and subscriber event DO arrive when the store works", %{
    agent: agent
  } do
    {caller, task_id, handler} = admit_blocked(agent, "block")
    register_observers(agent, task_id)

    send(handler, :go)
    assert {:ok, done} = Elixir.Task.await(caller, 5_000)
    assert Task.terminal?(done)

    assert_receive {:webhook, "c1", _payload}, 5_000
    assert_receive {:a2a_task_event, ^task_id, _}, 5_000
  end

  test "admit_first admission write failure: typed error, nothing stored", %{
    agent: agent,
    switch: switch
  } do
    :persistent_term.erase(@key)
    :atomics.put(switch, 1, 1)

    assert {:error, error} = GateAgent.call(agent, Message.new_user("hi"), admit_first: true)
    assert_typed_internal(error)

    assert_received {:put_failed, task_id}
    assert {:error, :not_found} = GateAgent.get_task(agent, task_id)
    refute_webhook()
  end

  test "return_immediately admission write failure: typed error, nothing stored", %{
    agent: agent,
    switch: switch
  } do
    :persistent_term.erase(@key)
    :atomics.put(switch, 1, 1)

    assert {:error, error} =
             GateAgent.call(agent, Message.new_user("hi"), return_immediately: true)

    assert_typed_internal(error)

    assert_received {:put_failed, task_id}
    assert {:error, :not_found} = GateAgent.get_task(agent, task_id)
    refute_webhook()
  end

  test "stream_chunk, artifact updates, cancel and completion fail typed, unannounced", %{
    agent: agent,
    switch: switch
  } do
    {caller, task_id, handler} = admit_blocked(agent, "block")
    register_observers(agent, task_id)
    assert {:ok, before} = GateAgent.get_task(agent, task_id)
    refute Task.terminal?(before)

    :atomics.put(switch, 1, 1)

    # stream_chunk
    assert {:error, e1} =
             GenServer.call(agent, {:stream_chunk, task_id, "art", Part.Text.new("c")})

    assert_typed_internal(e1)

    # apply_artifact_updates
    artifact = struct(Artifact, artifact_id: "ua", parts: [Part.Text.new("u")])

    assert {:error, e2} =
             GenServer.call(agent, {:apply_artifact_updates, task_id, [{artifact, false, nil}]})

    assert_typed_internal(e2)

    # cancel
    assert {:error, e3} = GateAgent.cancel(agent, task_id)
    assert_typed_internal(e3)

    # worker completion (apply_default_result)
    send(handler, :go)
    assert {:error, e4} = Elixir.Task.await(caller, 5_000)
    assert_typed_internal(e4)

    refute_received {:a2a_task_event, ^task_id, _}
    refute_webhook()

    assert {:ok, stored} = GateAgent.get_task(agent, task_id)
    assert stored.status.state == before.status.state
    assert stored.artifacts == before.artifacts
  end

  test "worker crash with a failing store: caller gets a typed error, not {:ok, task}", %{
    agent: agent,
    switch: switch
  } do
    {caller, task_id, handler} = admit_blocked(agent, "crash")
    register_observers(agent, task_id)
    assert {:ok, before} = GateAgent.get_task(agent, task_id)

    :atomics.put(switch, 1, 1)
    send(handler, :go)

    assert {:error, error} = Elixir.Task.await(caller, 5_000)
    assert_typed_internal(error)
    refute inspect(error) =~ "handler_crash_marker"

    refute_received {:a2a_task_event, ^task_id, _}
    refute_webhook()

    assert {:ok, stored} = GateAgent.get_task(agent, task_id)
    assert stored.status.state == before.status.state
  end

  test "detached completion write failure (persist_and_announce) is not announced", %{
    agent: agent,
    switch: switch
  } do
    assert {:ok, admitted} =
             GateAgent.call(agent, Message.new_user("block"), return_immediately: true)

    assert_receive {:handler_started, task_id, handler}, 5_000
    assert task_id == admitted.id
    register_observers(agent, task_id)

    :atomics.put(switch, 1, 1)
    send(handler, :go)

    assert_receive {:put_failed, ^task_id}, 5_000

    # Serialised after the agent folded the worker's result.
    assert {:ok, stored} = GateAgent.get_task(agent, task_id)
    refute Task.terminal?(stored)
    refute_received {:a2a_task_event, ^task_id, _}
    refute_webhook()
  end

  test "detached worker crash with a failing store leaves the last stored state", %{
    agent: agent,
    switch: switch
  } do
    assert {:ok, admitted} =
             GateAgent.call(agent, Message.new_user("crash"), return_immediately: true)

    assert_receive {:handler_started, task_id, handler}, 5_000
    assert task_id == admitted.id
    register_observers(agent, task_id)

    :atomics.put(switch, 1, 1)
    send(handler, :go)

    assert_receive {:put_failed, ^task_id}, 5_000

    assert {:ok, stored} = GateAgent.get_task(agent, task_id)
    refute Task.terminal?(stored)
    refute_received {:a2a_task_event, ^task_id, _}
    refute_webhook()
  end
end
