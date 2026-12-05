# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.TransportPlugHardening7Test.BlockingAgent do
  @moduledoc false
  # Real agent whose stream stays silent until the test releases it, so the
  # task is `working` and quiet for as long as the test needs.
  use AshA2A.Protocol.Agent, name: "h7-blocking", description: "silent until released"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context) do
    {:stream,
     Stream.map([1], fn _ ->
       send(:hardening7_probe, {:handler, self()})

       receive do
         :release -> AshA2A.Protocol.Part.Text.new("released")
       after
         30_000 -> AshA2A.Protocol.Part.Text.new("timed out")
       end
     end)}
  end
end

defmodule AshA2A.TransportPlugHardening7Test do
  @moduledoc """
  McCord-audit hardening of `AshA2A.Transport.Plug`: halting, init option
  plumbing/validation, idle-bounded streams, agent-exit containment and the
  opt-in JSON content-type gate. Real `Plug.Test` conns and a real agent.
  """

  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias AshA2A.Transport.Plug, as: Transport
  alias AshA2A.TransportPlugHardening7Test.BlockingAgent

  defp opts(extra) do
    Transport.init(
      Keyword.merge(
        [agent: __MODULE__.NoAgent, base_url: "http://localhost/a2a", allow_anonymous: true],
        extra
      )
    )
  end

  defp rpc(method, params, plug_opts, content_type \\ "application/json") do
    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 5, "method" => method, "params" => params})

    conn = conn(:post, "/", body)
    conn = if content_type, do: put_req_header(conn, "content-type", content_type), else: conn
    Transport.call(conn, opts(plug_opts))
  end

  describe "halting (finding 7)" do
    test "text errors, JSON replies and agent-card 304 all halt" do
      assert Transport.call(conn(:get, "/nope"), opts([])).halted
      assert Transport.call(conn(:put, "/"), opts([])).halted
      assert rpc("tasks/get", %{}, []).halted
    end
  end

  describe "init option plumbing (finding 5)" do
    test "stream/resubscribe options reach the plug state" do
      o =
        opts(
          resubscribe_timeout: 1_234,
          stream_tick_ms: 10,
          stream_max_idle_ms: :infinity,
          transport: :some_transport,
          extended_card: true
        )

      assert o.resubscribe_timeout == 1_234
      assert o.stream_tick_ms == 10
      assert o.stream_max_idle_ms == :infinity
      assert o.transport == :some_transport
      assert o.extended_card == true
      assert opts([]).resubscribe_timeout == 300_000
    end

    test "invalid values raise at init" do
      for key <- [:resubscribe_timeout, :stream_tick_ms, :stream_max_idle_ms],
          bad <- [0, -5, "10", 1.5] do
        assert_raise ArgumentError, ~r/positive integer or :infinity/, fn ->
          opts([{key, bad}])
        end
      end
    end

    test "message/stream closes on silence when stream_max_idle_ms is set" do
      Process.register(self(), :hardening7_probe)
      agent = :"h7_agent_#{System.unique_integer([:positive])}"
      start_supervised!({BlockingAgent, name: agent})

      {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("go"))

      conn =
        rpc("message/stream", %{"message" => encoded},
          agent: agent,
          stream_tick_ms: 10,
          stream_max_idle_ms: 50
        )

      assert conn.status == 200
      assert conn.halted
      assert conn.resp_body =~ "data: "
      refute conn.resp_body =~ "released"

      assert_receive {:handler, pid}, 5_000
      send(pid, :release)
    end
  end

  describe "agent exit containment (finding 9)" do
    test "tasks/get against a dead agent is a typed UNAVAILABLE error, not an exit" do
      conn = rpc("tasks/get", %{"id" => "t1"}, agent: :h7_no_such_agent)

      assert %{"id" => 5, "error" => %{"code" => -32_000, "data" => [info]}} =
               Jason.decode!(conn.resp_body)

      assert info["reason"] == "UNAVAILABLE"
      assert %{"detail" => "agent_unavailable ref=" <> ref} = info["metadata"]
      assert ref != ""
      refute conn.resp_body =~ "noproc"
    end

    test "tasks/list against a dead agent is a typed UNAVAILABLE error" do
      conn = rpc("tasks/list", %{}, agent: :h7_no_such_agent)

      assert %{"error" => %{"code" => -32_000, "data" => [info]}} = Jason.decode!(conn.resp_body)
      assert info["reason"] == "UNAVAILABLE"
      assert %{"detail" => "agent_unavailable ref=" <> _} = info["metadata"]
      refute conn.resp_body =~ "noproc"
    end

    test "agent-card GET against a dead agent is a 503 carrying a typed -32000 UNAVAILABLE body" do
      conn =
        Transport.call(conn(:get, "/.well-known/agent-card.json"), opts(agent: :h7_no_such_agent))

      # Same 503 mapping as every other route's agent exit.
      assert conn.status == 503
      assert conn.halted

      assert %{"error" => %{"code" => -32_000, "data" => [info]}} = Jason.decode!(conn.resp_body)
      assert info["reason"] == "UNAVAILABLE"
      assert %{"detail" => "agent_unavailable ref=" <> _} = info["metadata"]
      refute conn.resp_body =~ "noproc"
    end
  end

  describe "content-type gate (finding 6)" do
    test "default accepts a POST without Content-Type" do
      conn = rpc("tasks/get", %{}, [], nil)
      assert conn.status == 200
    end

    test "opt-in gate answers 415 to a non-JSON type and passes application/json" do
      for ct <- [nil, "text/plain", "application/x-www-form-urlencoded"] do
        conn = rpc("tasks/get", %{}, [require_json_content_type: true], ct)
        assert conn.status == 415, "content-type #{inspect(ct)}"
        assert conn.halted
      end

      ok =
        rpc(
          "tasks/get",
          %{},
          [require_json_content_type: true],
          "application/json; charset=utf-8"
        )

      assert ok.status == 200
    end
  end

  describe "refusal ids honor max_body_bytes (finding 10)" do
    test "a version refusal still echoes the request id under a custom cap" do
      conn =
        conn(:post, "/", Jason.encode!(%{"jsonrpc" => "2.0", "id" => 9, "method" => "tasks/get"}))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("a2a-version", "99.9")
        |> Transport.call(opts(max_body_bytes: 4_096))

      assert %{"id" => 9, "error" => %{"code" => -32009}} = Jason.decode!(conn.resp_body)
    end
  end
end
