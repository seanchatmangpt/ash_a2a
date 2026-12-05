defmodule AshA2A.Errc33LiveSessionExitTest do
  use ExUnit.Case, async: true

  alias AshA2A.Transport.Live.Session

  defmodule BusyAgent do
    @moduledoc false
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def init(_), do: {:ok, nil}
    # Never replies: models an agent too busy to answer within the deadline.
    def handle_call(_request, _from, state), do: {:noreply, state}
  end

  test "get_task against a busy agent returns typed :agent_unavailable" do
    {:ok, agent} = BusyAgent.start_link(nil)

    assert {:error, :agent_unavailable} =
             Session.run_send(agent, nil, [], "t-1", timeout: 50)

    assert Process.alive?(agent)
  end

  test "get_task against a dead agent returns typed :agent_unavailable" do
    {:ok, agent} = BusyAgent.start_link(nil)
    ref = Process.monitor(agent)
    Process.unlink(agent)
    Process.exit(agent, :kill)
    assert_receive {:DOWN, ^ref, :process, ^agent, _}, 1_000

    assert {:error, :agent_unavailable} =
             Session.run_send(agent, nil, [], "t-1", timeout: 50)
  end

  test "error_code maps :agent_unavailable to UNAVAILABLE" do
    assert {"UNAVAILABLE", _} = Session.error_code(:agent_unavailable)
  end
end
