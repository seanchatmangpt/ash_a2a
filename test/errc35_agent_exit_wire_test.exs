# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc35AgentExitWireTest.Agent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "errc35", description: "killed before the call"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context), do: {:reply, AshA2A.Protocol.Part.Text.new("hi")}
end

defmodule AshA2A.Errc35AgentExitWireTest do
  @moduledoc """
  ERRC-35: `Protocol.call` returns `{:error, {:agent_exit, reason}}` for a dead
  agent; the transport must answer the typed JSON-RPC -32000 UNAVAILABLE and
  leak no exit reason. Real plug, real agent process killed before the call.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AshA2A.Errc35AgentExitWireTest.Agent
  alias AshA2A.Transport.Plug, as: Transport

  defp dead_agent do
    name = :"errc35_agent_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Agent, name: name}, restart: :temporary)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    name
  end

  test "SSE stream_error maps a killed agent's exit to typed -32000 UNAVAILABLE" do
    agent = dead_agent()

    result =
      try do
        AshA2A.Protocol.call(agent, AshA2A.Protocol.Message.new_user("go"), [])
      catch
        :exit, reason -> {:error, {:agent_exit, reason}}
      end

    assert {:error, {:agent_exit, _}} = result

    for input <- [result, {:exit, :noproc}] do
      error = AshA2A.A2ATransport.SSE.stream_error(input)
      assert error.code == -32_000
      wire = inspect(error)
      assert wire =~ "agent_unavailable"
      refute wire =~ "stream_start_failed"
      refute wire =~ "noproc"
    end
  end

  test "message/send to a killed agent answers typed -32000 UNAVAILABLE, no reason text" do
    agent = dead_agent()
    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("go"))

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 7,
        "method" => "message/send",
        "params" => %{"message" => encoded}
      })

    plug_opts =
      Transport.init(agent: agent, base_url: "http://localhost/a2a", allow_anonymous: true)

    conn =
      conn(:post, "/", body)
      |> put_req_header("content-type", "application/json")
      |> Transport.call(plug_opts)

    assert %{"id" => 7, "error" => %{"code" => -32_000}} = Jason.decode!(conn.resp_body)
    assert conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "-32603"
    refute conn.resp_body =~ "noproc"
    refute conn.resp_body =~ "agent_exit"
  end

  # -- non-lifecycle exits on every Protocol.Plug / HTTPJSON route -------------
  #
  # A killed agent makes every GenServer.call exit `:noproc`. Each route must
  # answer the typed -32000 UNAVAILABLE refusal (HTTP 503 on REST), never an
  # opaque -32603, a 404, or a 200.

  defp message_json do
    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("go"))
    encoded
  end

  defp rpc(agent, method, params, authorize \\ :allow_all) do
    plug_opts =
      AshA2A.Protocol.Plug.init(
        agent: agent,
        base_url: "http://localhost/a2a",
        allow_anonymous: true,
        authorize_task: authorize,
        agent_card_opts: [capabilities: %{streaming: true}]
      )

    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 9, "method" => method, "params" => params})

    conn(:post, "/", body)
    |> put_req_header("content-type", "application/json")
    |> AshA2A.Protocol.Plug.call(plug_opts)
  end

  defp assert_rpc_unavailable(conn) do
    assert conn.status == 200
    assert %{"id" => 9, "error" => %{"code" => -32_000}} = Jason.decode!(conn.resp_body)
    assert conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "-32603"
    refute conn.resp_body =~ "Internal error"
    refute conn.resp_body =~ "noproc"
    refute conn.resp_body =~ "agent_exit"
  end

  for {method, params} <- [
        {"message/send", :message},
        {"tasks/get", %{"id" => "t-1"}},
        {"tasks/cancel", %{"id" => "t-1"}},
        {"tasks/resubscribe", %{"id" => "t-1"}}
      ] do
    test "Protocol.Plug #{method} to a killed agent answers typed -32000 UNAVAILABLE" do
      agent = dead_agent()

      params =
        case unquote(Macro.escape(params)) do
          :message -> %{"message" => message_json()}
          other -> other
        end

      assert_rpc_unavailable(rpc(agent, unquote(method), params))
    end
  end

  test "Protocol.Plug tasks/list to a killed agent answers typed -32000 UNAVAILABLE" do
    assert_rpc_unavailable(rpc(dead_agent(), "tasks/list", %{}))
  end

  for method <- [
        "tasks/pushNotificationConfig/set",
        "tasks/pushNotificationConfig/get",
        "tasks/pushNotificationConfig/list",
        "tasks/pushNotificationConfig/delete"
      ] do
    test "Protocol.Plug #{method} to a killed agent answers typed -32000 UNAVAILABLE" do
      params = %{
        "id" => "t-1",
        "taskId" => "t-1",
        "pushNotificationConfigId" => "c-1",
        "config" => %{"url" => "https://example.test/hook"},
        "pushNotificationConfig" => %{"url" => "https://example.test/hook"}
      }

      conn =
        push_rpc(dead_agent(), unquote(method), params, :allow_all)

      assert_rpc_unavailable(conn)
    end
  end

  test "an authorizer callback that exits is internal error -32603, not agent_unavailable" do
    name = :"errc35_live_#{System.unique_integer([:positive])}"
    start_supervised!({Agent, name: name})

    authorizer = fn _op, _task, _ctx -> exit(:authorizer_boom) end

    {:ok, task} =
      AshA2A.Protocol.call(name, AshA2A.Protocol.Message.new_user("go"), return_immediately: true)
      |> case do
        {:ok, %AshA2A.Protocol.Task{} = t} -> {:ok, t}
        other -> flunk("expected a task, got #{inspect(other)}")
      end

    conn = rpc(name, "tasks/get", %{"id" => task.id}, authorizer)

    assert %{"id" => 9, "error" => %{"code" => -32_603}} = Jason.decode!(conn.resp_body)
    refute conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "agent_unavailable"
    refute conn.resp_body =~ "authorizer_boom"
  end

  defp push_rpc(agent, method, params, authorize) do
    plug_opts =
      AshA2A.Protocol.Plug.init(
        agent: agent,
        base_url: "http://localhost/a2a",
        allow_anonymous: true,
        authorize_task: authorize,
        agent_card_opts: [capabilities: %{streaming: true, push_notifications: true}]
      )

    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 9, "method" => method, "params" => params})

    conn(:post, "/", body)
    |> put_req_header("content-type", "application/json")
    |> AshA2A.Protocol.Plug.call(plug_opts)
  end

  defp rest(agent, method, path, body) do
    plug_opts =
      AshA2A.Transport.HTTPJSON.init(
        agent: agent,
        base_url: "http://localhost/rest",
        allow_anonymous: true
      )

    conn(method, path, body)
    |> put_req_header("content-type", "application/json")
    |> AshA2A.Transport.HTTPJSON.call(plug_opts)
  end

  for {label, method, path, body?} <- [
        {"message:send", :post, "/message:send", true},
        {"message:stream", :post, "/message:stream", true},
        {"tasks get", :get, "/tasks/t-1", false},
        {"tasks cancel", :post, "/tasks/t-1:cancel", false},
        {"tasks subscribe", :get, "/tasks/t-1:subscribe", false},
        {"tasks list", :get, "/tasks", false}
      ] do
    test "HTTPJSON #{label} to a killed agent answers 503 UNAVAILABLE, not opaque 500" do
      agent = dead_agent()

      body =
        if unquote(body?), do: Jason.encode!(%{"message" => message_json()}), else: ""

      conn = rest(agent, unquote(method), unquote(path), body)

      assert conn.status == 503

      assert %{"error" => %{"code" => 503, "status" => "UNAVAILABLE"}} =
               Jason.decode!(conn.resp_body)

      refute conn.resp_body =~ "-32603"
      refute conn.resp_body =~ "Internal error"
      refute conn.resp_body =~ "noproc"
      refute conn.resp_body =~ "agent_exit"
    end
  end
end
