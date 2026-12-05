# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc20.NonJsonPDP do
  @moduledoc """
  Real Plug served by Bandit: answers every request with HTTP 200 and a body
  that is not JSON, the adversarial fixture for the invalid-decision refusal.
  """

  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    {:ok, _body, conn} = Plug.Conn.read_body(conn)

    conn
    |> Plug.Conn.put_resp_content_type("text/plain")
    |> Plug.Conn.send_resp(200, "<html>not json at all</html>")
  end
end

defmodule AshA2A.Errc20.AuthZENTest do
  use ExUnit.Case, async: false

  alias AshA2A.AuthZEN.{Client, DecisionGate, DecisionPool, Metadata, PolicyEvidence, Types}
  alias AshA2A.C2.PreparedEffect
  alias AshA2A.Errc20.NonJsonPDP
  alias AshA2A.Test.EphemeralHttp

  @pdp "https://pdp.example"

  defp evidence(overrides) do
    struct!(
      PolicyEvidence,
      Map.merge(
        %{
          decision: true,
          policy_decision_point: @pdp,
          principal: "principal:alice",
          effect_digest: "sha256:x",
          observed_at: 1,
          context: %{}
        },
        overrides
      )
    )
  end

  defp effect, do: PreparedEffect.new("principal:alice", :payments, %{"id" => 1}, %{})

  describe "DecisionGate.admit/3 fails closed on nil bindings" do
    test "nil expected_pdp with nil evidence PDP refuses :pdp_mixup" do
      e = effect()

      ev =
        evidence(%{policy_decision_point: nil, principal: e.principal, effect_digest: e.digest})

      assert {:error, :pdp_mixup} = DecisionGate.admit(ev, e, nil)
    end

    test "nil expected_pdp with a present evidence PDP refuses :pdp_mixup" do
      e = effect()
      ev = evidence(%{principal: e.principal, effect_digest: e.digest})
      assert {:error, :pdp_mixup} = DecisionGate.admit(ev, e, nil)
    end

    test "nil effect digest with nil evidence digest refuses :effect_digest_mismatch" do
      e = %{effect() | digest: nil}
      ev = evidence(%{principal: e.principal, effect_digest: nil})
      assert {:error, :effect_digest_mismatch} = DecisionGate.admit(ev, e, @pdp)
    end

    test "nil effect principal with nil evidence principal refuses :principal_mismatch" do
      e = %{effect() | principal: nil}
      ev = evidence(%{principal: nil, effect_digest: e.digest})
      assert {:error, :principal_mismatch} = DecisionGate.admit(ev, e, @pdp)
    end

    test "fully bound evidence still admits" do
      e = effect()
      ev = evidence(%{principal: e.principal, effect_digest: e.digest})
      assert :ok = DecisionGate.admit(ev, e, @pdp)
    end

    test "admit_delegated with nil chain inherits the nil refusals" do
      e = %{effect() | digest: nil}
      ev = evidence(%{principal: e.principal, effect_digest: nil})
      assert {:error, :effect_digest_mismatch} = DecisionGate.admit_delegated(ev, e, @pdp, nil)
    end
  end

  describe "Client against a PDP that answers 200 with a non-JSON body" do
    setup do
      :ok = DecisionPool.ensure_started([])
      :ok = DecisionPool.cache_clear()
      %{base_url: base_url} = EphemeralHttp.start!(NonJsonPDP)

      metadata = %Metadata{
        policy_decision_point: @pdp,
        access_evaluation_endpoint: base_url <> "/access/v1/evaluation"
      }

      %{client: Client.new(metadata, timeout: 2_000)}
    end

    test "evaluate/6 yields {:error, :invalid_decision}", %{client: client} do
      assert {:error, :invalid_decision} =
               Client.evaluate(
                 client,
                 %Types.Entity{type: "user", id: "alice"},
                 %Types.Action{name: "read"},
                 %Types.Entity{type: "document", id: "errc20-nonjson"},
                 %{},
                 bypass_cache: true
               )
    end

    test "evaluate/2 through the default transport yields {:error, :invalid_decision}",
         %{client: client} do
      request = %Types.Request{
        subject: %Types.Entity{type: "user", id: "alice"},
        action: %Types.Action{name: "read"},
        resource: %Types.Entity{type: "document", id: "errc20-nonjson-2"},
        context: %{}
      }

      assert {:error, :invalid_decision} = Client.evaluate(client, request)
    end
  end
end
