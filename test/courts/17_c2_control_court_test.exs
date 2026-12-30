# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.C17C2ControlCourtTest do
  @moduledoc """
  Court 17: the C2 control plane (`AshA2A.C2.*`).

  Harvested invariants (table-driven, public entry points of the real modules):
  portable effect identity and canonical refusals, certificate wire strictness, complete
  mediation, fences, claim stores (monitor-driven release, no sleeps), policy evidence and PDP
  binding, authority admission, actuation pipeline, remote clients through the real Req plug
  adapter, and framed clients against a real unix-socket listener.
  """
  use ExUnit.Case, async: false

  alias AshA2A.C2.{
    ActuationPipeline,
    ActuatorClient,
    ActuatorProfile,
    ApproveClient,
    AuthorityClient,
    AuthorityRequest,
    AuthorityResponse,
    AuthorityService,
    BudgetLedger,
    Certificate,
    CertificateVerifier,
    ClaimStoreETS,
    ConfusedDeputy,
    ControlPlaneFence,
    EffectorRegistry,
    FencingToken,
    MemoryClaimStore,
    PolicyEpoch,
    PolicyEvidence,
    PreparedEffect,
    Principal,
    RemoteOptions,
    ResourceEnvelope,
    RevocationEpoch,
    Wire
  }

  alias AshA2A.C2.L07Tls.Transport
  alias AshA2A.C2.PolicyEvidence.{McpProjection, PdpClient}
  alias AshA2A.Courts.Fixtures.C17, as: F
  alias AshA2A.Identity.Canonical

  @metadata %{
    "policy_decision_point" => "https://pdp.example",
    "access_evaluation_endpoint" => "https://pdp.example/access/v1/evaluation",
    "unknown_key" => "http://ignored.example"
  }

  # ---------------------------------------------------------------- helpers

  defp request(effect \\ F.effect(), ctx \\ F.ctx()), do: AuthorityRequest.new(effect, ctx)

  defp await(fun) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    do_await(fun, deadline)
  end

  defp do_await(fun, deadline) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("condition not reached in 5s")
      true -> do_await(fun, deadline)
    end
  end

  defp entry(store, digest) do
    %{table: table} = :sys.get_state(store)
    :ets.lookup(table, digest)
  end

  defp released?(store, digest), do: match?([{_, {:released, _, _}}], entry(store, digest))

  defp claim_and_exit(store, digest, gen) do
    parent = self()

    pid =
      spawn(fn ->
        result = ClaimStoreETS.claim(store, digest, gen)
        send(parent, {:claimed, digest, result})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:claimed, ^digest, :ok}
    send(pid, :stop)
    :ok
  end

  defp start_store(name, opts \\ []) do
    start_supervised!(Supervisor.child_spec({ClaimStoreETS, [name: name] ++ opts}, id: name))
    name
  end

  defp socket_server(reply) do
    {path, _pid} = F.FrameServer.start(self(), reply)
    on_exit(fn -> File.rm(path) end)
    assert_receive {:listening, ^path}
    path
  end

  defp frame_json do
    assert_receive {:frame, payload}
    Jason.decode!(payload)
  end

  defp portable_effect_error(payload), do: PreparedEffect.build("alice", "cap", "s", payload)

  defp refusal_reason({:ok, %AuthorityResponse{decision: :refuse, reason: r}}), do: r

  defp authority_ctx(plug_opts),
    do:
      F.ctx(%{
        authority_endpoint: "https://authority.test/issue",
        c2_req_options: [plug: {F.RemotePlug, plug_opts}]
      })

  defp actuator_ctx(plug_opts),
    do:
      F.ctx(%{
        actuator_endpoint: "https://actuator.test/execute",
        c2_req_options: [plug: {F.RemotePlug, plug_opts}]
      })

  # ---------------------------------------------------------------- PreparedEffect

  describe "PreparedEffect portable identity" do
    test "canonical refusal tokens for non-portable payloads" do
      deep = Enum.reduce(1..40, 1, fn _, acc -> [acc] end)

      vectors = [
        {%{"f" => 1.5}, :canonical_float_forbidden},
        {%{1 => "x"}, :canonical_key_type_forbidden},
        {%{"t" => {:a, :b}}, :canonical_type_forbidden},
        {%{"p" => self()}, :canonical_type_forbidden},
        {deep, :canonical_depth_exceeded},
        {%{"n" => 9_007_199_254_740_992}, :canonical_integer_out_of_range},
        {%{"s" => <<255, 254>>}, :canonical_invalid_utf8},
        {%{"big" => String.duplicate("a", 1_048_577)}, :canonical_size_exceeded}
      ]

      for {payload, token} <- vectors do
        assert portable_effect_error(payload) == {:error, token}, "vector #{token}"
      end

      assert_raise ArgumentError, fn -> PreparedEffect.new("alice", "cap", "s", %{"f" => 1.5}) end
    end

    test "key collision after normalization is refused by the canonical encoder" do
      assert Canonical.digest(%{"a" => 1, a: 2}) == {:error, :canonical_key_collision}
    end

    test "digest is deterministic, portable, and normalizes atom subject/payload with binary principal/capability" do
      a = PreparedEffect.new("alice", "cap", :doc, %{"k" => :v, "n" => [1, nil, true]})
      b = PreparedEffect.new("alice", "cap", "doc", %{"n" => [1, nil, true], "k" => "v"})
      c = PreparedEffect.new("alice", "cap", "doc", %{"n" => [1, nil, false], "k" => "v"})

      assert a.digest == b.digest
      assert a.digest != c.digest
      assert "sha512:" <> hex = a.digest
      assert byte_size(hex) == 128

      assert PreparedEffect.portable_view(a) ==
               {:ok,
                %{
                  "version" => 1,
                  "principal" => "alice",
                  "capability" => "cap",
                  "subject" => "doc",
                  "payload" => %{"k" => "v", "n" => [1, nil, true]}
                }}
    end

    test "Wire.effect and authority_request carry the portable view and string principal" do
      effect = F.effect()
      assert Wire.effect(effect) == PreparedEffect.portable_view(effect)

      req = request(effect, F.ctx(%{principal: "alice"}))
      assert {:ok, wire} = Wire.authority_request(req)
      assert wire["effect_digest"] == effect.digest
      assert wire["principal"] == "alice"
      assert wire["policy_epoch"] == 7
      assert wire["revocation_epoch"] == 3
      assert wire["generation"] == 5
      assert wire["audience"] == F.audience()
      assert {:ok, wire["effect"]} == PreparedEffect.portable_view(effect)
    end
  end

  # ---------------------------------------------------------------- MCP projection

  describe "McpProjection" do
    test "projects a tools/call into a powerless effect, principal from the caller only" do
      params = %{"name" => "search", "arguments" => %{"q" => "x", "principal" => "mallory"}}
      assert {:ok, effect} = McpProjection.project("alice", params)
      assert effect.principal == "alice"
      assert effect.capability == "mcp.tool:search"

      assert {:ok, expected} =
               PreparedEffect.build(
                 "alice",
                 "mcp.tool:search",
                 %{"tool" => "search"},
                 %{"q" => "x", "principal" => "mallory"}
               )

      assert effect.digest == expected.digest
    end

    test "refusal tokens" do
      assert McpProjection.project("alice", %{"arguments" => %{}}) ==
               {:error, :mcp_tool_name_missing}

      assert McpProjection.project("alice", %{"name" => ""}) == {:error, :mcp_tool_name_missing}
      assert McpProjection.project("alice", %{"name" => 7}) == {:error, :mcp_tool_name_missing}

      assert McpProjection.project("alice", %{"name" => "t", "arguments" => [1]}) ==
               {:error, :mcp_arguments_malformed}
    end
  end

  # ---------------------------------------------------------------- fences

  describe "fences and mediation primitives" do
    test "epoch, fencing, principal, deputy, envelope, registry, budget, fence vectors" do
      effect = F.effect()
      cert = F.cert(effect)
      env = %ResourceEnvelope{principal: "alice", effect_digest: effect.digest, budget: 4, generation: 5}

      assert PolicyEpoch.valid?(cert, 7)
      refute PolicyEpoch.valid?(cert, 8)
      assert RevocationEpoch.valid?(cert, 3)
      refute RevocationEpoch.valid?(cert, 2)

      assert FencingToken.valid?(cert, 5)
      assert FencingToken.valid?(cert, 4)
      refute FencingToken.valid?(cert, 6)

      assert Principal.preserved?(effect, cert, "alice")
      refute Principal.preserved?(effect, cert, "mallory")
      refute Principal.preserved?(effect, %{cert | principal: "mallory"}, "alice")

      assert ConfusedDeputy.refuse?("bob", "alice")
      refute ConfusedDeputy.refuse?("alice", "alice")

      assert ResourceEnvelope.bound?(env, effect, cert)
      refute ResourceEnvelope.bound?(%{env | principal: "bob"}, effect, cert)
      refute ResourceEnvelope.bound?(
               %{env | effect_digest: "sha512:" <> String.duplicate("0", 128)},
               effect,
               cert
             )
      refute ResourceEnvelope.bound?(%{env | generation: 9}, effect, cert)

      assert EffectorRegistry.fetch(effect, %{"files.write" => String}) == {:ok, String}
      assert EffectorRegistry.fetch(effect, %{"other" => String}) == {:error, :unknown_effector}

      assert ControlPlaneFence.clean?(%{"name" => "x", ok: 1})

      for key <- [:secret, :private_key, :access_token, :password, :credential, "password"] do
        refute ControlPlaneFence.clean?(%{key => "v"}), "forbidden key #{inspect(key)}"
      end

      parent = %{limit: 10, remaining: 10}
      assert {:ok, rest, child} = BudgetLedger.allocate(parent, 4)
      assert rest.remaining == 6
      assert child == %{limit: 4, remaining: 4}
      assert BudgetLedger.conserved?(parent, [child, %{limit: 6, remaining: 6}])
      refute BudgetLedger.conserved?(parent, [child, %{limit: 7, remaining: 7}])

      for n <- [11, -1, "4", nil] do
        assert BudgetLedger.allocate(parent, n) == {:error, :budget_exceeded}
      end
    end

    test "Certificate time conversion refuses lossy values" do
      assert Certificate.to_seconds(2_000) == {:ok, 2}
      assert Certificate.to_seconds(1_500) == {:error, :sub_second_time}
      assert Certificate.to_seconds(-1) == {:error, :bad_time}
      assert Certificate.to_seconds("1000") == {:error, :bad_time}
      assert Certificate.from_seconds(3) == 3_000

      cert = F.cert(F.effect())
      assert Certificate.window_seconds(cert) == {:ok, {1_000, 2_000}}

      assert Certificate.window_seconds(%{cert | expires_at_ms: 2_001}) ==
               {:error, :sub_second_time}

      assert Certificate.bound?(cert, F.effect())
      refute Certificate.bound?(
               %{cert | effect_digest: "sha512:" <> String.duplicate("0", 128)},
               F.effect()
             )
    end
  end

  # ---------------------------------------------------------------- certificate verifier

  describe "CertificateVerifier" do
    test "complete mediation refuses every unbound or out-of-fence certificate" do
      e = F.effect()
      c = F.cert(e)

      vectors = [
        {"policy epoch", c, F.ctx(%{policy_epoch: 8})},
        {"revocation epoch", c, F.ctx(%{revocation_epoch: 4})},
        {"fencing generation", %{c | generation: 4}, F.ctx()},
        {"cert principal", %{c | principal: "mallory"}, F.ctx()},
        {"ctx principal", c, F.ctx(%{principal: "mallory"})},
        {"effect digest", %{c | effect_digest: "sha512:" <> String.duplicate("0", 128)}, F.ctx()},
        {"audience", c, F.ctx(%{audience: "other.example"})},
        {"expired", c, F.ctx(%{now_ms: 2_000_000})},
        {"not yet valid", c, F.ctx(%{now_ms: 999_999})},
        {"short nonce", %{c | nonce: "short"}, F.ctx()}
      ]

      for {label, cert, ctx} <- vectors do
        assert CertificateVerifier.standings(cert, e, ctx) == {:error, :refused}, label
        assert CertificateVerifier.verify(cert, e, ctx) == {:error, :certificate_refused}, label
      end
    end

    test "signature-level standings after mediation passes" do
      e = F.effect()
      c = F.cert(e)
      sig = hd(c.signatures)

      vectors = [
        {"no signatures", %{c | signatures: []}, {:invalid, :no_signatures}},
        {"signature not binary", %{c | signatures: [%{sig | signature: nil}]},
         {:invalid, :bad_signature}},
        {"malformed entry", %{c | signatures: ["junk"]}, {:invalid, :malformed_signature}},
        {"sub-second window", %{c | not_before_ms: 1_000_500}, {:invalid, :malformed_certificate}},
        {"no registry in ctx", c, {:invalid, :no_registry}}
      ]

      for {label, cert, standing} <- vectors do
        expected = {:error, {:certificate_refused, [standing]}}

        assert CertificateVerifier.standings(cert, e, F.ctx()) == expected, label
        assert CertificateVerifier.verify(cert, e, F.ctx()) == {:error, :certificate_refused}, label
      end
    end

    test "RED WITNESS: swapping the bound effect digest flips mediation from pass to refuse" do
      e = F.effect()
      c = F.cert(e)
      other = PreparedEffect.new("alice", "files.write", "doc-2", %{"bytes" => 9})

      # bound certificate passes mediation and is stopped only at the signature layer
      assert {:error, {:certificate_refused, [{:invalid, :no_registry}]}} =
               CertificateVerifier.standings(c, e, F.ctx())

      # the same certificate presented for a different effect never reaches signatures
      assert CertificateVerifier.standings(c, other, F.ctx()) == {:error, :refused}
    end
  end

  # ---------------------------------------------------------------- wire

  describe "Wire strict certificate decoding" do
    test "round trip through JSON preserves the certificate" do
      cert = F.cert(F.effect())
      json = cert |> Wire.certificate() |> Jason.encode!()

      assert Certificate.decode(json) == {:ok, cert}
      assert Certificate.decode(Jason.decode!(json)) == {:ok, cert}
      assert Certificate.decode(json <> " \n\t\r") == {:ok, cert}

      [wire_sig] = Wire.certificate(cert)["signatures"]
      assert wire_sig["signature"] == Base.url_encode64(<<1, 2, 3, 4>>, padding: false)
    end

    test "duplicate keys and malformed documents are refused with typed tokens" do
      cert = F.cert(F.effect())
      json = cert |> Wire.certificate() |> Jason.encode!()
      dup = String.replace(json, "\"threshold\":1", "\"threshold\":1,\"threshold\":2")
      assert dup != json

      vectors = [
        {"top-level duplicate", "{\"a\":1,\"a\":2}", :duplicate_json_key},
        {"nested duplicate", "{\"x\":{\"b\":1,\"b\":2}}", :duplicate_json_key},
        {"duplicate inside certificate", dup, :duplicate_json_key},
        {"trailing garbage", json <> " x", :invalid_certificate_wire},
        {"unicode whitespace", json <> " " <> " ", :invalid_certificate_wire},
        {"array document", "[1]", :invalid_certificate_wire},
        {"not json", "nope", :invalid_certificate_wire},
        {"empty object", "{}", :invalid_certificate_wire}
      ]

      for {label, doc, token} <- vectors do
        assert Certificate.decode(doc) == {:error, token}, label
      end

      assert Certificate.decode(123) == {:error, :invalid_certificate_wire}

      bad_sig = put_in(Wire.certificate(cert), ["signatures"], [%{"signature" => "!!!"}])
      assert Wire.decode_certificate(bad_sig) == {:error, :invalid_certificate_wire}

      not_list = Map.put(Wire.certificate(cert), "signatures", "x")
      assert Wire.decode_certificate(not_list) == {:error, :invalid_certificate_wire}

      assert Wire.strict_json("{\"a\":1}") == {:ok, %{"a" => 1}}
    end
  end

  # ---------------------------------------------------------------- actuator profile

  describe "ActuatorProfile" do
    test "effect bytes are canonical, deterministic, and epoch-bound" do
      e = F.actuator_effect()
      assert {:ok, a} = ActuatorProfile.effect(e, 7)
      assert {:ok, b} = ActuatorProfile.effect(e, 7)
      assert {:ok, c} = ActuatorProfile.effect(e, 8)

      assert a == b
      assert a.digest != c.digest
      assert Jason.decode!(a.bytes) == a.map
      assert a.digest == Sa2aCrypto.SignedMessage.digest(a.bytes)
      assert a.map["policy_epoch"] == 7
      assert a.map["principal"] == "alice"
    end

    test "payload_profile refusals" do
      bad_keys = PreparedEffect.new("alice", "cap", "s", %{"effect_type" => "w"})
      extra = F.actuator_effect(%{"extra" => 1})
      map_subject = PreparedEffect.new("alice", "cap", %{"a" => 1}, %{})

      for {label, effect, epoch} <- [
            {"wrong keys", bad_keys, 1},
            {"extra key", extra, 1},
            {"non-binary subject", map_subject, 1},
            {"negative epoch", F.actuator_effect(), -1},
            {"non-integer epoch", F.actuator_effect(), "7"}
          ] do
        assert ActuatorProfile.effect(effect, epoch) == {:error, :payload_profile}, label
      end

      assert ActuatorProfile.effect(:nope, 1) == {:error, :payload_profile}
    end

    test "certificate_json renders seconds and base64url signatures, refusing lossy certificates" do
      cert = F.cert(F.effect())
      assert {:ok, json} = ActuatorProfile.certificate_json(cert)
      decoded = Jason.decode!(json)
      assert decoded["not_before"] == 1_000
      assert decoded["expires"] == 2_000
      assert decoded["principal"] == "alice"
      [sig] = decoded["signatures"]
      assert sig["kid"] == "k1"
      assert sig["signature"] == Base.url_encode64(<<1, 2, 3, 4>>, padding: false)

      assert ActuatorProfile.certificate_json(%{cert | expires_at_ms: 2_001}) ==
               {:error, :sub_second_time}

      no_kid = %{cert | signatures: [%{signature: <<1>>, alg: "ML-DSA-87", nonce: "n"}]}
      assert ActuatorProfile.certificate_json(no_kid) == {:error, :malformed_certificate}
      assert ActuatorProfile.certificate_json(%{cert | signatures: []}) ==
               {:error, :malformed_certificate}
    end

    test "certificate_from_authority refuses malformed replies" do
      for reply <- [
            %{},
            %{"envelope" => %{}, "message" => "x"},
            %{"envelope" => "s", "message" => 1},
            %{"envelope" => %{"v" => 1}, "message" => "!!!"}
          ] do
        assert ActuatorProfile.certificate_from_authority(reply) == {:error, :malformed_certificate},
               inspect(reply)
      end
    end
  end

  # ---------------------------------------------------------------- claim stores

  describe "claim stores" do
    test "MemoryClaimStore: one claim per digest, completion is final" do
      start_supervised!(%{
        id: MemoryClaimStore,
        start: {MemoryClaimStore, :start_link, []}
      })

      assert MemoryClaimStore.claim("m1", 1) == :ok
      assert MemoryClaimStore.claim("m1", 2) == {:error, :already_claimed}
      assert MemoryClaimStore.complete("m1", :r1) == :ok
      assert MemoryClaimStore.complete("m1", :r2) == {:error, {:already_complete, :r1}}
      assert MemoryClaimStore.claim("m1", 3) == {:error, :already_claimed}
      assert MemoryClaimStore.complete("unclaimed", :r) == {:error, :not_claim_owner}
    end

    test "ClaimStoreETS: claim, completion ownership, and finality" do
      s = start_store(:c17_claims_basic)

      assert ClaimStoreETS.claim(s, "d1", 1) == :ok
      assert ClaimStoreETS.claim(s, "d1", 1) == {:error, :already_claimed}
      assert ClaimStoreETS.claim(s, "d1", 2) == {:error, :stale_generation}

      stranger = Task.async(fn -> ClaimStoreETS.complete(s, "d1", :intruder) end)
      assert Task.await(stranger) == {:error, :not_claim_owner}
      assert ClaimStoreETS.complete(s, "never-claimed", :r) == {:error, :not_claim_owner}

      assert ClaimStoreETS.complete(s, "d1", :done) == :ok
      assert ClaimStoreETS.complete(s, "d1", :again) == {:error, :already_complete}
      assert ClaimStoreETS.claim(s, "d1", 9) == {:error, {:already_complete, :done}}
    end

    test "ClaimStoreETS: owner death releases the claim; reclaim needs a higher generation" do
      s = start_store(:c17_claims_release)

      claim_and_exit(s, "d1", 2)
      await(fn -> released?(s, "d1") end)

      assert ClaimStoreETS.claim(s, "d1", 2) == {:error, :stale_generation}
      assert ClaimStoreETS.claim(s, "d1", 1) == {:error, :stale_generation}
      assert ClaimStoreETS.claim(s, "d1", 3) == :ok
      assert ClaimStoreETS.claim(s, "d1", 3) == {:error, :already_claimed}
      assert ClaimStoreETS.claim(s, "d1", 2) == {:error, :stale_generation}
    end

    test "ClaimStoreETS: eviction raises the generation floor for fresh digests" do
      s = start_store(:c17_claims_evict, max_entries: 1)

      claim_and_exit(s, "d1", 5)
      await(fn -> released?(s, "d1") end)
      claim_and_exit(s, "d2", 3)
      await(fn -> entry(s, "d1") == [] end)

      assert ClaimStoreETS.claim(s, "d9", 5) == {:error, :stale_generation}
      assert ClaimStoreETS.claim(s, "d1", 4) == {:error, :stale_generation}
      assert ClaimStoreETS.claim(s, "d9", 6) == :ok
      # the surviving tombstone still allows a strictly higher generation
      assert ClaimStoreETS.claim(s, "d2", 4) == :ok
    end

    test "RED WITNESS: a second claim of one digest is refused and leaves the first owner intact" do
      s = start_store(:c17_claims_red)
      assert ClaimStoreETS.claim(s, "dup", 1) == :ok
      before = entry(s, "dup")

      other = Task.async(fn -> ClaimStoreETS.claim(s, "dup", 1) end)
      assert Task.await(other) == {:error, :already_claimed}

      assert entry(s, "dup") == before
      assert ClaimStoreETS.complete(s, "dup", :mine) == :ok
    end
  end

  # ---------------------------------------------------------------- policy evidence

  describe "PolicyEvidence" do
    test "SARC request carries subject, action, resource and fences" do
      req = request()
      assert {:ok, sarc} = PolicyEvidence.sarc_request(req)
      assert sarc["subject"] == %{"type" => "principal", "id" => "alice"}
      assert sarc["action"] == %{"name" => "files.write"}
      assert sarc["resource"]["id"] == req.effect_digest
      assert sarc["resource"]["properties"] == %{"subject" => "doc-1"}

      assert sarc["context"] == %{
               "effect_digest" => req.effect_digest,
               "policy_epoch" => 7,
               "revocation_epoch" => 3,
               "generation" => 5,
               "audience" => F.audience()
             }
    end

    test "from_response binds decisions and refuses malformed ones" do
      req = request()
      pdp = "https://pdp.example"

      assert {:ok, allow} = PolicyEvidence.from_response(req, %{"decision" => true}, pdp, @metadata)
      assert {:ok, deny} = PolicyEvidence.from_response(req, %{"decision" => false}, pdp, @metadata)
      assert allow.decision == :allow
      assert deny.decision == :deny
      assert allow.digest != deny.digest
      assert PolicyEvidence.binds?(allow, req, expected_pdp: pdp, now: 1_500)
      refute PolicyEvidence.grants_do_authority?(allow)

      other = request(PreparedEffect.new("alice", "files.write", "doc-2", %{}))
      refute PolicyEvidence.binds?(allow, other, expected_pdp: pdp, now: 1_500)
      refute PolicyEvidence.binds?(allow, %{req | generation: 6}, expected_pdp: pdp, now: 1_500)
      refute PolicyEvidence.binds?(allow, %{req | principal: "bob"}, expected_pdp: pdp, now: 1_500)

      for body <- [%{"decision" => "true"}, %{"decision" => 1}, %{}] do
        assert PolicyEvidence.from_response(req, body, pdp, @metadata) ==
                 {:error, :decision_malformed},
               inspect(body)
      end
    end

    test "metadata binding refusals" do
      assert PolicyEvidence.validate_metadata(@metadata, "https://pdp.example") == :ok

      assert PolicyEvidence.validate_metadata(@metadata, "https://evil.example") ==
               {:error, :pdp_mismatch}

      http = %{@metadata | "policy_decision_point" => "http://pdp.example"}
      assert PolicyEvidence.validate_metadata(http, "http://pdp.example") == {:error, :pdp_not_https}

      plain_endpoint = Map.put(@metadata, "access_evaluation_endpoint", "http://pdp.example/e")

      assert PolicyEvidence.validate_metadata(plain_endpoint, "https://pdp.example") ==
               {:error, :pdp_endpoint_not_https}
    end

    test "PdpClient over the real Req plug adapter" do
      req = request()
      pdp = "https://pdp.example"

      assert {:ok, %PolicyEvidence{decision: :allow} = ev} =
               PdpClient.evidence(req, pdp, plug: {F.PdpPlug, decision: true})

      assert PolicyEvidence.binds?(ev, req, expected_pdp: pdp, now: 1_500)

      assert {:ok, %PolicyEvidence{decision: :deny}} =
               PdpClient.evidence(req, pdp, plug: {F.PdpPlug, decision: false})

      vectors = [
        {[plug: {F.PdpPlug, decision: "yes"}], pdp, :decision_malformed},
        {[plug: {F.PdpPlug, pdp: "https://other.example"}], pdp, :pdp_mismatch},
        {[plug: {F.PdpPlug, endpoint: "http://pdp.example/e"}], pdp, :pdp_endpoint_not_https},
        {[], "http://pdp.example", :pdp_not_https},
        {[], "https://127.0.0.1:1", {:c2_endpoint_refused, :refused_webhook_port}}
      ]

      for {opts, url, token} <- vectors do
        assert PdpClient.evidence(req, url, opts) == {:error, token}, "vector #{inspect(token)}"
      end
    end
  end

  # ---------------------------------------------------------------- authority service

  describe "AuthorityService admission" do
    test "admits a request that matches the current fences" do
      assert {:ok, %AuthorityResponse{decision: :admit, certificate: %Certificate{} = c}} =
               AuthorityService.authorize(
                 F.IssuingPolicy,
                 request(),
                 F.ctx(%{policy_evidence_required: false})
               )

      assert c.effect_digest == F.effect().digest
    end

    test "typed refusals leave no certificate" do
      req = request()

      vectors = [
        {"stale generation", req, F.ctx(%{generation: 6}), :stale_fence},
        {"stale policy epoch", req, F.ctx(%{policy_epoch: 8}), :stale_fence},
        {"stale revocation epoch", req, F.ctx(%{revocation_epoch: 4}), :stale_fence},
        {"principal mismatch", %{req | principal: "mallory"}, F.ctx(), :principal_mismatch},
        {"policy refusal", req,
         F.ctx(%{policy_admit: {:error, :over_budget}, policy_evidence_required: false}),
         :over_budget},
        {"evidence missing", req, F.ctx(%{policy_evidence_required: true}),
         :policy_evidence_missing}
      ]

      for {label, r, ctx, reason} <- vectors do
        result = AuthorityService.authorize(F.IssuingPolicy, r, ctx)
        assert refusal_reason(result) == reason, label
        assert {:ok, %AuthorityResponse{certificate: nil}} = result
      end
    end

    test "policy evidence is required to be an allow bound to this exact request" do
      req = request()
      pdp = "https://pdp.example"

      {:ok, allow} = PolicyEvidence.from_response(req, %{"decision" => true}, pdp, @metadata)
      {:ok, deny} = PolicyEvidence.from_response(req, %{"decision" => false}, pdp, @metadata)
      other = request(PreparedEffect.new("alice", "files.write", "doc-2", %{}))
      {:ok, foreign} = PolicyEvidence.from_response(other, %{"decision" => true}, pdp, @metadata)

      base = F.ctx(%{policy_evidence_required: true, expected_pdp: pdp})

      assert {:ok, %AuthorityResponse{decision: :admit}} =
               AuthorityService.authorize(F.IssuingPolicy, req, Map.put(base, :policy_evidence, allow))

      assert refusal_reason(
               AuthorityService.authorize(F.IssuingPolicy, req, Map.put(base, :policy_evidence, deny))
             ) == :policy_evidence_missing

      assert refusal_reason(
               AuthorityService.authorize(F.IssuingPolicy, req, Map.put(base, :policy_evidence, foreign))
             ) == :policy_evidence_mismatch
    end
  end

  # ---------------------------------------------------------------- pipeline

  describe "ActuationPipeline" do
    test "admit then execute returns the actuator receipt bound to the effect" do
      effect = F.effect()

      assert {:ok, %{"state" => "executed", "effect_digest" => digest}} =
               ActuationPipeline.execute(effect, F.ctx(), F.AdmittingAuthority, F.ExecutingActuator)

      assert digest == effect.digest
      assert_received {:actuated, ^digest, ^digest}
    end

    test "authority refusal and transport failures never reach the actuator" do
      assert ActuationPipeline.execute(F.effect(), F.ctx(), F.RefusingAuthority, F.ExecutingActuator) ==
               {:error, {:authority_refused, "policy_denied"}}

      assert ActuationPipeline.execute(F.effect(), F.ctx(), F.UnreachableAuthority, F.ExecutingActuator) ==
               {:error, :authority_transport_refused}

      refute_received {:actuated, _, _}
    end

    test "actuator refusal is surfaced verbatim" do
      assert ActuationPipeline.execute(F.effect(), F.ctx(), F.AdmittingAuthority, F.RefusingActuator) ==
               {:error, {:actuator_refused, "stale_generation"}}
    end

    test "client dispatch wrappers call the named implementation" do
      req = request()
      assert {:ok, %AuthorityResponse{decision: :admit}} =
               AuthorityClient.authorize(F.AdmittingAuthority, req, F.ctx())

      cert = F.cert(F.effect())

      assert {:error, {:actuator_refused, "stale_generation"}} =
               ActuatorClient.execute(F.RefusingActuator, F.effect(), cert, F.ctx())
    end

    test "default remote clients refuse missing and non-https endpoints before any I/O" do
      assert ActuationPipeline.execute(F.effect(), F.ctx()) ==
               {:error, {:missing_c2_endpoint, :authority_endpoint}}

      assert ActuationPipeline.execute(F.effect(), F.ctx(%{authority_endpoint: "http://a.example"})) ==
               {:error, {:c2_endpoint_not_https, :authority_endpoint}}

      assert ActuationPipeline.execute(F.effect(), F.ctx(), F.AdmittingAuthority) ==
               {:error, {:missing_c2_endpoint, :actuator_endpoint}}

      cert = F.cert(F.effect())

      assert ActuatorClient.Remote.execute(F.effect(), cert, F.ctx(%{actuator_endpoint: "http://x"})) ==
               {:error, {:c2_endpoint_not_https, :actuator_endpoint}}
    end

    test "loopback endpoints are refused by egress policy outside the test-plug seam" do
      cert = F.cert(F.effect())

      assert {:error, {:c2_endpoint_refused, _code}} =
               AuthorityClient.Remote.authorize(
                 request(),
                 F.ctx(%{authority_endpoint: "https://127.0.0.1/issue"})
               )

      assert {:error, {:c2_endpoint_refused, _code}} =
               ActuatorClient.Remote.execute(
                 F.effect(),
                 cert,
                 F.ctx(%{actuator_endpoint: "https://127.0.0.1/execute"})
               )
    end
  end

  # ---------------------------------------------------------------- remote clients (plug adapter)

  describe "remote clients through the Req plug seam" do
    test "RemoteOptions only ever lets :plug through, and base always wins" do
      assert RemoteOptions.allowed() == [:plug]

      built =
        RemoteOptions.build(
          [url: "https://x", receive_timeout: 5],
          %{c2_req_options: [url: "http://evil", receive_timeout: 1, plug: F.RemotePlug, retry: true]}
        )

      assert Keyword.get(built, :url) == "https://x"
      assert Keyword.get(built, :receive_timeout) == 5
      assert Keyword.get(built, :plug) == F.RemotePlug
      refute Keyword.has_key?(built, :retry)
      assert RemoteOptions.build([url: "https://x"], %{}) == [url: "https://x"]
    end

    test "AuthorityClient.Remote decodes admit, refuse, and refuses everything else" do
      cert = F.cert(F.effect())
      admit = %{"decision" => "admit", "certificate" => Wire.certificate(cert)}

      assert {:ok, %AuthorityResponse{decision: :admit, certificate: decoded}} =
               AuthorityClient.Remote.authorize(request(), authority_ctx(status: 200, body: admit))

      assert decoded == cert

      assert {:ok, %AuthorityResponse{decision: :refuse, reason: "policy_denied"}} =
               AuthorityClient.Remote.authorize(
                 request(),
                 authority_ctx(status: 403, body: %{"decision" => "refuse", "reason" => "policy_denied"})
               )

      assert AuthorityClient.Remote.authorize(request(), authority_ctx(status: 500, body: "oops")) ==
               {:error, :authority_transport_refused}

      assert AuthorityClient.Remote.authorize(
               request(),
               authority_ctx(status: 200, body: %{"decision" => "admit", "certificate" => %{}})
             ) == {:error, :invalid_certificate_wire}
    end

    test "ActuatorClient.Remote maps receipts and refusals, echoing the exact effect digest" do
      effect = F.effect()
      cert = F.cert(effect)

      assert {:ok, %{"state" => "executed", "echo" => echo}} =
               ActuatorClient.Remote.execute(
                 effect,
                 cert,
                 actuator_ctx(status: 200, body: %{"state" => "executed"})
               )

      assert echo == effect.digest

      assert {:error, {:unknown_outcome, %{"state" => "unknown_outcome"}}} =
               ActuatorClient.Remote.execute(
                 effect,
                 cert,
                 actuator_ctx(status: 504, body: %{"state" => "unknown_outcome"})
               )

      assert ActuatorClient.Remote.execute(
               effect,
               cert,
               actuator_ctx(status: 403, body: %{"refusal" => "stale_generation"})
             ) == {:error, {:actuator_refused, "stale_generation"}}

      assert ActuatorClient.Remote.execute(effect, cert, actuator_ctx(status: 500, body: "boom")) ==
               {:error, :actuator_transport_refused}
    end
  end

  # ---------------------------------------------------------------- transport + framed clients

  describe "L07 transport" do
    test "refuses unreachable sockets and invalid TLS configuration" do
      opts = [:binary, packet: :raw, active: false]

      assert Transport.connect(nil, %{}, opts, 1_000) == {:error, :connect_failed}
      assert Transport.connect("/tmp/c17_absent.sock", %{}, opts, 1_000) == {:error, :connect_failed}

      invalid = [
        %{host: "h"},
        %{host: "h", port: 443},
        %{host: "h", port: 443, cacerts: [<<1>>]},
        %{host: "h", port: 443, cacerts: [:not_der], cert: <<1>>, key: {:RSAPrivateKey, <<1>>}},
        %{host: "", port: 443, cacerts: [<<1>>], cert: <<1>>, key: {:RSAPrivateKey, <<1>>}},
        %{host: "h", port: 443, server_name: "", cacerts: [<<1>>], cert: <<1>>, key: {:RSAPrivateKey, <<1>>}}
      ]

      for cfg <- invalid do
        assert Transport.connect("/unused", %{c2_tls: cfg}, opts, 1_000) ==
                 {:error, :c2_tls_config_invalid},
               inspect(cfg)
      end
    end
  end

  describe "framed clients against a real unix-socket listener" do
    test "ApproveClient submits the approve op and maps the verdict" do
      approval = %{"envelope" => %{"kid" => "k"}, "message" => "bXNn"}

      path = socket_server(%{"ok" => true})
      ctx = %{authority_socket: path}
      digest = "sha512:" <> String.duplicate("0", 128)
      assert ApproveClient.submit(ctx, "bob", digest, 4, approval) == :ok

      assert %{
               "op" => "approve",
               "approver" => "bob",
               "effect_digest" => ^digest,
               "generation" => 4,
               "approval" => ^approval
             } = frame_json()

      path2 = socket_server(%{"ok" => false, "refusal" => "duplicate_approval"})

      assert ApproveClient.submit(%{authority_socket: path2}, "bob", digest, 4, approval) ==
               {:error, {:refused, "duplicate_approval"}}

      path3 = socket_server("not json")

      assert ApproveClient.submit(%{authority_socket: path3}, "bob", digest, 4, approval) ==
               {:error, :authority_transport_refused}
    end

    test "ApproveClient refuses malformed requests and missing or invalid endpoints" do
      approval = %{"envelope" => %{}, "message" => "x"}
      assert ApproveClient.submit(%{}, "", "d", 1, approval) == {:error, :malformed_request}
      assert ApproveClient.submit(%{}, "bob", "d", -1, approval) == {:error, :malformed_request}
      assert ApproveClient.submit(%{}, "bob", "d", 1, approval) ==
               {:error, {:missing_c2_endpoint, :authority_socket}}

      assert ApproveClient.submit(%{authority_socket: "/tmp/c17_absent.sock"}, "bob", "d", 1, approval) ==
               {:error, :authority_transport_refused}

      assert ApproveClient.submit(%{c2_tls: %{host: "h"}}, "bob", "d", 1, approval) ==
               {:error, :authority_transport_refused}
    end

    test "AuthorityClient.Framed sends the issue op over the actuator-profile bytes" do
      effect = F.actuator_effect()
      req = request(effect)
      assert {:ok, eff} = ActuatorProfile.effect(effect, 7)

      path = socket_server(%{"ok" => false, "refusal" => "class_denied"})

      assert {:ok, %AuthorityResponse{decision: :refuse, reason: "class_denied"}} =
               AuthorityClient.Framed.authorize(req, F.ctx(%{authority_socket: path}))

      frame = frame_json()
      assert frame["op"] == "issue"
      assert frame["effect_digest"] == eff.digest
      assert Base.url_decode64!(frame["effect"], padding: false) == eff.bytes
      assert frame["audience"] == F.audience()
      assert frame["generation"] == 5
      assert frame["approvals"] == []

      path2 = socket_server("garbage")

      assert AuthorityClient.Framed.authorize(req, F.ctx(%{authority_socket: path2})) ==
               {:error, :authority_transport_refused}
    end

    test "AuthorityClient.Framed refuses before connecting on bad profile or missing socket" do
      assert AuthorityClient.Framed.authorize(request(), F.ctx(%{authority_socket: "/tmp/c17_absent.sock"})) ==
               {:error, :payload_profile}

      assert AuthorityClient.Framed.authorize(request(F.actuator_effect()), F.ctx()) ==
               {:error, {:missing_c2_endpoint, :authority_socket}}

      assert AuthorityClient.Framed.authorize(
               request(F.actuator_effect()),
               F.ctx(%{authority_socket: "/tmp/c17_absent.sock"})
             ) == {:error, :authority_transport_refused}
    end

    test "ActuatorClient.Framed binds the certificate to the exact bytes it sends" do
      effect = F.actuator_effect()
      assert {:ok, eff} = ActuatorProfile.effect(effect, 7)
      cert = F.cert(effect, %{effect_digest: eff.digest})

      path = socket_server(%{"ok" => true, "status" => "performed", "evidence" => %{"k" => 1}})
      ctx = F.ctx(%{actuator_socket: path})

      assert ActuatorClient.Framed.execute(effect, cert, ctx) ==
               {:ok,
                %{
                  "state" => "executed",
                  "status" => "performed",
                  "effect_digest" => eff.digest,
                  "evidence" => %{"k" => 1}
                }}

      frame = frame_json()
      assert frame["op"] == "execute"
      assert Base.url_decode64!(frame["effect"], padding: false) == eff.bytes
      assert {:ok, cert_json} = ActuatorProfile.certificate_json(cert)
      assert Base.url_decode64!(frame["certificate"], padding: false) == cert_json

      path2 = socket_server(%{"ok" => false, "refusal" => "replayed_nonce"})

      assert ActuatorClient.Framed.execute(effect, cert, F.ctx(%{actuator_socket: path2})) ==
               {:error, {:actuator_refused, "replayed_nonce"}}

      path3 = socket_server(%{"ok" => true})

      assert ActuatorClient.Framed.execute(effect, cert, F.ctx(%{actuator_socket: path3})) ==
               {:error, :actuator_transport_refused}
    end

    test "ActuatorClient.Framed refuses a digest mismatch and missing socket before sending" do
      effect = F.actuator_effect()
      stale = F.cert(effect)
      ctx = F.ctx(%{actuator_socket: "/tmp/c17_absent.sock"})

      assert ActuatorClient.Framed.execute(effect, stale, ctx) == {:error, :effect_digest_mismatch}

      assert ActuatorClient.Framed.execute(effect, stale, F.ctx()) ==
               {:error, {:missing_c2_endpoint, :actuator_socket}}

      assert {:ok, eff} = ActuatorProfile.effect(effect, 7)
      bound = F.cert(effect, %{effect_digest: eff.digest})

      assert ActuatorClient.Framed.execute(effect, bound, ctx) ==
               {:error, :actuator_transport_refused}
    end
  end

  # ---------------------------------------------------------------- Actuation.Engine & Adapter.Noop SHA-512 ABI v2

  describe "Actuation.Engine and Adapter.Noop ABI v2 SHA-512 receipts" do
    alias AshA2A.Actuation.{Adapter, Engine, Ticket}
    alias AshA2A.Attestation.Key

    defp mint_test_ticket(overrides \\ %{}) do
      fields =
        Map.merge(
          %{
            action_iri: "urn:ash_a2a:court:17:actuate",
            payload: %{target: "ledger", cents: 500},
            issued_by: "did:example:principal-17",
            correlation: %{run_id: "c17-run", step_ref: 1}
          },
          overrides
        )

      Ticket.Mint.ticket(fields, issued_at: 1_700_000_000)
    end

    defp attested_context(nonce) do
      now = 1_700_000_100
      key = Key.generate()
      token = Key.sign(%{"nonce" => nonce, "issued_at" => now}, key)
      {%{attestation: {token, nonce}}, [key: key, now: now]}
    end

    test "Engine.settle/3 records a 135-char ABI v2 sha512: receipt_digest (never sha256)" do
      ticket = mint_test_ticket()
      receipt = %{status: "settled", amount_cents: 500}

      assert {:ok, ledger} = Engine.settle(%{}, ticket, receipt)
      assert {:ok, %Engine.Settlement{} = record} = Engine.settlement(ledger, ticket)

      assert byte_size(record.receipt_digest) == 135
      assert String.starts_with?(record.receipt_digest, "sha512:")
      assert Regex.match?(~r/\Asha512:[0-9a-f]{128}\z/, record.receipt_digest)
      assert Engine.valid_receipt_digest?(record.receipt_digest)
      assert Engine.verify_receipt_digest(record) == :ok

      expected =
        "sha512:" <>
          (receipt
           |> :erlang.term_to_binary([:deterministic])
           |> then(&:crypto.hash(:sha512, &1))
           |> Base.encode16(case: :lower))

      assert record.receipt_digest == expected
      assert Engine.settle(ledger, ticket, receipt) == {:refused, :already_settled}
    end

    test "Adapter.Noop.execute/2 and Engine.submit/3 emit and settle 135-char ABI v2 sha512: digests" do
      ticket = mint_test_ticket()
      nonce = "c17-actuation-nonce-1"

      assert {:ok, %{adapter: Adapter.Noop, receipt_digest: noop_digest, settled: false}} =
               Adapter.Noop.execute(ticket, %{adapter_nonce: nonce})

      assert byte_size(noop_digest) == 135
      assert Regex.match?(~r/\Asha512:[0-9a-f]{128}\z/, noop_digest)
      assert Engine.valid_receipt_digest?(noop_digest)

      {actor_ctx, att_opts} = attested_context(nonce)

      assert {:ok, submitted_receipt, ledger} =
               Engine.submit(ticket, actor_ctx,
                 adapter: Adapter.Noop,
                 attestation_opts: att_opts,
                 authorizer: fn _t, _ctx -> {:ok, %{role: :court_17}} end
               )

      assert byte_size(submitted_receipt.receipt_digest) == 135
      assert Regex.match?(~r/\Asha512:[0-9a-f]{128}\z/, submitted_receipt.receipt_digest)
      assert {:ok, %Engine.Settlement{} = record} = Engine.settlement(ledger, ticket)
      assert byte_size(record.receipt_digest) == 135
      assert Regex.match?(~r/\Asha512:[0-9a-f]{128}\z/, record.receipt_digest)
      assert Engine.verify_receipt_digest(record) == :ok
    end

    test "RED WITNESS: tampered ticket is refused fail-closed in settle/3 and submit/3" do
      ticket = mint_test_ticket()
      tampered = %{ticket | payload: %{target: "ledger", cents: 999_999}}
      {actor_ctx, att_opts} = attested_context("c17-tamper-nonce")

      assert Engine.settle(%{}, tampered, %{status: "settled"}) == {:refused, :tampered_ticket}

      assert Engine.submit(tampered, actor_ctx,
               adapter: Adapter.Noop,
               attestation_opts: att_opts,
               authorizer: fn _t, _ctx -> {:ok, %{role: :court_17}} end
             ) == {:refused, :tampered_ticket}
    end

    test "RED WITNESS: non-SHA-512, legacy SHA-256, and tampered receipt digests are refused fail-closed" do
      ticket = mint_test_ticket()
      sha256_raw = :crypto.hash(:sha256, "receipt") |> Base.encode16(case: :lower)
      {actor_ctx, att_opts} = attested_context("c17-bad-digest-nonce")

      bad_digests = [
        sha256_raw,
        "sha256:" <> sha256_raw,
        "sha384:" <> String.duplicate("a", 96),
        "sha512:" <> sha256_raw,
        "sha512:" <> String.duplicate("A", 128),
        "sha512:" <> String.duplicate("z", 128),
        nil,
        123
      ]

      for bad <- bad_digests do
        refute Engine.valid_receipt_digest?(bad), inspect(bad)
        assert Engine.verify_receipt_digest(bad) == {:refused, :invalid_receipt_digest}

        assert Engine.settle(%{}, ticket, %{receipt_digest: bad}) ==
                 {:refused, :invalid_receipt_digest}

        assert Engine.settle(%{}, ticket, %{"receipt_digest" => bad}) ==
                 {:refused, :invalid_receipt_digest}

        assert Engine.submit(ticket, actor_ctx,
                 adapter: fn _t, _ctx -> {:ok, %{receipt_digest: bad}} end,
                 attestation_opts: att_opts,
                 authorizer: fn _t, _ctx -> {:ok, %{role: :court_17}} end
               ) == {:refused, {:settlement_failed, :invalid_receipt_digest, :effect_ran}}
      end

      assert {:ok, ledger} = Engine.settle(%{}, ticket, %{status: "settled"})
      assert {:ok, %Engine.Settlement{} = record} = Engine.settlement(ledger, ticket)

      mutated_digest =
        if String.ends_with?(record.receipt_digest, "0"),
          do: String.slice(record.receipt_digest, 0, 134) <> "1",
          else: String.slice(record.receipt_digest, 0, 134) <> "0"

      assert Engine.verify_receipt_digest(%{record | receipt_digest: sha256_raw}) ==
               {:refused, :invalid_receipt_digest}

      assert Engine.verify_receipt_digest(%{record | receipt_digest: mutated_digest}) ==
               {:refused, :invalid_receipt_digest}
    end
  end
end
