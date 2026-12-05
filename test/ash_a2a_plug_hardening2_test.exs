# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.PlugHardening2Test do
  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias AshA2A.Transport.Plug, as: Transport

  # None of these paths reach the agent (routing, refusal and version gate all
  # answer first), so the agent module is only a name.
  defp opts(extra \\ []) do
    # Keyword.merge: a later duplicate key must override, not be shadowed
    # (Keyword.get reads the first occurrence).
    Transport.init(
      Keyword.merge(
        [agent: __MODULE__.NoAgent, base_url: "http://localhost/a2a", allow_anonymous: true],
        extra
      )
    )
  end

  defp nosniff?(conn), do: get_resp_header(conn, "x-content-type-options") == ["nosniff"]

  test "404 carries nosniff, no-store and a text/plain content type" do
    conn = Transport.call(conn(:get, "/nope"), opts())

    assert conn.status == 404
    assert nosniff?(conn)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert [ct] = get_resp_header(conn, "content-type")
    assert ct =~ "text/plain"
    assert conn.resp_body == "Not Found"
  end

  test "non-GET on the agent card path is 405 with Allow: GET" do
    conn = Transport.call(conn(:delete, "/.well-known/agent-card.json"), opts())

    assert conn.status == 405
    assert get_resp_header(conn, "allow") == ["GET"]
    assert nosniff?(conn)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "non-POST on the JSON-RPC path is 405 with Allow: POST" do
    for method <- [:get, :put, :delete] do
      conn = Transport.call(conn(method, "/"), opts())

      assert conn.status == 405
      assert get_resp_header(conn, "allow") == ["POST"]
      assert nosniff?(conn)
    end
  end

  test "A2A-Version gate still answers -32009 and now carries hardening headers" do
    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 7, "method" => "tasks/get", "params" => %{}})

    conn =
      conn(:post, "/", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("a2a-version", "99.9")
      |> Transport.call(opts())

    assert conn.status == 200
    assert nosniff?(conn)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert %{"id" => 7, "error" => %{"code" => -32009}} = Jason.decode!(conn.resp_body)
  end

  test "A2A-Version echo header cannot be used for header injection" do
    conn =
      conn(:post, "/", "{}")
      |> put_req_header("a2a-version", "1.0\r\nx-evil: 1")
      |> Transport.call(opts())

    assert get_resp_header(conn, "x-evil") == []

    assert [value] = get_resp_header(conn, "a2a-version")
    refute value =~ ~r/[\r\n]/
  end

  test "HEAD and POST on the agent card path are 405 with Allow: GET" do
    for method <- [:head, :post] do
      conn = Transport.call(conn(method, "/.well-known/agent-card.json"), opts())

      assert conn.status == 405
      assert get_resp_header(conn, "allow") == ["GET"]
      assert nosniff?(conn)
    end
  end

  describe "agent card caching and resubscribe (real agent)" do
    setup do
      agent = :"hardening2_agent_#{System.unique_integer([:positive])}"
      {:ok, pid} = AshA2A.Test.PlugFixture.GreeterAgent.start_link(name: agent)
      on_exit(fn -> AshA2A.TestSupport.SafeStop.stop(pid) end)
      %{agent: agent}
    end

    test "card carries Cache-Control and ETag; matching If-None-Match is 304", %{agent: agent} do
      o = opts(agent: agent)
      first = Transport.call(conn(:get, "/.well-known/agent-card.json"), o)

      assert first.status == 200
      assert [cache] = get_resp_header(first, "cache-control")
      assert cache =~ "max-age"
      assert [etag] = get_resp_header(first, "etag")

      second =
        conn(:get, "/.well-known/agent-card.json")
        |> put_req_header("if-none-match", etag)
        |> Transport.call(o)

      assert second.status == 304
      assert get_resp_header(second, "etag") == [etag]
    end

    test "tasks/resubscribe on an unknown task answers -32001", %{agent: agent} do
      body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "tasks/resubscribe",
          "params" => %{"id" => "no-such-task"}
        })

      conn =
        conn(:post, "/", body)
        |> put_req_header("content-type", "application/json")
        |> Transport.call(opts(agent: agent))

      assert %{"id" => 3, "error" => %{"code" => -32001}} = Jason.decode!(conn.resp_body)
    end
  end

  test "malformed JSON body is a typed parse error without exception text" do
    conn =
      conn(:post, "/", "{not json")
      |> put_req_header("content-type", "application/json")
      |> Transport.call(opts())

    assert nosniff?(conn)
    assert %{"error" => %{"code" => -32700} = error} = Jason.decode!(conn.resp_body)
    assert error["message"] == "Invalid JSON payload"
    refute conn.resp_body =~ "Jason"
    refute conn.resp_body =~ "Elixir."
    refute conn.resp_body =~ "stacktrace"
    refute conn.resp_body =~ "** ("
  end

  test "oversized body is refused as a typed error, not read in full" do
    big = String.duplicate("a", 2_000)

    conn =
      conn(:post, "/", big)
      |> put_req_header("content-type", "application/json")
      |> Transport.call(opts(max_body_bytes: 100))

    assert nosniff?(conn)
    assert %{"error" => %{"code" => code}} = Jason.decode!(conn.resp_body)
    assert code == -32600
  end

  test "unauthenticated JSON-RPC is 401 with nosniff" do
    conn =
      conn(:post, "/", "{}")
      |> Transport.call(opts(allow_anonymous: false))

    assert conn.status == 401
    assert nosniff?(conn)
  end

  test "force_ssl refusal is no-store, nosniff and keeps HSTS" do
    conn =
      conn(:get, "/.well-known/agent-card.json")
      |> put_req_header("x-forwarded-proto", "http")
      |> Transport.call(opts(force_ssl: [rewrite_on: [:x_forwarded_proto]]))

    assert conn.status == 400
    assert nosniff?(conn)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "strict-transport-security") != []
  end
end
