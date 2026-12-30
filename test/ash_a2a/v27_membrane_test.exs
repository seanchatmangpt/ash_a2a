# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.V27MembraneTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias AshA2A.Cgap.Bridge
  alias AshA2A.V27Membrane

  @retired_msg "retired 736-byte PCCF0001 rejected; 768-byte PccfV2 required"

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
        protocol: "mcp/2026-07-28",
        method: "tasks/create",
        powl2_step: :draft,
        enabled_frontier: [:draft],
        idempotency_key: key,
        gleif_elf: "8888",
        payload: %{}
      }

      assert {:error, :"0xE898"} = V27Membrane.admit_call(Map.put(base, :protocol, "a2a/0.3.0"))
      assert {:error, :"0xE898"} = V27Membrane.admit_call(Map.put(base, :protocol, "mcp/2025-11-25"))
      assert {:error, :"0xE898"} = V27Membrane.admit_call(Map.put(base, :method, "notifications/progress"))
      assert {:error, :pccf_len_vault_spill} = V27Membrane.admit_call(Map.put(base, :contains_g_vault_triples, true))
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

  describe "negative-control Red Witnesses (non-map guards and refusal classification)" do
    test "refuses non-map inputs to check_elicitation/1 with 0xE84B" do
      assert {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}} =
               V27Membrane.check_elicitation(nil)

      assert {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}} =
               V27Membrane.check_elicitation("bad")
    end

    test "refuses non-map inputs to check_fiduciary_actuator/2 with 0xE84A" do
      assert {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}} =
               V27Membrane.check_fiduciary_actuator(nil, %{})

      assert {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}} =
               V27Membrane.check_fiduciary_actuator("bad", %{})
    end

    test "classifies 0xE848..0xE84B and 0xE201 as non-:blocked_unknown in Semantic and ConsequenceKernel classifiers" do
      for code <- [:"0xE848", :"0xE849", :"0xE84A", :"0xE84B", :"0xE201"] do
        semantic_class = AshA2A.Semantic.Refusal.classify(code)
        assert is_atom(semantic_class)
        refute semantic_class == :blocked_unknown

        assert {:ok, kernel_class} = AshA2A.ConsequenceKernel.RefusalCodes.classify(code)
        assert is_atom(kernel_class)
        refute kernel_class == :blocked_unknown
      end
    end
  end

  describe "admit_v27_envelope/2 unified 17-code membrane & Red Witnesses" do
    defp valid_v27_envelope(overrides \\ %{}) do
      obs_payload = "{\"observation\":\"clean\"}"
      obs_digest = "ni:///sha-512;" <> Base.url_encode64(:crypto.hash(:sha512, obs_payload), padding: false)
      pin_hex = String.duplicate("ab", 64)
      proof_hex = "sha512:" <> String.duplicate("cd", 64)
      att_ni = sample_ni_key("peer-attestation")
      idem = sample_ni_key("v27-envelope-1")
      pinned_form = %{"td" => "pinned-form"}

      base = %{
        protocol: "mcp/2026-07-28",
        method: "tasks/create",
        gleif_elf: "8888",
        powl2_step: :draft,
        enabled_frontier: [:draft],
        idempotency_key: idem,
        payload: %{amount: 100},
        int_val: 1,
        graph_reader: :ash_graphlaw,
        graph: :G_DESIGN,
        lease: %{
          lease_id: "lease-v27-1",
          current_epoch: 1,
          expected_epoch: 1,
          new_epoch: 2
        },
        red_witness: %{
          earl_outcome: :passed,
          rw_killed: true,
          proof_digest: proof_hex,
          skill_refusals: [0xE201, 0xE605, 0xE840]
        },
        mcp_pin: %{d_disc: pin_hex, d_exec: pin_hex},
        mcp_stateless: %{stateless: true},
        task_transition: %{from: :submitted, to: :working},
        delegation: %{edges: [{"agent_a", "agent_b"}], max_depth: 8},
        quarantine_obs: %{
          verified: true,
          quarantine_status: :admitted,
          digest: obs_digest,
          payload: obs_payload
        },
        attestation: %{
          peer_id: "peer-1",
          attested: true,
          attestation_digest: att_ni,
          protocol_version: "1.0.0"
        },
        affordance: %{
          pinned: pinned_form,
          presented: pinned_form,
          task_state: :working
        },
        fiduciary: %{
          actor_uri: "did:key:z6MkBondedTrustee",
          irreducible?: true,
          bonded?: true
        },
        elicitation: %{
          mode: :form,
          sensitive?: false
        }
      }

      Map.merge(base, overrides)
    end

    test "admits valid unified envelope with SHA-512 receipt and threads state" do
      env = valid_v27_envelope()
      assert {:ok, receipt, next_state} = V27Membrane.admit_v27_envelope(env, %{})
      assert receipt.admissible == true
      assert receipt.code == "ADMITTED"
      assert receipt.lease_id == "lease-v27-1"
      assert receipt.lease_epoch == 2
      assert Regex.match?(~r/\Asha512:[0-9a-f]{128}\z/, receipt.sha512)
      assert Map.has_key?(next_state.epochs, "lease-v27-1")
      assert Map.has_key?(next_state.idempotency_store, env.idempotency_key)
    end

    test "enforces all 17 refusal codes deterministically (0xE201..0xE898)" do
      assert length(V27Membrane.v27_refusal_codes()) == 17

      # 1. 0xE201: stale / replayed CAS lease epoch
      env1 = valid_v27_envelope()
      assert {:ok, _r, state1} = V27Membrane.admit_v27_envelope(env1, %{})

      assert {:error, %{admissible: false, code: :"0xE201"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{idempotency_key: sample_ni_key("v27-e201-replay")}),
                 state1
               )

      # 2. 0xE210: > 1 MiB payload and bool-as-int
      oversized = :binary.copy("a", 1_048_577)

      assert {:error, %{admissible: false, code: :"0xE210"}} =
               V27Membrane.admit_v27_envelope(valid_v27_envelope(%{chunk: oversized}), %{})

      assert {:error, %{admissible: false, code: :"0xE210"}} =
               V27Membrane.admit_v27_envelope(valid_v27_envelope(%{int_val: true}), %{})

      # 3. 0xE409: G_QUARANTINE read refused
      assert {:error, %{admissible: false, code: :"0xE409"}} =
               V27Membrane.admit_v27_envelope(valid_v27_envelope(%{graph: :G_QUARANTINE}), %{})

      # 4. 0xE605: missing or unverified Red Witness proof / empty skill_refusals
      assert {:error, %{admissible: false, code: :"0xE605"}} =
               V27Membrane.admit_v27_envelope(valid_v27_envelope(%{red_witness: nil}), %{})

      assert {:error, %{admissible: false, code: :"0xE605"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{skill_refusals: []}),
                 %{}
               )

      # 5. 0xE840: MCP descriptor pin drift
      assert {:error, %{admissible: false, code: :"0xE840"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{
                   mcp_pin: %{d_disc: String.duplicate("ab", 64), d_exec: String.duplicate("cd", 64)}
                 }),
                 %{}
               )

      # 6. 0xE841: ambient session state in stateless MCP
      assert {:error, %{admissible: false, code: :"0xE841"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{mcp_stateless: %{stateless: true, session_id: "sess-1"}}),
                 %{}
               )

      # 7. 0xE842: illegal terminal-state task FSM exit
      assert {:error, %{admissible: false, code: :"0xE842"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{task_transition: %{from: :completed, to: :working}}),
                 %{}
               )

      # 8. 0xE843: A2A delegation cycle
      assert {:error, %{admissible: false, code: :"0xE843"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{delegation: %{edges: [{"a", "b"}, {"b", "a"}]}}),
                 %{}
               )

      # 9. 0xE844: A2A delegation depth ceiling exceeded
      deep_edges = for i <- 1..9, do: {"n#{i}", "n#{i + 1}"}

      assert {:error, %{admissible: false, code: :"0xE844"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{delegation: %{edges: deep_edges, max_depth: 8}}),
                 %{}
               )

      # 10. 0xE845: unverified or tampered quarantine observation
      assert {:error, %{admissible: false, code: :"0xE845"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{
                   quarantine_obs: %{
                     verified: false,
                     quarantine_status: :quarantined,
                     digest: sample_ni_key("wrong"),
                     payload: "tampered"
                   }
                 }),
                 %{}
               )

      # 11. 0xE846: peer attestation downgrade
      assert {:error, %{admissible: false, code: :"0xE846"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{
                   attestation: %{
                     peer_id: "peer-1",
                     attested: true,
                     attestation_digest: sample_ni_key("peer-attestation"),
                     protocol_version: "0.3.0"
                   }
                 }),
                 %{}
               )

      # 12. 0xE847: MCP affordance divergence / post-terminal mutation
      assert {:error, %{admissible: false, code: :"0xE847"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{
                   affordance: %{
                     pinned: %{"td" => "pinned-form"},
                     presented: %{"td" => "mutated-form"},
                     task_state: :completed
                   }
                 }),
                 %{}
               )

      # 13. 0xE84A: unverified crowd actuator
      assert {:error, %{admissible: false, code: :"0xE84A"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{
                   fiduciary: %{
                     actor_uri: "did:key:z6MkUnenrolledCrowd",
                     irreducible?: true,
                     bonded?: true
                   }
                 }),
                 %{}
               )

      # 14. 0xE84B: secret injection & sensitive form elicitation
      assert {:error, %{admissible: false, code: :"0xE84B"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{payload: %{token: "sk-ant-api03-injectedsecret"}}),
                 %{}
               )

      assert {:error, %{admissible: false, code: :"0xE84B"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{elicitation: %{mode: :form, kind: :banking_token}}),
                 %{}
               )

      # 15. 0xE885: invalid GLEIF ELF bulkhead
      assert {:error, %{admissible: false, code: :"0xE885"}} =
               V27Membrane.admit_v27_envelope(valid_v27_envelope(%{gleif_elf: "bad"}), %{})

      # 16. 0xE896: idempotency key payload conflict (using fresh lease epoch 2 -> 3)
      conflict_env =
        valid_v27_envelope(%{
          lease: %{lease_id: "lease-v27-1", expected_epoch: 2, new_epoch: 3},
          payload: %{amount: 999}
        })

      assert {:error, %{admissible: false, code: :"0xE896"}} =
               V27Membrane.admit_v27_envelope(conflict_env, state1)

      # 17. 0xE898: legacy protocol / notifications/progress / POWL2 frontier bypass
      assert {:error, %{admissible: false, code: :"0xE898"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{protocol: "mcp/2025-11-25"}),
                 %{}
               )

      assert {:error, %{admissible: false, code: :"0xE898"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{powl2_step: :execute, enabled_frontier: [:draft]}),
                 %{}
               )

      assert {:error, %{admissible: false, code: :"0xE898"}} =
               V27Membrane.admit_v27_envelope(
                 valid_v27_envelope(%{method: "notifications/progress"}),
                 %{}
               )
    end
  end

  describe "AshA2A.Cgap.Bridge 768-byte PccfV2 & retired 736-byte 0xE607 refusal" do
    defp valid_pccf_v2(seed \\ 0x42) do
      body = :binary.copy(<<seed>>, 704)
      digest = :crypto.hash(:sha512, body)
      {body, digest, body <> digest}
    end

    defp retired_736_pccf_v1 do
      {:ok, bytes} =
        Bridge.encode_pccf_envelope(%{
          marking_le: 1,
          aid_slot: :binary.copy(<<0x11>>, 16),
          epoch_anchor_digest: :binary.copy(<<0x22>>, 32),
          epoch_gamma: "PCCF0001",
          bulletproof: :binary.copy(<<0x33>>, 672)
        })

      assert byte_size(bytes) == 736
      bytes
    end

    test "positive control: accepts valid 768-byte PccfV2 envelope in verify_pccf_v2_envelope/1 and verify_pccf_wasm/1" do
      {body, digest, envelope} = valid_pccf_v2()
      assert byte_size(envelope) == 768

      assert {:ok, %{body: ^body, digest: ^digest, byte_length: 768}} =
               Bridge.verify_pccf_v2_envelope(envelope)

      assert :ok == Bridge.verify_pccf_wasm(envelope)
    end

    test "RED WITNESS: rejects retired 736-byte PCCF0001 envelope fail-closed with 0xE607" do
      legacy = retired_736_pccf_v1()

      assert {:error, {:refusal, 0xE607, @retired_msg}} = Bridge.verify_pccf_wasm(legacy)
      assert {:error, {:refusal, 0xE607, :pccf_v2_length_mismatch}} = Bridge.verify_pccf_v2_envelope(legacy)
      assert {:error, {:refusal, 0xE607, @retired_msg}} = Bridge.seal_pccf_wasm(legacy)
    end

    test "RED WITNESS: pccf_wasm_len/0 refuses legacy 736-byte wasm module with 0xE607" do
      assert {:error, {:refusal, 0xE607, @retired_msg}} = Bridge.pccf_wasm_len()
    end

    test "RED WITNESS: rejects 1-bit flip in 768-byte PccfV2 envelope and off-by-one lengths with 0xE607" do
      {_body, _digest, <<first_byte, rest::binary>>} = valid_pccf_v2()
      flipped_body = <<bxor(first_byte, 1), rest::binary>>

      assert {:error, {:refusal, 0xE607, :pccf_v2_digest_mismatch}} =
               Bridge.verify_pccf_v2_envelope(flipped_body)

      assert {:error, {:refusal, 0xE607, :pccf_v2_digest_mismatch}} =
               Bridge.verify_pccf_wasm(flipped_body)

      assert {:error, {:refusal, 0xE607, :pccf_v2_length_mismatch}} =
               Bridge.verify_pccf_wasm(:binary.copy(<<0>>, 767))

      assert {:error, {:refusal, 0xE607, :pccf_v2_length_mismatch}} =
               Bridge.verify_pccf_wasm(:binary.copy(<<0>>, 769))
    end
  end
end
