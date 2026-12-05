defmodule AshA2A.AgentTerminate14Test do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Agent, as: A
  alias AshA2A.Protocol.Agent.State

  defp blocking_stream(test) do
    Stream.map([1], fn x ->
      send(test, {:runner, self()})
      receive do: (:never -> x)
    end)
  end

  test "drainer and its runner exit when the agent is killed with :shutdown" do
    test = self()
    agent = spawn(fn -> receive do: (:stop -> :ok) end)
    drainer = spawn(fn -> A.run_drainer(agent, [], blocking_stream(test)) end)
    dref = Process.monitor(drainer)
    assert_receive {:runner, runner}, 2_000
    rref = Process.monitor(runner)

    Process.exit(agent, :shutdown)

    assert_receive {:DOWN, ^dref, :process, ^drainer, :shutdown}, 2_000
    assert_receive {:DOWN, ^rref, :process, ^runner, _}, 2_000
  end

  test "drainer exits normally when the stream completes" do
    agent = spawn(fn -> receive do: (:stop -> :ok) end)
    drainer = spawn(fn -> A.run_drainer(agent, [], [1, 2, 3]) end)
    dref = Process.monitor(drainer)
    assert_receive {:DOWN, ^dref, :process, ^drainer, :normal}, 2_000
    send(agent, :stop)
  end

  describe "subscriber_admission/5" do
    defp state_with(task_id, pids),
      do: %State{subscribers: %{task_id => Enum.map(pids, &{&1, make_ref()})}}

    test "local pids are always admitted" do
      pid = spawn(fn -> receive do: (:stop -> :ok) end)
      st = state_with("t", [])
      assert :ok = State.subscriber_admission(st, "t", pid, 0, fn _ -> false end)
      send(pid, :stop)
    end

    test "remote pids are refused at the cap, admitted below it" do
      pids = for _ <- 1..3, do: spawn(fn -> receive do: (:stop -> :ok) end)
      [a, b, c] = pids
      st = state_with("t", [a, b])
      remote = fn _ -> true end

      assert :ok = State.subscriber_admission(st, "t", c, 3, remote)
      assert {:error, :too_many_subscribers} = State.subscriber_admission(st, "t", c, 2, remote)
      # an already-registered remote pid is not double counted
      assert :ok = State.subscriber_admission(st, "t", a, 2, remote)
      # other tasks have their own count
      assert :ok = State.subscriber_admission(st, "other", c, 2, remote)
      Enum.each(pids, &send(&1, :stop))
    end

    test "default cap is 64 and a local pid is not remote" do
      assert State.max_remote_subscribers() == 64
      refute State.remote_pid?(self())
    end
  end
end
