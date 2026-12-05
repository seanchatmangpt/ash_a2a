# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.N04WrapperCallerGateTest do
  @moduledoc """
  N04: `AshA2A.A2ATransport.Plug` runs the caller gate once and marks the conn
  (`conn.private[:a2a][:caller_checked]`) so the delegated inner
  `AshA2A.Protocol.Plug` does not re-gate with divergent options. Real wrapper,
  real inner plug, real agent over `Plug.Test`. No mocks, no sleeps.
  """

  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias AshA2A.A2ATransport.Plug, as: Wrapper
  alias AshA2A.TransportRpcBinding.StreamAgent

  setup do
    agent = :"n04_agent_#{System.unique_integer([:positive])}"
    start_supervised!({StreamAgent, name: agent})
    %{agent: agent}
  end

  defp plug(agent, extra) do
    Wrapper.init([agent: agent, base_url: "http://x/a2a", authorize_task: :allow_all] ++ extra)
  end

  # tasks/get is delegated to the inner Protocol.Plug after the wrapper gate.
  defp rpc(plug, bind_identity?) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tasks/get",
        "params" => %{"id" => "no-such-task"}
      })

    conn =
      conn(:post, "/", body)
      |> put_req_header("content-type", "application/json")

    conn =
      if bind_identity? do
        put_private(conn, :a2a, %{auth: %{identity: "alice"}})
      else
        conn
      end

    Wrapper.call(conn, plug)
  end

  test "identity bound passes the gate and the inner plug", %{agent: agent} do
    conn = rpc(plug(agent, allow_anonymous: false), true)
    refute conn.status == 401
    assert conn.private[:a2a][:caller_checked] == true
    assert conn.private[:a2a][:auth] == %{identity: "alice"}
  end

  test "allow_anonymous passes with no identity (forwarded to inner)", %{agent: agent} do
    plug = plug(agent, allow_anonymous: true)
    assert plug.a2a.allow_anonymous == true

    conn = rpc(plug, false)
    refute conn.status == 401
    assert conn.private[:a2a][:caller_checked] == true
  end

  test "neither identity nor allow_anonymous is a halted 401 without the marker", %{
    agent: agent
  } do
    conn = rpc(plug(agent, allow_anonymous: false), false)
    assert conn.status == 401
    assert conn.halted
    refute get_in(conn.private, [:a2a, :caller_checked])
  end
end
