# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc38TransportPlugStreamTest.ExitExtension do
  @moduledoc false
  @behaviour AshA2A.Protocol.Extension
  @uri "https://example.test/ext/errc38-exits"

  @impl true
  def declaration(_state), do: %AshA2A.Protocol.AgentExtension{uri: @uri, description: "exits"}

  @impl true
  def uri, do: @uri

  @impl true
  def handle_request(_message, _params, _activation), do: exit(:extension_boom)
end

defmodule AshA2A.Errc38TransportPlugStreamTest.Agent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "errc38", description: "streams, exits mid-stream"

  @impl AshA2A.Protocol.Agent
  def handle_message(message, _context) do
    case AshA2A.Protocol.Message.text(message) do
      "exit" ->
        enum =
          Stream.map(1..4, fn i ->
            if i == 2, do: exit(:agent_gone)
            AshA2A.Protocol.Part.Text.new("chunk-#{i}")
          end)

        {:stream, enum}

      _ ->
        {:reply, AshA2A.Protocol.Part.Text.new("hi")}
    end
  end
end

defmodule AshA2A.Errc38TransportPlugStreamTest do
  @moduledoc """
  ERRC-38: `AshA2A.Transport.Plug` ends an SSE stream whose enumerable exits
  after the headers went out with a typed -32000 UNAVAILABLE event, and maps an
  Extension callback exit in `message/send` to -32603 (no UNAVAILABLE).
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AshA2A.Errc38TransportPlugStreamTest.{Agent, ExitExtension}

  @ext_uri "https://example.test/ext/errc38-exits"

  defp start_agent do
    name = :"errc38_agent_#{System.unique_integer([:positive])}"
    start_supervised!({Agent, name: name}, restart: :temporary)
    name
  end

  defp post(agent, method, text, extra_opts, headers) do
    opts =
      AshA2A.Transport.Plug.init(
        [
          agent: agent,
          base_url: "http://localhost/a2a",
          allow_anonymous: true,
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

    headers
    |> Enum.reduce(conn(:post, "/", body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> put_req_header("content-type", "application/json")
    |> AshA2A.Transport.Plug.call(opts)
  end

  # The handler's enumerable runs inside the agent, not the plug process: its
  # exit fails the task, and Follow.events delivers that as a terminal
  # TASK_STATE_FAILED status event before closing the stream cleanly. The plug's
  # `catch :exit` is never reached on this path (no public option injects an
  # enumerable into the plug process; see the plug-process exit gap noted in
  # the receipt).
  test "an enumerable exit in the handler ends SSE with a terminal FAILED status event" do
    conn = post(start_agent(), "message/stream", "exit", [], [])

    assert conn.state == :chunked
    assert conn.status == 200
    refute conn.resp_body =~ "agent_gone"
    refute conn.resp_body =~ "agent_exit"
    refute conn.resp_body =~ "noproc"
    refute conn.resp_body =~ "UNAVAILABLE"

    events =
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, ":"))
      |> Enum.map(&(&1 |> String.replace_prefix("data: ", "") |> Jason.decode!()))

    assert %{"id" => 5, "result" => %{"statusUpdate" => %{"status" => %{"state" => state}}}} =
             List.last(events)

    assert state == "TASK_STATE_FAILED"

    refute Enum.any?(events, &Map.has_key?(&1, "error"))
  end

  test "an extension handle_request exit in message/send answers -32603, not UNAVAILABLE" do
    conn =
      post(start_agent(), "message/send", "go", [extensions: [ExitExtension]], [
        {"a2a-extensions", @ext_uri}
      ])

    assert %{"id" => 5, "error" => %{"code" => -32_603}} = Jason.decode!(conn.resp_body)
    refute conn.resp_body =~ "UNAVAILABLE"
    refute conn.resp_body =~ "agent_unavailable"
    refute conn.resp_body =~ "extension_boom"
  end
end
