# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc37ExtensionMidstreamExitTest.Extension do
  @moduledoc false
  @behaviour AshA2A.Protocol.Extension
  @uri "https://example.test/ext/exits"

  @impl true
  def declaration(_state), do: %AshA2A.Protocol.AgentExtension{uri: @uri, description: "exits"}

  @impl true
  def uri, do: @uri

  @impl true
  def handle_request(_message, _params, _activation), do: exit(:extension_boom)
end

defmodule AshA2A.Errc37ExtensionMidstreamExitTest.Agent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "errc37", description: "streams, may be killed mid-stream"

  @impl AshA2A.Protocol.Agent
  def handle_message(message, _context) do
    case AshA2A.Protocol.Message.text(message) do
      "stream" ->
        name = :persistent_term.get({__MODULE__, :name})

        enum =
          Stream.map(1..4, fn i ->
            if i == 2, do: Process.exit(Process.whereis(name), :kill)
            AshA2A.Protocol.Part.Text.new("chunk-#{i}")
          end)

        {:stream, enum}

      "exit" ->
        # The enumerable is consumed by the plug process (Runtime.wrap_stream),
        # so an exit raised while taking chunk 2 happens inside the plug's
        # stream_and_finalize, after the SSE headers are sent.
        enum =
          Stream.map(1..4, fn i ->
            if i == 2, do: exit(:agent_gone)
            AshA2A.Protocol.Part.Text.new("chunk-#{i}")
          end)

        {:stream, enum}

      "exit_noproc" ->
        enum =
          Stream.map(1..4, fn i ->
            if i == 2, do: exit(:noproc)
            AshA2A.Protocol.Part.Text.new("chunk-#{i}")
          end)

        {:stream, enum}

      _ ->
        {:reply, AshA2A.Protocol.Part.Text.new("hi")}
    end
  end
end

defmodule AshA2A.Errc37ExtensionMidstreamExitTest do
  @moduledoc """
  ERRC-37: an exit from an Extension callback inside `Protocol.Plug`
  `message/send` answers the opaque -32603 (ref, no reason), not an unhandled
  exit; an agent killed after the SSE headers are sent ends the stream with a
  typed -32000 UNAVAILABLE event and a completed conn. Real plugs, real agents.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AshA2A.Errc37ExtensionMidstreamExitTest.{Agent, Extension}

  @ext_uri "https://example.test/ext/exits"

  defp start_agent do
    name = :"errc37_agent_#{System.unique_integer([:positive])}"
    start_supervised!({Agent, name: name}, restart: :temporary)
    :persistent_term.put({Agent, :name}, name)
    on_exit(fn -> :persistent_term.erase({Agent, :name}) end)
    name
  end

  defp post(agent, method, text, extra_opts, headers) do
    opts =
      AshA2A.Protocol.Plug.init(
        [
          agent: agent,
          base_url: "http://localhost/a2a",
          allow_anonymous: true,
          authorize_task: :allow_all,
          agent_card_opts: [capabilities: %{streaming: true}]
        ] ++ extra_opts
      )

    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user(text))

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 5,
        "method" => method,
        "params" => %{"message" => encoded}
      })

    Enum.reduce(headers, conn(:post, "/", body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> put_req_header("content-type", "application/json")
    |> AshA2A.Protocol.Plug.call(opts)
  end

  test "an extension handle_request that exits answers -32603, no reason on the wire" do
    agent = start_agent()

    conn =
      post(agent, "message/send", "go", [extensions: [Extension]], [{"a2a-extensions", @ext_uri}])

    assert %{"id" => 5, "error" => %{"code" => -32_603}} = Jason.decode!(conn.resp_body)
    refute conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "agent_unavailable"
    refute conn.resp_body =~ "extension_boom"
  end

  # Runtime.store_chunk lets an agent exit propagate, so killing the agent
  # mid-stream ends the stream with a typed -32000 UNAVAILABLE, never COMPLETED.
  test "an agent killed mid-stream ends the stream with a typed -32000, never COMPLETED" do
    agent = start_agent()

    conn = post(agent, "message/stream", "stream", [], [])

    assert conn.state == :chunked
    assert conn.status == 200

    last =
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> List.last()
      |> String.replace_prefix("data: ", "")
      |> Jason.decode!()

    assert %{"id" => 5, "error" => %{"code" => -32_000}} = last
    assert conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "TASK_STATE_COMPLETED"
  end

  defp last_event(conn) do
    conn.resp_body
    |> String.split("\n\n", trim: true)
    |> List.last()
    |> String.replace_prefix("data: ", "")
    |> Jason.decode!()
  end

  # Only lifecycle exits (noproc/shutdown/timeout/killed) are UNAVAILABLE; any
  # other exit from a user stream fn is an opaque -32603 internal error.
  test "a non-lifecycle exit raised mid-stream ends the SSE stream with -32603, not UNAVAILABLE" do
    agent = start_agent()

    conn = post(agent, "message/stream", "exit", [], [])

    assert conn.state == :chunked
    assert conn.status == 200
    refute conn.resp_body =~ "agent_gone"
    refute conn.resp_body =~ "agent_exit"
    refute conn.resp_body =~ "UNAVAILABLE"

    assert %{"id" => 5, "error" => %{"code" => -32_603, "data" => data}} = last_event(conn)
    assert is_map(data) or is_list(data)
  end

  test "a lifecycle exit(:noproc) raised mid-stream ends the SSE stream with typed -32000 UNAVAILABLE" do
    agent = start_agent()

    conn = post(agent, "message/stream", "exit_noproc", [], [])

    assert conn.state == :chunked
    assert conn.status == 200

    assert %{"id" => 5, "error" => %{"code" => -32_000}} = last_event(conn)
    assert conn.resp_body =~ "UNAVAILABLE"
  end
end
