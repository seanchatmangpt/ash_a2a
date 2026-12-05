# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc36StreamExitTest.Agent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "errc36", description: "killed before the call"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context), do: {:reply, AshA2A.Protocol.Part.Text.new("hi")}
end

defmodule AshA2A.Errc36StreamExitTest do
  @moduledoc """
  ERRC-36: `Protocol.Plug` message/stream (via `Protocol.Plug.SSE`) and
  `Transport.Plug` message/send + message/stream answer the same typed -32000
  UNAVAILABLE as `Protocol.Plug` / `HTTPJSON` when the agent is dead, with no
  exit reason on the wire. Real plugs, real agent process killed first.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AshA2A.Errc36StreamExitTest.Agent

  defp dead_agent do
    name = :"errc36_agent_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Agent, name: name}, restart: :temporary)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    name
  end

  defp body(method) do
    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("go"))

    Jason.encode!(%{
      "jsonrpc" => "2.0",
      "id" => 11,
      "method" => method,
      "params" => %{"message" => encoded}
    })
  end

  defp post(plug, plug_opts, method) do
    conn(:post, "/", body(method))
    |> put_req_header("content-type", "application/json")
    |> plug.call(plug_opts)
  end

  defp assert_typed_unavailable(conn) do
    assert %{"id" => 11, "error" => %{"code" => -32_000}} = Jason.decode!(conn.resp_body)
    assert conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "-32603"
    refute conn.resp_body =~ "Internal error"
    refute conn.resp_body =~ "noproc"
    refute conn.resp_body =~ "agent_exit"
  end

  test "Protocol.Plug message/stream to a killed agent answers typed -32000 UNAVAILABLE" do
    opts =
      AshA2A.Protocol.Plug.init(
        agent: dead_agent(),
        base_url: "http://localhost/a2a",
        allow_anonymous: true,
        authorize_task: :allow_all,
        agent_card_opts: [capabilities: %{streaming: true}]
      )

    conn = post(AshA2A.Protocol.Plug, opts, "message/stream")

    assert conn.status == 200
    assert {"content-type", ct} = List.keyfind(conn.resp_headers, "content-type", 0)
    refute ct =~ "event-stream"
    assert_typed_unavailable(conn)
  end

  for method <- ["message/send", "message/stream"] do
    test "Transport.Plug #{method} to a killed agent answers typed -32000 UNAVAILABLE" do
      opts =
        AshA2A.Transport.Plug.init(
          agent: dead_agent(),
          base_url: "http://localhost/a2a",
          allow_anonymous: true
        )

      assert_typed_unavailable(post(AshA2A.Transport.Plug, opts, unquote(method)))
    end
  end
end
