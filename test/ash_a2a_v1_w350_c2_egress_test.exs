# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.V1W350C2EgressTest do
  use ExUnit.Case, async: true

  alias AshA2A.A2ATransport.PushConfigStore
  alias AshA2A.C2.{ActuatorClient, AuthorityClient, AuthorityRequest, Certificate, PreparedEffect}
  alias AshA2A.Egress.EndpointPolicy

  @refused_targets [
    "https://127.0.0.1/",
    "https://10.0.0.5/c2",
    "https://192.168.1.1/",
    "https://169.254.169.254/",
    "https://user:pw@93.184.216.34/"
  ]

  defp effect, do: PreparedEffect.new("p", :cap, "s", %{})

  defp request do
    AuthorityRequest.new(effect(), %{
      policy_epoch: 1,
      revocation_epoch: 1,
      generation: 1,
      audience: "a"
    })
  end

  defp cert do
    %Certificate{
      version: 1,
      effect_digest: effect().digest,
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

  test "authority client refuses loopback/private/userinfo targets typed, before network" do
    for url <- @refused_targets do
      assert {:error, {:c2_endpoint_refused, code}} =
               AuthorityClient.authorize(AuthorityClient.Remote, request(), %{
                 authority_endpoint: url
               })

      assert is_atom(code)
    end
  end

  test "actuator client refuses loopback/private/userinfo targets typed, before network" do
    for url <- @refused_targets do
      assert {:error, {:c2_endpoint_refused, code}} =
               ActuatorClient.execute(ActuatorClient.Remote, effect(), cert(), %{
                 actuator_endpoint: url
               })

      assert is_atom(code)
    end
  end

  test "a public literal IP is admitted and the request is pinned, no redirects" do
    assert {:ok, admitted} = EndpointPolicy.admit("https://93.184.216.34:8443/base")

    assert EndpointPolicy.request_options(admitted, "/x") == [
             url: "https://93.184.216.34:8443/base/x",
             headers: [{"host", "93.184.216.34:8443"}],
             redirect: false,
             retry: false,
             connect_options: [hostname: "93.184.216.34"]
           ]

    # Empty path (the C2 clients' call shape) keeps the base path exactly.
    assert EndpointPolicy.request_options(admitted, "")[:url] ==
             "https://93.184.216.34:8443/base"
  end

  test "default-port host header omits the port; opted-in userinfo becomes Basic auth, not URL" do
    assert {:ok, plain} = EndpointPolicy.admit("https://93.184.216.34/base")
    assert EndpointPolicy.request_options(plain, "")[:headers] == [{"host", "93.184.216.34"}]

    assert {:ok, cred} =
             EndpointPolicy.admit("https://user:pw@93.184.216.34/base", allow_userinfo: true)

    opts = EndpointPolicy.request_options(cred, "")
    assert opts[:url] == "https://93.184.216.34/base"

    assert opts[:headers] == [
             {"host", "93.184.216.34"},
             {"authorization", "Basic " <> Base.encode64("user:pw")}
           ]
  end

  test "push config store refuses at the global max_total cap, replacement still allowed" do
    name = :"w350_store_#{System.unique_integer([:positive])}"
    start_supervised!({PushConfigStore, name: name, max_per_task: 10, max_total: 3})

    put = fn task, id ->
      PushConfigStore.put(name, %{
        id: id,
        task_id: task,
        url: "https://x",
        token: nil,
        authentication: nil
      })
    end

    assert {:ok, _} = put.("t1", "a")
    assert {:ok, _} = put.("t2", "a")
    assert {:ok, _} = put.("t3", "a")
    assert {:error, :refused_push_config_limit, _} = put.("t4", "a")
    assert {:ok, _} = put.("t1", "a")
    :ok = PushConfigStore.delete(name, "t1", "a")
    assert {:ok, _} = put.("t4", "a")
  end
end
