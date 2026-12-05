# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc38A2ATransportExitTest.Agent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "errc38", description: "killed before the call"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context), do: {:reply, AshA2A.Protocol.Part.Text.new("hi")}
end

defmodule AshA2A.Errc38A2ATransportExitTest.RaisingStreamAgent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "errc38_raise", description: "stream raises"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context) do
    {:stream, Stream.map(1..3, fn _ -> raise "SECRET-LEAK-errc38 /internal/path" end)}
  end
end

defmodule AshA2A.Errc38A2ATransportExitTest.NoClauseAgent do
  @moduledoc false
  # Hand-written live process whose handle_call has no clause for the
  # owner-scoped list message: the call exits with a FunctionClauseError.
  use GenServer

  def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)

  @impl GenServer
  def init(:ok), do: {:ok, :state}

  @impl GenServer
  def handle_call(:ping, _from, state), do: {:reply, :pong, state}
end

defmodule AshA2A.Errc38A2ATransportExitTest.HelperClauseAgent do
  @moduledoc false
  # handle_call DOES match the owner-scoped list message, but a helper it
  # calls raises FunctionClauseError internally: an agent bug, not unsupported.
  use GenServer

  def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)

  @impl GenServer
  def init(:ok), do: {:ok, :state}

  @impl GenServer
  def handle_call({:ash_a2a_list_tasks, principal, params}, _from, state),
    do: {:reply, helper(principal, params), state}

  defp helper(:never_matches, _params), do: {:ok, %{tasks: []}}
end

defmodule AshA2A.Errc38A2ATransportExitTest do
  @moduledoc """
  ERRC-38: the owner-scoped A2A transport (`AshA2A.A2ATransport.Plug`) answers a
  dead agent with the typed -32000 UNAVAILABLE on `tasks/list`, `tasks/get`
  and `tasks/resubscribe` (never -32004 / -32603), keeps the typed
  unsupported-operation answer for a bare agent that lacks the owner-scoped
  list clause, and never writes a stream exit/raise reason onto the wire.
  Real plug, real agent processes, Plug.Test conns.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AshA2A.Errc38A2ATransportExitTest.{Agent, RaisingStreamAgent}
  alias AshA2A.A2ATransport.Plug, as: TransportPlug

  defp dead_agent do
    name = :"errc38_agent_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Agent, name: name}, restart: :temporary, id: name)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    name
  end

  defp transport_opts(agent) do
    uniq = System.unique_integer([:positive])
    transport = :"errc38_transport_#{uniq}"
    start_supervised!({AshA2A.A2ATransport, name: transport}, id: transport)

    TransportPlug.init(
      agent: agent,
      base_url: "http://localhost/a2a",
      allow_anonymous: true,
      authorize_task: :allow_all,
      transport: transport
    )
  end

  defp rpc(opts, method, params) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 5, "method" => method, "params" => params})

    conn(:post, "/", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("a2a-version", "1.0")
    |> TransportPlug.call(opts)
  end

  defp assert_unavailable(conn) do
    assert conn.status == 200
    assert %{"id" => 5, "error" => %{"code" => -32_000}} = Jason.decode!(conn.resp_body)
    assert conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "-32004"
    refute conn.resp_body =~ "-32603"
    refute conn.resp_body =~ "noproc"
    refute conn.resp_body =~ "agent unavailable"
  end

  test "tasks/list to a killed agent answers typed -32000 UNAVAILABLE, not unsupported" do
    opts = transport_opts(dead_agent())
    assert_unavailable(rpc(opts, "tasks/list", %{}))
  end

  test "tasks/list to a live bare agent answers its real (empty) list result" do
    name = :"errc38_live_#{System.unique_integer([:positive])}"
    start_supervised!({Agent, name: name})
    conn = rpc(transport_opts(name), "tasks/list", %{})

    assert %{"id" => 5, "result" => %{"tasks" => [], "totalSize" => 0}} =
             Jason.decode!(conn.resp_body)

    refute conn.resp_body =~ "UNAVAILABLE"
  end

  test "tasks/list to a live agent whose handler has no matching clause answers -32004" do
    name = :"errc38_noclause_#{System.unique_integer([:positive])}"
    start_supervised!({AshA2A.Errc38A2ATransportExitTest.NoClauseAgent, name})
    conn = rpc(transport_opts(name), "tasks/list", %{})

    assert %{"id" => 5, "error" => %{"code" => -32_004}} = Jason.decode!(conn.resp_body)
    refute conn.resp_body =~ "UNAVAILABLE"
  end

  test "a FunctionClauseError from a helper inside a matching handle_call is -32000, not -32004" do
    name = :"errc38_helper_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: name,
      start: {AshA2A.Errc38A2ATransportExitTest.HelperClauseAgent, :start_link, [name]},
      restart: :temporary
    })

    assert_unavailable(rpc(transport_opts(name), "tasks/list", %{}))
  end

  test "tasks/get ownership lookup on a killed agent answers typed -32000 UNAVAILABLE" do
    opts = transport_opts(dead_agent())
    assert_unavailable(rpc(opts, "tasks/get", %{"id" => "t-1"}))
  end

  test "tasks/resubscribe lookup on a killed agent answers typed -32000 UNAVAILABLE" do
    opts = transport_opts(dead_agent())
    assert_unavailable(rpc(opts, "tasks/resubscribe", %{"id" => "t-1"}))
  end

  test "a raising stream never puts its exception text on the wire" do
    name = :"errc38_raise_#{System.unique_integer([:positive])}"
    start_supervised!({RaisingStreamAgent, name: name})
    opts = transport_opts(name)

    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("go"))
    conn = rpc(opts, "message/stream", %{"message" => encoded})

    refute conn.resp_body =~ "SECRET-LEAK"
    refute conn.resp_body =~ "/internal/path"
    refute conn.resp_body =~ "stream exit"
    refute conn.resp_body =~ "stream raised"
  end
end
