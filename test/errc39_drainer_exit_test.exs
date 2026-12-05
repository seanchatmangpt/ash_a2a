defmodule AshA2A.Errc39DrainerExitTest do
  # async: false: flips a global application env for the call timeout.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshA2A.Protocol.Agent.Runtime
  alias AshA2A.Transport.Runtime, as: Transport

  defmodule FakeAgent do
    @moduledoc false
    use GenServer

    def start(test, mode), do: GenServer.start(__MODULE__, {test, mode})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:stream_chunk, _, _, _, _}, _from, {test, :busy} = state) do
      send(test, {:agent_busy, self()})

      receive do
        :release -> :ok
      end

      {:reply, {:ok, 1}, state}
    end

    def handle_call({:stream_chunk, _, _, _, _}, _from, state), do: {:reply, {:ok, 1}, state}

    @impl true
    def handle_cast({:stream_done, task_id, _art, parts, outcome}, {test, _} = state) do
      send(test, {:stream_done, task_id, parts, outcome})
      {:noreply, state}
    end
  end

  setup do
    previous = Application.get_env(:ash_a2a, :stream_chunk_call_timeout_ms)
    Application.put_env(:ash_a2a, :stream_chunk_call_timeout_ms, 100)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_a2a, :stream_chunk_call_timeout_ms, previous),
        else: Application.delete_env(:ash_a2a, :stream_chunk_call_timeout_ms)
    end)
  end

  test "drainer with a dead agent logs and ends cleanly" do
    {:ok, agent} = FakeAgent.start(self(), :ok)
    ref = Process.monitor(agent)
    GenServer.stop(agent)
    assert_receive {:DOWN, ^ref, :process, ^agent, _}, 1_000

    stream = Runtime.wrap_stream([:a, :b, :c], agent, "t-dead", "art-1")

    log =
      capture_log(fn ->
        task = Task.async(fn -> Transport.run_drainer(stream) end)
        assert Task.await(task, 5_000) == :ok
      end)

    assert log =~ "drainer ended by exit"
    assert log =~ "kind=agent_noproc"
  end

  test "drainer with a busy agent times out and the task folds failed, not stuck" do
    {:ok, agent} = FakeAgent.start(self(), :busy)
    stream = Runtime.wrap_stream([:a, :b], agent, "t-busy", "art-2")

    log =
      capture_log(fn ->
        task = Task.async(fn -> Transport.run_drainer(stream) end)
        assert_receive {:agent_busy, ^agent}, 5_000
        assert Task.await(task, 5_000) == :ok
      end)

    assert log =~ "kind=call_timeout"

    # Release the blocked agent; it then processes the queued stream_done cast
    # that the stream's after-fun sent on the way out.
    send(agent, :release)
    assert_receive {:stream_done, "t-busy", _parts, outcome}, 5_000
    refute outcome == :complete
    GenServer.stop(agent)
  end

  test "a healthy agent drains to :complete" do
    {:ok, agent} = FakeAgent.start(self(), :ok)
    stream = Runtime.wrap_stream([:a, :b], agent, "t-ok", "art-3")
    assert Transport.run_drainer(stream) == :ok
    assert_receive {:stream_done, "t-ok", [:a, :b], :complete}, 5_000
    GenServer.stop(agent)
  end
end
