# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc34CallExitTest do
  @moduledoc """
  ERRC-34: `GenServer.call` exits (agent/store gone) become typed refusals
  instead of crashing the caller. Real processes, stopped before the call; no
  mocks, no sleeps.
  """
  use ExUnit.Case, async: true
  import Plug.Test

  alias AshA2A.A2ATransport.{Ownership, PushConfigStore}

  defp dead_store do
    name = :"errc34_store_#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(%{
        id: name,
        start: {PushConfigStore, :start_link, [[name: name]]},
        restart: :temporary
      })

    ref = Process.monitor(pid)
    GenServer.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    name
  end

  defp dead_pid do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    pid
  end

  test "PushConfigStore.put on a dead store is a typed refusal" do
    assert {:error, :store_unavailable, _detail} =
             PushConfigStore.put(dead_store(), %{id: "c", task_id: "t", url: "http://x"})
  end

  test "PushConfigStore.delete and delete_task on a dead store are typed refusals" do
    store = dead_store()
    assert {:error, :store_unavailable} = PushConfigStore.delete(store, "t", "c")
    assert {:error, :store_unavailable} = PushConfigStore.delete_task(store, "t")
  end

  test "PushConfigStore success shapes unchanged on a live store" do
    name = :"errc34_live_#{System.unique_integer([:positive])}"
    start_supervised!(%{id: name, start: {PushConfigStore, :start_link, [[name: name]]}})

    assert {:ok, %{id: "c"}} = PushConfigStore.put(name, %{id: "c", task_id: "t", url: "u"})
    assert :ok = PushConfigStore.delete(name, "t", "c")
    assert :error = PushConfigStore.delete(name, "t", "c")
    assert :ok = PushConfigStore.delete_task(name, "t")
  end

  test "refusal code is classified" do
    assert PushConfigStore.__sa2a_refusal_codes__()[:store_unavailable] == :blocked_resource
  end

  test "Ownership.fetch_strict on a dead agent is :unavailable; fetch is :not_found" do
    agent = dead_pid()
    assert {:error, :unavailable} = Ownership.fetch_strict(agent, "t", :anonymous)
    assert {:error, :not_found} = Ownership.fetch(agent, "t", :anonymous)
  end

  defmodule CardThenExitAgent do
    @moduledoc false
    # Real GenServer: answers the card call (so serve/5's fetch_card succeeds),
    # then exits while handling the task lookup, so the caller's
    # GenServer.call exits inside known_task/4.
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(_), do: {:ok, nil}

    @impl true
    def handle_call(:get_agent_card, _from, state),
      do: {:reply, %{"capabilities" => %{"streaming" => true}}, state}

    def handle_call({:ash_a2a_get_task, _principal, _id}, _from, state),
      do: {:stop, :shutdown, state}
  end

  test "Live JSONRPC serve on a dead agent answers JSON-RPC internal error (fetch_card path)" do
    conn =
      AshA2A.Transport.Live.JSONRPC.serve(
        conn(:post, "/"),
        1,
        %{"subscribe" => %{"id" => "t"}},
        dead_pid(),
        %{metadata: %{}, principal: :anonymous}
      )

    assert %{"error" => %{"code" => -32_603}} = Jason.decode!(conn.resp_body)
  end

  # Non-vacuity: this reaches the `catch :exit` in known_task/4 (fetch_card
  # succeeds; the agent exits on the task lookup). Removing that catch makes
  # serve/5 exit with :shutdown (test process crashes) instead of answering
  # -32603; changing it to map to task_not_found turns the code assertion red.
  test "Live JSONRPC known_task: agent exits on task lookup answers -32603 agent unavailable" do
    agent = start_supervised!({CardThenExitAgent, []}, restart: :temporary)
    ref = Process.monitor(agent)

    conn =
      AshA2A.Transport.Live.JSONRPC.serve(
        conn(:post, "/"),
        1,
        %{"subscribe" => %{"id" => "t"}},
        agent,
        %{metadata: %{}, principal: :anonymous}
      )

    assert_receive {:DOWN, ^ref, :process, ^agent, :shutdown}

    assert %{"error" => %{"code" => -32_603} = err} = Jason.decode!(conn.resp_body)

    assert inspect(err["data"]) =~ "agent unavailable"
  end
end
