# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.W329.HostEcho do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    host = conn |> get_req_header("host") |> List.first()
    send_resp(conn, 200, Jason.encode!(%{"host" => host}))
  end
end

defmodule AshA2A.W329.PinCourtTest do
  @moduledoc """
  W329 court: IPv6 pin target/host-header shape (pure) and a real Bandit v4
  pinned fetch where the URL hostname is unresolvable and only the pin routes.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.FetchPolicy

  defp pin(url, ip), do: {URI.parse(url), ip}

  describe "target/2 IPv6" do
    test "::1 https default port: bare host in URI (single brackets), bracketed Host" do
      {url, [{"host", host}], connect} =
        FetchPolicy.target("x", pin("https://example.com/p", {0, 0, 0, 0, 0, 0, 0, 1}))

      assert url == "https://[::1]/p"
      assert host == "example.com"
      assert connect == [hostname: "example.com"]
    end

    test "2606:4700::1 http non-default port" do
      {url, [{"host", host}], _} =
        FetchPolicy.target(
          "x",
          pin("http://example.com:8080/p", {0x2606, 0x4700, 0, 0, 0, 0, 0, 1})
        )

      assert url == "http://[2606:4700::1]:8080/p"
      assert host == "example.com:8080"
    end

    test "IPv4 pin unchanged" do
      {url, [{"host", host}], _} =
        FetchPolicy.target("x", pin("https://example.com:8443/p", {93, 184, 216, 34}))

      assert url == "https://93.184.216.34:8443/p"
      assert host == "example.com:8443"
    end
  end

  describe "EndpointPolicy.request_options/2 IPv6" do
    test "::1 yields a single-bracketed URL and the original Host header" do
      admitted = %{uri: URI.parse("https://example.com/base"), ip: {0, 0, 0, 0, 0, 0, 0, 1}}
      opts = AshA2A.Egress.EndpointPolicy.request_options(admitted, "/hook")

      assert opts[:url] == "https://[::1]/base/hook"
      assert {"host", "example.com"} in opts[:headers]
      assert opts[:connect_options] == [hostname: "example.com"]
    end

    test "IPv4 unchanged" do
      admitted = %{uri: URI.parse("http://example.com:8080"), ip: {10, 0, 0, 5}}
      opts = AshA2A.Egress.EndpointPolicy.request_options(admitted, "/h")
      assert opts[:url] == "http://10.0.0.5:8080/h"
    end
  end

  describe "host_header/1" do
    test "IPv6 literal hosts are bracketed, port only when non-default" do
      assert FetchPolicy.host_header(URI.parse("https://[::1]/")) == "[::1]"
      assert FetchPolicy.host_header(URI.parse("http://[::1]/")) == "[::1]"
      assert FetchPolicy.host_header(URI.parse("https://[::1]:8443/")) == "[::1]:8443"

      assert FetchPolicy.host_header(URI.parse("http://[2606:4700::1]:8080/")) ==
               "[2606:4700::1]:8080"

      assert FetchPolicy.host_header(URI.parse("http://[2606:4700::1]/")) == "[2606:4700::1]"
    end

    test "names keep plain form" do
      assert FetchPolicy.host_header(URI.parse("http://example.com/")) == "example.com"
      assert FetchPolicy.host_header(URI.parse("http://example.com:81/")) == "example.com:81"
    end
  end

  test "real Bandit v4 pin: unresolvable hostname reaches the pinned IP with original Host" do
    pid =
      start_supervised!(
        {Bandit, plug: AshA2A.W329.HostEcho, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    url = "http://pin-target.invalid:#{port}/x"

    assert {:ok, %{status: 200, body: %{"host" => host}}} =
             FetchPolicy.fetch(:get, url, pin(url, {127, 0, 0, 1}), 4096)

    assert host == "pin-target.invalid:#{port}"
  end
end
