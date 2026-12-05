# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.W19WrapperFailClosedTest do
  @moduledoc """
  W19: `AshA2A.A2ATransport.Plug` is fail-closed on the JSON-RPC path for
  every method family (locally gated, delegated, unknown), regardless of the
  global `:allow_anonymous` test config, because each plug opts in or out
  explicitly. Real wrapper, real inner plug, real agent over `Plug.Test`.
  No mocks, no sleeps.
  """

  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias AshA2A.A2ATransport.Plug, as: Wrapper
  alias AshA2A.TransportRpcBinding.StreamAgent

  @methods [
    {"tasks/get", %{"id" => "no-such-task"}},
    {"tasks/list", %{}},
    {"tasks/cancel", %{"id" => "no-such-task"}},
    {"no/such_method", %{}}
  ]

  setup do
    agent = :"w19_agent_#{System.unique_integer([:positive])}"
    start_supervised!({StreamAgent, name: agent})
    %{agent: agent}
  end

  defp plug(agent, anonymous?) do
    Wrapper.init(
      agent: agent,
      base_url: "http://x/a2a",
      authorize_task: :allow_all,
      allow_anonymous: anonymous?
    )
  end

  defp rpc(plug, method, params, private \\ nil) do
    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    conn = conn(:post, "/", body) |> put_req_header("content-type", "application/json")
    conn = if private, do: put_private(conn, :a2a, private), else: conn
    Wrapper.call(conn, plug)
  end

  for {method, params} <- @methods do
    test "anonymous #{method} is a halted 401 when allow_anonymous is false", %{agent: agent} do
      conn = rpc(plug(agent, false), unquote(method), unquote(Macro.escape(params)))
      assert conn.status == 401
      assert conn.halted
      refute get_in(conn.private, [:a2a, :caller_checked])
    end

    test "anonymous #{method} is admitted past the gate when allow_anonymous is true", %{
      agent: agent
    } do
      conn = rpc(plug(agent, true), unquote(method), unquote(Macro.escape(params)))
      refute conn.status == 401
      assert conn.private[:a2a][:caller_checked] == true
    end

    test "bound identity passes #{method} without allow_anonymous", %{agent: agent} do
      conn =
        rpc(
          plug(agent, false),
          unquote(method),
          unquote(Macro.escape(params)),
          %{auth: %{identity: "alice"}}
        )

      refute conn.status == 401
      assert conn.private[:a2a][:caller_checked] == true
    end
  end

  test "a body-level caller_checked claim does not bypass the gate", %{agent: agent} do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tasks/get",
        "params" => %{"id" => "x", "caller_checked" => true},
        "caller_checked" => true
      })

    conn =
      conn(:post, "/", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-a2a-caller-checked", "true")

    conn = Wrapper.call(conn, plug(agent, false))
    assert conn.status == 401
    assert conn.halted
  end
end
