# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.RemoteEndpointsTest do
  use ExUnit.Case, async: true

  alias AshA2A.C2.{ActuatorClient, AuthorityClient, AuthorityRequest, Certificate, PreparedEffect}

  test "remote authority refuses before network when endpoint is absent" do
    effect = PreparedEffect.new("p", :cap, "s", %{})

    request =
      AuthorityRequest.new(effect, %{
        policy_epoch: 1,
        revocation_epoch: 1,
        generation: 1,
        audience: "a"
      })

    assert {:error, {:missing_c2_endpoint, :authority_endpoint}} =
             AuthorityClient.authorize(AuthorityClient.Remote, request, %{})
  end

  test "remote actuator refuses before network when endpoint is absent" do
    effect = PreparedEffect.new("p", :cap, "s", %{})

    cert = %Certificate{
      version: 1,
      effect_digest: effect.digest,
      principal: "p",
      policy_epoch: 1,
      revocation_epoch: 1,
      generation: 1,
      nonce: "n",
      not_before_ms: 0,
      expires_at_ms: 100,
      audience: "a",
      threshold: 1,
      signatures: []
    }

    assert {:error, {:missing_c2_endpoint, :actuator_endpoint}} =
             ActuatorClient.execute(ActuatorClient.Remote, effect, cert, %{})
  end

  defmodule RedirectPlug do
    @moduledoc false
    # Real Plug run by Req's plug adapter: "/" answers 302 to "/followed" and
    # reports every path it serves to the test process.
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, %{test: test}) do
      send(test, {:served, conn.request_path})

      case conn.request_path do
        "/" ->
          conn |> put_resp_header("location", "https://c2.example/followed") |> send_resp(302, "")

        _ ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, ~s({"decision":"refuse","reason":"followed"}))
      end
    end
  end

  defp request do
    effect = PreparedEffect.new("p", :cap, "s", %{})

    AuthorityRequest.new(effect, %{
      policy_epoch: 1,
      revocation_epoch: 1,
      generation: 1,
      audience: "a"
    })
  end

  defp cert_for(effect) do
    %Certificate{
      version: 1,
      effect_digest: effect.digest,
      principal: "p",
      policy_epoch: 1,
      revocation_epoch: 1,
      generation: 1,
      nonce: "n",
      not_before_ms: 0,
      expires_at_ms: 100,
      audience: "a",
      threshold: 1,
      signatures: []
    }
  end

  test "remote authority refuses a non-https endpoint before any request" do
    ctx = %{
      authority_endpoint: "http://c2.example/",
      c2_req_options: [plug: {RedirectPlug, %{test: self()}}]
    }

    assert {:error, {:c2_endpoint_not_https, :authority_endpoint}} =
             AuthorityClient.authorize(AuthorityClient.Remote, request(), ctx)

    refute_received {:served, _}
  end

  test "remote actuator refuses a non-https endpoint before any request" do
    effect = PreparedEffect.new("p", :cap, "s", %{})

    ctx = %{
      actuator_endpoint: "http://c2.example/",
      c2_req_options: [plug: {RedirectPlug, %{test: self()}}]
    }

    assert {:error, {:c2_endpoint_not_https, :actuator_endpoint}} =
             ActuatorClient.execute(ActuatorClient.Remote, effect, cert_for(effect), ctx)

    refute_received {:served, _}
  end

  test "remote authority does not follow a redirect" do
    ctx = %{
      authority_endpoint: "https://c2.example/",
      c2_req_options: [plug: {RedirectPlug, %{test: self()}}]
    }

    assert {:error, :authority_transport_refused} =
             AuthorityClient.authorize(AuthorityClient.Remote, request(), ctx)

    assert_received {:served, "/"}
    refute_received {:served, "/followed"}
  end

  test "remote actuator does not follow a redirect" do
    effect = PreparedEffect.new("p", :cap, "s", %{})

    ctx = %{
      actuator_endpoint: "https://c2.example/",
      c2_req_options: [plug: {RedirectPlug, %{test: self()}}]
    }

    assert {:error, :actuator_transport_refused} =
             ActuatorClient.execute(ActuatorClient.Remote, effect, cert_for(effect), ctx)

    assert_received {:served, "/"}
    refute_received {:served, "/followed"}
  end

  test "remote authority: c2_req_options cannot override url or redirect" do
    ctx = %{
      authority_endpoint: "http://c2.example/",
      c2_req_options: [
        plug: {RedirectPlug, %{test: self()}},
        url: "http://evil/",
        redirect: true
      ]
    }

    assert {:error, {:c2_endpoint_not_https, :authority_endpoint}} =
             AuthorityClient.authorize(AuthorityClient.Remote, request(), ctx)

    refute_received {:served, _}

    https_ctx = %{
      authority_endpoint: "https://c2.example/",
      c2_req_options: [
        plug: {RedirectPlug, %{test: self()}},
        url: "http://evil/followed",
        redirect: true,
        retry: :transient
      ]
    }

    assert {:error, :authority_transport_refused} =
             AuthorityClient.authorize(AuthorityClient.Remote, request(), https_ctx)

    assert_received {:served, "/"}
    refute_received {:served, "/followed"}
  end

  test "remote actuator: c2_req_options cannot override url or redirect" do
    effect = PreparedEffect.new("p", :cap, "s", %{})

    ctx = %{
      actuator_endpoint: "http://c2.example/",
      c2_req_options: [
        plug: {RedirectPlug, %{test: self()}},
        url: "http://evil/",
        redirect: true
      ]
    }

    assert {:error, {:c2_endpoint_not_https, :actuator_endpoint}} =
             ActuatorClient.execute(ActuatorClient.Remote, effect, cert_for(effect), ctx)

    refute_received {:served, _}

    https_ctx = %{
      actuator_endpoint: "https://c2.example/",
      c2_req_options: [
        plug: {RedirectPlug, %{test: self()}},
        url: "http://evil/followed",
        redirect: true,
        retry: :transient
      ]
    }

    assert {:error, :actuator_transport_refused} =
             ActuatorClient.execute(ActuatorClient.Remote, effect, cert_for(effect), https_ctx)

    assert_received {:served, "/"}
    refute_received {:served, "/followed"}
  end
end
