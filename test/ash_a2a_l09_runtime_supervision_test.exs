defmodule AshA2A.L09.Agent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "l09_agent", description: "L09 supervision/retention"

  @impl AshA2A.Protocol.Agent
  def handle_message(message, _ctx) do
    case AshA2A.Protocol.Message.text(message) do
      "block" ->
        send(:l09_test, {:worker, self()})

        receive do
          :never -> :ok
        end

        {:reply, [AshA2A.Protocol.Part.Text.new("unreachable")]}

      _ ->
        {:reply, [AshA2A.Protocol.Part.Text.new("ok")]}
    end
  end
end

defmodule AshA2A.L09RuntimeSupervisionTest do
  use ExUnit.Case, async: false

  alias AshA2A.L09.Agent, as: Probe
  alias AshA2A.Protocol.Message

  setup do
    Process.register(self(), :l09_test)
    name = :"l09_agent_#{System.unique_integer([:positive])}"
    {:ok, agent} = Probe.start_link(name: name)
    Process.unlink(agent)

    on_exit(fn ->
      if Process.alive?(agent), do: GenServer.stop(agent)
    end)

    %{agent: agent}
  end

  # The agent's worker supervisor: the linked process that lists `worker`
  # among its Task.Supervisor children.
  defp supervisor_of(agent, worker) do
    {:links, links} = Process.info(agent, :links)

    Enum.find(links, fn pid ->
      is_pid(pid) and pid != self() and Process.alive?(pid) and
        worker in safe_children(pid)
    end)
  end

  defp safe_children(sup) do
    Task.Supervisor.children(sup)
  catch
    :exit, _ -> []
  end

  test "handler worker runs under a Task.Supervisor linked to the agent", %{agent: agent} do
    # admit_first: a crashed un-admitted task has no id to fail (typed
    # internal_error); a pre-admitted one fails to {:ok, %{state: :failed}}.
    caller =
      Task.async(fn -> Probe.call(agent, Message.new_user("block"), admit_first: true) end)

    assert_receive {:worker, worker}, 2_000

    sup = supervisor_of(agent, worker)
    assert is_pid(sup)
    assert worker in Task.Supervisor.children(sup)

    Process.exit(worker, :kill)
    assert {:ok, task} = Task.await(caller, 5_000)
    assert task.status.state == :failed
    assert Process.alive?(agent)
  end

  test "stopping the agent takes its in-flight workers down", %{agent: agent} do
    _caller = Task.async(fn -> catch_exit(Probe.call(agent, Message.new_user("block"))) end)
    assert_receive {:worker, worker}, 2_000

    ref = Process.monitor(worker)
    GenServer.stop(agent)
    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 5_000
  end

  test "terminal tasks beyond :max_tasks are evicted oldest-first", %{agent: agent} do
    previous = Application.get_env(:ash_a2a, :execution)
    Application.put_env(:ash_a2a, :execution, max_tasks: 3)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_a2a, :execution, previous),
        else: Application.delete_env(:ash_a2a, :execution)
    end)

    ids =
      for i <- 1..6 do
        assert {:ok, task} = Probe.call(agent, Message.new_user("quick #{i}"))
        task.id
      end

    tasks = :sys.get_state(agent).tasks
    assert map_size(tasks) == 3
    assert List.last(ids) in Map.keys(tasks)
    refute hd(ids) in Map.keys(tasks)
  end

  test "non-terminal tasks above :max_tasks are never evicted", %{agent: agent} do
    previous = Application.get_env(:ash_a2a, :execution)
    Application.put_env(:ash_a2a, :execution, max_tasks: 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_a2a, :execution, previous),
        else: Application.delete_env(:ash_a2a, :execution)
    end)

    _a =
      Task.async(fn ->
        catch_exit(Probe.call(agent, Message.new_user("block"), admit_first: true))
      end)

    assert_receive {:worker, _w1}, 2_000

    _b =
      Task.async(fn ->
        catch_exit(Probe.call(agent, Message.new_user("block"), admit_first: true))
      end)

    assert_receive {:worker, _w2}, 2_000

    tasks = :sys.get_state(agent).tasks
    assert map_size(tasks) == 2
    refute Enum.any?(Map.values(tasks), &AshA2A.Protocol.Task.terminal?/1)
  end

  test "a dead cached worker supervisor is restarted on the next admission",
       %{agent: agent} do
    caller =
      Task.async(fn ->
        try do
          Probe.call(agent, Message.new_user("block"))
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    assert_receive {:worker, worker}, 2_000
    sup = supervisor_of(agent, worker)
    assert is_pid(sup)

    # :normal stop: the linked agent is not taken down by a normal exit.
    ref = Process.monitor(sup)
    Supervisor.stop(sup, :normal)
    assert_receive {:DOWN, ^ref, :process, ^sup, _}, 5_000
    assert Process.alive?(agent)

    assert {:ok, task} = Probe.call(agent, Message.new_user("after restart"))
    assert task.status.state == :completed

    {:links, links} = Process.info(agent, :links)
    refute sup in links
    _ = caller
  end
end
