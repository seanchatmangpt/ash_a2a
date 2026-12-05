# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.W401TransportHardeningTest do
  @moduledoc """
  W401: force_ssl fails closed when no https evidence exists, and the push
  sender's literal-host check covers 0.0.0.0, CGNAT, ULA, link-local and
  IPv4-mapped IPv6. Real Plug.Test conns and real address tuples.
  """

  use ExUnit.Case, async: true

  @force_ssl [rewrite_on: [:x_forwarded_proto], hsts: true]

  defp opts,
    do: AshA2A.Transport.Plug.init(agent: __MODULE__.NeverStartedAgent, force_ssl: @force_ssl)

  test "absent x-forwarded-proto on a plaintext conn is refused" do
    conn = AshA2A.Transport.Plug.call(Plug.Test.conn(:get, "/no/such/path"), opts())
    assert conn.status == 400
    assert conn.resp_body == "HTTPS required"
    assert conn.halted
  end

  test "unknown x-forwarded-proto value is refused" do
    conn =
      :get
      |> Plug.Test.conn("/no/such/path")
      |> Plug.Conn.put_req_header("x-forwarded-proto", "ws")
      |> AshA2A.Transport.Plug.call(opts())

    assert conn.status == 400
  end

  test "https scheme without the header passes" do
    conn =
      :get
      |> Plug.Test.conn("https://example.test/no/such/path")
      |> AshA2A.Transport.Plug.call(opts())

    assert conn.status == 404
  end

  test "x-forwarded-proto https passes" do
    conn =
      :get
      |> Plug.Test.conn("/no/such/path")
      |> Plug.Conn.put_req_header("x-forwarded-proto", "https")
      |> AshA2A.Transport.Plug.call(opts())

    assert conn.status == 404
  end

  describe "push sender literal private hosts" do
    # Delivery is validated before any network I/O, so literal hosts refuse offline.
    @hosts ~w(0.0.0.0 100.64.0.1 100.127.255.254 fc00::1 fd12:3456::1 fe80::1 ::ffff:127.0.0.1
              ::ffff:10.0.0.1 127.0.0.1 10.1.2.3 192.168.1.1 169.254.169.254 172.16.0.1 ::1)

    for host <- @hosts do
      test "#{host} is blocked by the shared policy" do
        {:ok, ip} = :inet.parse_address(String.to_charlist(unquote(host)))
        assert AshA2A.A2ATransport.WebhookPolicy.blocked_address?(ip)
      end
    end

    test "sender refuses literal CGNAT and 0.0.0.0 targets" do
      for host <- ["0.0.0.0", "100.64.0.1", "[fc00::1]", "[fe80::1]", "[::ffff:127.0.0.1]"] do
        assert {:error, {:private_host, _}} = deliver("https://#{host}/hook")
      end
    end
  end

  defp deliver(url) do
    AshA2A.Protocol.PushNotificationSender.HTTP.deliver(%{url: url}, %{"id" => "t"}, [])
  end
end
