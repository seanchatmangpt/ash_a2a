# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.V27MembraneTest do
  use ExUnit.Case, async: true

  alias AshA2A.V27Membrane

  defp sample_ni_key(tag) do
    "ni:///sha-512;" <> Base.url_encode64(:crypto.hash(:sha512, tag), padding: false)
  end

  describe "bijective A2A v1.0 <-> MCP 2026-07-28 state projection (PRD-CTQ-01)" do
    test "round-trips all 8 A2A v1.0 states losslessly through 5 MCP states" do
      for a2a <- V27Membrane.a2a_states() do
        assert {:ok, env} = V27Membrane.a2a_to_mcp(a2a)
        assert env.mcp_state in V27Membrane.mcp_states()
        assert env.a2a_substate == a2a
        assert {:ok, ^a2a} = V27Membrane.mcp_to_a2a(env)
      end
    end

    test "rejects mismatched mcp_state / a2a_substate pair with 0xE898" do
      assert {:error, :"0xE898"} =
               V27Membrane.mcp_to_a2a(%{mcp_state: :completed, a2a_substate: :working})
    end
  end

  describe "admit_call/2 membrane guards" do
    test "admits valid MCP 2026-07-28 call and detects ni:///sha-512; idempotency conflict (0xE896)" do
      key = sample_ni_key("req-1")

      req = %{
        protocol: "mcp/2026-07-28",
        method: "tasks/create",
        powl2_step: :draft,
        enabled_frontier: [:draft],
        idempotency_key: key,
        gleif_elf: "8888",
        payload: %{amount: 100}
      }

      assert {:ok, admitted, store} = V27Membrane.admit_call(req, %{})
      assert admitted.idempotency_key == key
      assert {:ok, _replayed, _store2} = V27Membrane.admit_call(req, store)

      conflict = Map.put(req, :payload, %{amount: 200})
      assert {:error, :"0xE896"} = V27Membrane.admit_call(conflict, store)
    end

    test "refuses legacy protocols, G_VAULT leak (0xE549), and invalid ELF (0xE885)" do
      key = sample_ni_key("req-2")

      base = %{
        powl2_step: :draft,
        enabled_frontier: [:draft],
        idempotency_key: key,
        gleif_elf: "8888",
        payload: %{}
      }

      assert {:error, :"0xE898"} = V27Membrane.admit_call(Map.put(base, :protocol, "a2a/0.3.0"))
      assert {:error, :"0xE898"} = V27Membrane.admit_call(Map.put(base, :protocol, "mcp/2025-11-25"))
      assert {:error, :"0xE898"} = V27Membrane.admit_call(Map.put(base, :method, "notifications/progress"))
      assert {:error, :"0xE549"} = V27Membrane.admit_call(Map.put(base, :contains_g_vault_triples, true))
      assert {:error, :"0xE885"} = V27Membrane.admit_call(Map.put(base, :gleif_elf, "bad"))
    end
  end

  describe "MCP 2026-07-28 form/url elicitation guard (RW-12)" do
    test "permits non-sensitive form elicitation and manual https url elicitation" do
      assert {:ok, :form} = V27Membrane.check_elicitation(%{mode: :form, sensitive?: false})

      assert {:ok, :url} =
               V27Membrane.check_elicitation(%{
                 mode: :url,
                 sensitive?: true,
                 kind: :hsm_ceremony,
                 auto_prefetch?: false,
                 url: "https://enforcer.example.org/ceremony/1"
               })
    end

    test "refuses sensitive form elicitation and auto-prefetched url elicitation" do
      assert {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}} =
               V27Membrane.check_elicitation(%{mode: :form, kind: :banking_token})

      assert {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}} =
               V27Membrane.check_elicitation(%{mode: :form, sensitive?: true})

      assert {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}} =
               V27Membrane.check_elicitation(%{
                 mode: :url,
                 kind: :signing_key,
                 auto_prefetch?: true,
                 url: "https://enforcer.example.org/ceremony/1"
               })
    end
  end

  describe "bonded fiduciary actuator guard (RW-11)" do
    test "permits enrolled bonded fiduciary with allowed URI scheme" do
      roster = MapSet.new(["did:key:z6MkBondedTrustee", "urn:oid:1.3.6.1.4.1.0.20.1"])

      assert {:ok, "did:key:z6MkBondedTrustee"} =
               V27Membrane.check_fiduciary_actuator(
                 %{actor_uri: "did:key:z6MkBondedTrustee", irreducible?: true, bonded?: true},
                 roster
               )
    end

    test "refuses unenrolled crowd worker, unbonded actor, or disallowed HTTP URI scheme" do
      roster = MapSet.new(["did:key:z6MkBondedTrustee"])

      assert {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}} =
               V27Membrane.check_fiduciary_actuator(
                 %{actor_uri: "did:key:z6MkPublicCrowd", irreducible?: true, bonded?: true},
                 roster
               )

      assert {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}} =
               V27Membrane.check_fiduciary_actuator(
                 %{actor_uri: "did:key:z6MkBondedTrustee", irreducible?: true, bonded?: false},
                 roster
               )

      assert {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}} =
               V27Membrane.check_fiduciary_actuator(
                 %{actor_uri: "https://crowd.example.com/worker/1", irreducible?: true, bonded?: true},
                 roster
               )
    end
  end
end
