# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc38ProtocolPlugGuardsTest.Agent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "errc38", description: "streams and exits from the stream fn"

  @impl AshA2A.Protocol.Agent
  def handle_message(message, _context) do
    case AshA2A.Protocol.Message.text(message) do
      "exit" ->
        enum =
          Stream.map(1..4, fn i ->
            if i == 2, do: exit(:user_fn_boom)
            AshA2A.Protocol.Part.Text.new("chunk-#{i}")
          end)

        {:stream, enum}

      _ ->
        {:reply, AshA2A.Protocol.Part.Text.new("hi")}
    end
  end
end

defmodule AshA2A.Errc38ProtocolPlugGuardsTest.Scripted do
  @moduledoc false
  # A real GenServer speaking the plug's agent call protocol with scripted replies.
  use GenServer

  def start(task), do: GenServer.start(__MODULE__, task)

  @impl true
  def init(task), do: {:ok, task}

  @impl true
  def handle_call({:get_task, _id}, _from, task), do: {:reply, {:ok, task}, task}
  def handle_call({:get_push_config, _, _}, _from, t), do: {:reply, {:error, :weird_reason}, t}

  def handle_call({:list_tasks, _}, _from, t),
    do: {:reply, {:ok, %{tasks: [t], total_size: 1, page_size: 50, next_page_token: nil}}, t}

  def handle_call({:cancel, _id}, _from, t) do
    # Never replies within the plug's call timeout: the real GenServer.call
    # timeout fires while the outcome is genuinely unknown.
    receive do
      :release -> {:reply, :ok, t}
    end
  end
end

defmodule AshA2A.Errc38ProtocolPlugGuardsTest do
  @moduledoc """
  ERRC-38: Protocol.Plug guards. Dead agent on the card route is a typed 503;
  plain push-config error reasons are typed; an authorizer crash fails the
  whole task list instead of silently filtering; a cancel call timeout is the
  distinct outcome-unknown error; a user stream fn exit is -32603, not
  UNAVAILABLE. Real plugs, real processes.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AshA2A.Errc38ProtocolPlugGuardsTest.{Agent, Scripted}

  defp plug_opts(agent, extra) do
    AshA2A.Protocol.Plug.init(
      Keyword.merge(
        [
          agent: agent,
          base_url: "http://localhost/a2a",
          allow_anonymous: true,
          authorize_task: :allow_all,
          agent_card_opts: [capabilities: %{streaming: true, push_notifications: true}]
        ],
        extra
      )
    )
  end

  defp rpc(agent, method, params, extra \\ []) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "method" => method, "params" => params})

    conn(:post, "/", body)
    |> put_req_header("content-type", "application/json")
    |> AshA2A.Protocol.Plug.call(plug_opts(agent, extra))
  end

  defp dead_pid do
    {:ok, pid} = Scripted.start(AshA2A.Protocol.Task.new())
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
    pid
  end

  test "agent card with a dead agent answers 503 typed -32000 UNAVAILABLE" do
    conn =
      conn(:get, "/.well-known/agent-card.json")
      |> AshA2A.Protocol.Plug.call(plug_opts(dead_pid(), []))

    assert conn.status == 503
    assert %{"error" => %{"code" => -32_000}} = Jason.decode!(conn.resp_body)
    assert conn.resp_body =~ "UNAVAILABLE"
  end

  test "get push config with a plain error reason is typed -32603, not a 500" do
    task = AshA2A.Protocol.Task.new()
    {:ok, agent} = Scripted.start(task)

    conn =
      rpc(agent, "tasks/pushNotificationConfig/get", %{"taskId" => task.id, "id" => "cfg"})

    assert conn.status == 200
    assert %{"id" => 7, "error" => %{"code" => -32_603}} = Jason.decode!(conn.resp_body)
    refute conn.resp_body =~ "weird_reason"
  end

  test "an authorizer that exits fails the whole list with -32603, never an empty list" do
    task = AshA2A.Protocol.Task.new()
    {:ok, agent} = Scripted.start(task)

    handler = "errc38-authorizer-exit-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler,
      [:ash_a2a, :protocol, :plug, :authorizer_exit],
      fn _event, _m, meta, _ -> send(test_pid, {:authorizer_exit, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    conn =
      rpc(agent, "tasks/list", %{}, authorize_task: fn _op, _task, _ctx -> exit(:authz_down) end)

    assert %{"id" => 7, "error" => %{"code" => -32_603}} = Jason.decode!(conn.resp_body)
    refute conn.resp_body =~ "authz_down"
    assert_receive {:authorizer_exit, %{operation: :list}}, 1_000
  end

  test "an authorizer returning its own -32603 error filters the task, no exit telemetry" do
    task = AshA2A.Protocol.Task.new()
    {:ok, agent} = Scripted.start(task)

    handler = "errc38-authorizer-returned-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler,
      [:ash_a2a, :protocol, :plug, :authorizer_exit],
      fn _event, _m, meta, _ -> send(test_pid, {:authorizer_exit, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    returned = %AshA2A.Protocol.JSONRPC.Error{code: -32_603, message: "own internal error"}

    conn =
      rpc(agent, "tasks/list", %{}, authorize_task: fn _op, _task, _ctx -> {:error, returned} end)

    assert %{"id" => 7, "result" => %{"tasks" => []}} = Jason.decode!(conn.resp_body)
    refute_received {:authorizer_exit, _}
  end

  test "an authorizer that denies still filters to an empty list" do
    task = AshA2A.Protocol.Task.new()
    {:ok, agent} = Scripted.start(task)

    conn = rpc(agent, "tasks/list", %{}, authorize_task: fn _op, _task, _ctx -> :deny end)

    assert %{"id" => 7, "result" => %{"tasks" => []}} = Jason.decode!(conn.resp_body)
  end

  @tag timeout: 20_000
  test "cancel call timeout answers outcome-unknown, distinct from UNAVAILABLE" do
    task = AshA2A.Protocol.Task.new()
    {:ok, agent} = Scripted.start(task)

    conn = rpc(agent, "tasks/cancel", %{"id" => task.id})

    assert %{"id" => 7, "error" => %{"code" => -32_000}} = Jason.decode!(conn.resp_body)
    assert conn.resp_body =~ "outcome unknown, verify before retry"
    send(agent, :release)
  end

  test "cancel against a dead agent stays UNAVAILABLE" do
    task = AshA2A.Protocol.Task.new()
    {:ok, live} = Scripted.start(task)
    # fetch_task goes to the same agent, so a dead agent fails at the lookup.
    Process.exit(live, :kill)
    ref = Process.monitor(live)
    assert_receive {:DOWN, ^ref, :process, ^live, _}, 2_000

    conn = rpc(live, "tasks/cancel", %{"id" => task.id})

    assert conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "outcome unknown"
  end

  test "an exit from a user stream fn is -32603 with a ref, not UNAVAILABLE" do
    name = :"errc38_agent_#{System.unique_integer([:positive])}"
    start_supervised!({Agent, name: name}, restart: :temporary)

    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("exit"))

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 5,
        "method" => "message/stream",
        "params" => %{"message" => encoded}
      })

    conn =
      conn(:post, "/", body)
      |> put_req_header("content-type", "application/json")
      |> AshA2A.Protocol.Plug.call(plug_opts(name, []))

    assert conn.state == :chunked

    last =
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> List.last()
      |> String.replace_prefix("data: ", "")
      |> Jason.decode!()

    assert %{"id" => 5, "error" => %{"code" => -32_603}} = last
    refute conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "user_fn_boom"
  end
end
