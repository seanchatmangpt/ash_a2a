defmodule AshA2AAgentSubs13Test do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Agent, as: ProtoAgent
  alias AshA2A.Protocol.Agent.State

  test "queue_len on a local pid returns the length and never raises" do
    assert {:message_queue_len, n} = ProtoAgent.queue_len(self())
    assert is_integer(n) and n >= 0
  end

  test "queue_len on a dead local pid is :unknown" do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
    assert ProtoAgent.queue_len(pid) == :unknown
  end

  test "add_subscriber de-duplicates the same pid per task" do
    sub =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(sub, :kill) end)

    state = %State{}
    s1 = State.add_subscriber(state, "t1", sub)
    s2 = State.add_subscriber(s1, "t1", sub)
    assert State.subscriber_entries(s2, "t1") == State.subscriber_entries(s1, "t1")
    assert length(State.subscriber_entries(s2, "t1")) == 1

    # Exactly one monitor of the subscriber from this process.
    {:monitors, mons} = Process.info(self(), :monitors)
    assert Enum.count(mons, fn {:process, p} -> p == sub end) == 1
  end

  test "notify_subscribers delivers one event per update for a double subscriber" do
    state =
      %State{}
      |> State.add_subscriber("t1", self())
      |> State.add_subscriber("t1", self())

    task = AshA2A.Protocol.Task.new(id: "t1", context_id: "ctx")
    _ = ProtoAgent.notify_subscribers(state, task)

    assert_receive {:a2a_task_event, "t1", _}, 1_000
    refute_receive {:a2a_task_event, "t1", _}, 0
  end
end
