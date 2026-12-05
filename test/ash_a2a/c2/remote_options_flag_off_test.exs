# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.RemoteOptionsFlagOffTest do
  # async: false -- mutates the global :c2_allow_test_plug application env.
  use ExUnit.Case, async: false

  alias AshA2A.C2.{ActuatorClient, AuthorityClient, AuthorityRequest, Certificate, PreparedEffect}
  alias AshA2A.C2.RemoteEndpointsTest.RedirectPlug

  setup do
    previous = Application.get_env(:ash_a2a, :c2_allow_test_plug)
    Application.put_env(:ash_a2a, :c2_allow_test_plug, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:ash_a2a, :c2_allow_test_plug),
        else: Application.put_env(:ash_a2a, :c2_allow_test_plug, previous)
    end)
  end

  # Nothing listens on port 1: with the plug dropped, Req makes a real connect
  # attempt that is refused, rather than being served by the injected plug.
  @endpoint "https://127.0.0.1:1/"

  test "authority: a c2_req_options plug is refused and never served" do
    effect = PreparedEffect.new("p", :cap, "s", %{})

    request =
      AuthorityRequest.new(effect, %{
        policy_epoch: 1,
        revocation_epoch: 1,
        generation: 1,
        audience: "a"
      })

    ctx = %{
      authority_endpoint: @endpoint,
      c2_req_options: [plug: {RedirectPlug, %{test: self()}}]
    }

    assert {:error, {:c2_endpoint_refused, :refused_webhook_private_address}} =
             AuthorityClient.authorize(AuthorityClient.Remote, request, ctx)

    refute_received {:served, _}
  end

  test "actuator: a c2_req_options plug is refused and never served" do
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

    ctx = %{
      actuator_endpoint: @endpoint,
      c2_req_options: [plug: {RedirectPlug, %{test: self()}}]
    }

    assert {:error, {:c2_endpoint_refused, :refused_webhook_private_address}} =
             ActuatorClient.execute(ActuatorClient.Remote, effect, cert, ctx)

    refute_received {:served, _}
  end
end
