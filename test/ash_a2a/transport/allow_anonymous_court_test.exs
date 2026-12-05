# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Transport.AllowAnonymousCourtTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias AshA2A.Transport.Principal

  setup do
    saved = Application.fetch_env(:ash_a2a, :allow_anonymous)

    on_exit(fn ->
      case saved do
        {:ok, v} -> Application.put_env(:ash_a2a, :allow_anonymous, v)
        :error -> Application.delete_env(:ash_a2a, :allow_anonymous)
      end
    end)

    :ok
  end

  defp anon, do: conn(:post, "/")

  defp with_identity(conn),
    do: put_private(conn, :a2a, %{auth: %{identity: %{sub: "u1"}}})

  describe "anonymous conn denied" do
    test "jsonrpc body, 401, header, halted" do
      Application.put_env(:ash_a2a, :allow_anonymous, false)
      conn = Principal.require_caller(anon(), %{})
      assert conn.status == 401
      assert conn.halted
      assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="a2a")]
      body = Jason.decode!(conn.resp_body)
      assert body["jsonrpc"] == "2.0"
      assert body["id"] == nil
      assert is_map(body["error"])
    end

    test "http_json body is a google.rpc.Status envelope" do
      Application.put_env(:ash_a2a, :allow_anonymous, false)
      conn = Principal.require_caller(anon(), [], :http_json)
      assert conn.status == 401
      assert conn.halted
      assert get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="a2a")]

      assert %{"error" => %{"code" => 401, "status" => "UNAUTHENTICATED"}} =
               Jason.decode!(conn.resp_body)
    end

    test "body equals Auth.unauthenticated_body/1" do
      Application.put_env(:ash_a2a, :allow_anonymous, false)

      for f <- [:jsonrpc, :http_json] do
        conn = Principal.require_caller(anon(), %{}, f)
        assert conn.resp_body == AshA2A.Protocol.Plug.Auth.unauthenticated_body(f)
      end
    end
  end

  test "identity conn passes unchanged" do
    Application.put_env(:ash_a2a, :allow_anonymous, false)
    conn = with_identity(anon())
    assert Principal.require_caller(conn, %{}) == conn
  end

  test "nil identity does not count as a caller" do
    Application.put_env(:ash_a2a, :allow_anonymous, false)
    conn = put_private(anon(), :a2a, %{auth: %{identity: nil}})
    assert Principal.require_caller(conn, %{}).status == 401
  end

  test "per-opts true beats env false" do
    Application.put_env(:ash_a2a, :allow_anonymous, false)
    assert Principal.allow_anonymous?(%{allow_anonymous: true})
    refute Principal.require_caller(anon(), allow_anonymous: true).halted
  end

  test "per-opts false beats env true" do
    Application.put_env(:ash_a2a, :allow_anonymous, true)
    refute Principal.allow_anonymous?(%{allow_anonymous: false})
    assert Principal.require_caller(anon(), %{allow_anonymous: false}).halted
  end

  test "env unset denies; junk denies" do
    Application.delete_env(:ash_a2a, :allow_anonymous)
    refute Principal.allow_anonymous?(%{})
    refute Principal.allow_anonymous?(nil)
    assert Principal.require_caller(anon(), %{}).status == 401

    Application.put_env(:ash_a2a, :allow_anonymous, "yes")
    refute Principal.allow_anonymous?(%{allow_anonymous: nil})
  end

  test "env is resolved at call time on the same opts" do
    opts = %{}
    Application.put_env(:ash_a2a, :allow_anonymous, false)
    assert Principal.require_caller(anon(), opts).halted
    Application.put_env(:ash_a2a, :allow_anonymous, true)
    refute Principal.require_caller(anon(), opts).halted
    Application.put_env(:ash_a2a, :allow_anonymous, false)
    assert Principal.require_caller(anon(), opts).halted
  end

  # W113/W114 add transport-level cases here
end
