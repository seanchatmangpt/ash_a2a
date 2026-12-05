defmodule AshA2A.Errc33ProtocolExitTest do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol

  # Real GenServer agents; Protocol only speaks GenServer.call to the agent.
  defmodule FakeAgent do
    use GenServer

    def start(mode), do: GenServer.start(__MODULE__, mode)

    @impl true
    def init(mode), do: {:ok, mode}

    @impl true
    def handle_call({:message, _m, _o}, _from, :block = s) do
      receive do
        :release -> {:reply, {:error, :released}, s}
      end
    end

    def handle_call({:message, _m, _o}, _from, :shutdown = s), do: {:stop, :shutdown, s}
    def handle_call({:message, _m, _o}, _from, :crash = s), do: {:stop, :boom, s}
  end

  defp wait_down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
  end

  for fun <- [:call, :stream] do
    test "#{fun}: slow agent timeout returns agent_exit" do
      {:ok, pid} = FakeAgent.start(:block)

      assert {:error, {:agent_exit, :timeout}} =
               apply(Protocol, unquote(fun), [pid, "hi", [timeout: 50]])

      send(pid, :release)
    end

    test "#{fun}: killed agent returns agent_exit noproc" do
      {:ok, pid} = FakeAgent.start(:block)
      Process.exit(pid, :kill)
      wait_down(pid)

      assert {:error, {:agent_exit, :noproc}} = apply(Protocol, unquote(fun), [pid, "hi", []])
    end

    test "#{fun}: agent shutting down mid-call returns agent_exit" do
      {:ok, pid} = FakeAgent.start(:shutdown)

      assert {:error, {:agent_exit, :shutdown}} =
               apply(Protocol, unquote(fun), [pid, "hi", []])
    end

    test "#{fun}: handler crash exit still propagates" do
      {:ok, pid} = FakeAgent.start(:crash)

      assert {:boom, {GenServer, :call, _}} =
               catch_exit(apply(Protocol, unquote(fun), [pid, "hi", []]))
    end
  end
end
