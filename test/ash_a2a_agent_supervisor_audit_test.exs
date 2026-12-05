defmodule AshA2A.AgentSupervisorAuditTest do
  # Audit of lib/ash_a2a/protocol/agent/ (no supervisor.ex exists there; the
  # lowest-named non-state file is runtime.ex). The directory starts no
  # supervised children; the process-facing surface is `Runtime.wrap_stream/4`,
  # which talks to an agent GenServer. Real processes, bounded receives only.
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Agent.Runtime

  defmodule Collector do
    @moduledoc false
    use GenServer

    @spec start_link(pid()) :: GenServer.on_start()
    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    def init(owner), do: {:ok, %{owner: owner, gen: 0}}

    @impl true
    def handle_call({:stream_chunk, task_id, art, part, last?}, _from, s) do
      gen = s.gen + 1
      send(s.owner, {:chunk, task_id, art, part, last?, gen})
      {:reply, {:ok, gen}, %{s | gen: gen}}
    end

    @impl true
    def handle_cast({:stream_done, task_id, art, parts, outcome}, s) do
      send(s.owner, {:done, task_id, art, parts, outcome})
      {:noreply, s}
    end
  end

  defmodule Canceller do
    @moduledoc false
    @spec handle_cancel(map()) :: :ok
    def handle_cancel(_ctx), do: :ok
  end

  @deadline 2_000

  test "run_cancel delegates to the agent module" do
    assert :ok = Runtime.run_cancel(Canceller, %{task_id: "t"})
  end

  test "wrap_stream stores each chunk once, marks only the last, then reports :complete" do
    {:ok, server} = Collector.start_link(self())

    assert [1, 2, 3] = Runtime.wrap_stream([1, 2, 3], server, "t1", "art1") |> Enum.to_list()

    assert_receive {:chunk, "t1", "art1", 1, false, 1}, @deadline
    assert_receive {:chunk, "t1", "art1", 2, false, 2}, @deadline
    assert_receive {:chunk, "t1", "art1", 3, true, 3}, @deadline
    assert_receive {:done, "t1", "art1", [1, 2, 3], :complete}, @deadline
    refute_receive {:chunk, _, _, _, _, _}, 0
  end

  test "a raising stream reports :incomplete instead of completed" do
    {:ok, server} = Collector.start_link(self())

    stream =
      Stream.map(1..3, fn
        2 -> raise "boom"
        x -> x
      end)

    assert_raise RuntimeError, "boom", fn ->
      Runtime.wrap_stream(stream, server, "t2", "art2") |> Enum.to_list()
    end

    assert_receive {:done, "t2", "art2", [1], :incomplete}, @deadline
  end

  test "a dead agent server propagates exit to the consumer; self() stream has nil chunk generation" do
    {:ok, server} = Collector.start_link(self())
    ref = Process.monitor(server)
    GenServer.stop(server)
    assert_receive {:DOWN, ^ref, :process, ^server, _}, @deadline

    assert {:noproc, _} =
             catch_exit(Runtime.wrap_stream([:a, :b], server, "t3", "art3") |> Enum.to_list())

    assert [:a, :b] = Runtime.wrap_stream([:a, :b], self(), "t3_self", "art3") |> Enum.to_list()
    assert Runtime.chunk_generation("t3_self") == nil
    assert Runtime.chunk_last?("t3_self") == true
  end
end
