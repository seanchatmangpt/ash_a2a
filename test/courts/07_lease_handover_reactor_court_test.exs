# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.LeaseHandoverReactorStore do
  @moduledoc false
  # Real, hand-written task-store interface implementation (Agent-backed map).
  def start, do: Agent.start_link(fn -> %{} end)

  def get(agent, id) do
    case Agent.get(agent, &Map.get(&1, id)) do
      nil -> {:error, :not_found}
      task -> {:ok, task}
    end
  end

  def put(agent, task), do: Agent.update(agent, &Map.put(&1, task.id, task))
end

defmodule AshA2A.Courts.LeaseHandoverReactorCourt do
  @moduledoc """
  Court C07: signed-lease integrity, single-use consumption, bounded broker
  renewal, and handover refusal of terminal tasks. Real modules, real Ed25519,
  real in-memory broker process; final state asserted, explicit instants only.
  """

  use ExUnit.Case, async: false

  alias AshA2A.{Authority, Identity}
  alias AshA2A.Authority.Broker.InMemory
  alias AshA2A.Authority.Lease
  alias AshA2A.Cluster.{Checkpoint, Handover}
  alias AshA2A.Courts.LeaseHandoverReactorStore, as: Store
  alias AshA2A.Protocol.Task, as: A2ATask
  alias AshA2A.{Actuation, Command, Receipt}
  alias AshA2A.Authority.Broker.Ekv
  alias AshA2A.Authority.{ClearingGate, Decision, GraphPin, Grant, PEP, Source}
  alias AshA2A.Courts.Fixtures.C07, as: Fx
  alias AshA2A.ReceiptStore.Memory, as: ReceiptMemory

  @claim_key "a2a.cluster.claim"

  @digest "sha512:" <> String.duplicate("ab", 64)
  @other_digest "sha512:" <> String.duplicate("cd", 64)
  @plan "sha512:" <> (:crypto.hash(:sha512, "plan-under-test") |> Base.encode16(case: :lower))

  # ---- Decision vectors: {label, mutations, expected code} ----
  @decision_vectors [
    {"bound change admitted", [], :authority_admitted},
    {"attested observe needs no authority",
     [{:put, "consequence", "observe"}, {:put, "capability_consequence", "observe"},
      {:put, "authority", nil}], :authority_admitted},
    {"external_do bound admitted",
     [{:put, "consequence", "external_do"}, {:put, "capability_consequence", "external_do"}],
     :authority_admitted},
    {"unexpired authority admitted", [{:auth, "expires_at", :future}], :authority_admitted},
    {"unattested observe is not taken on the request's word",
     [{:put, "consequence", "observe"}, {:put, "capability_consequence", nil}],
     :consequence_unattested},
    {"declared observe contradicts attested change", [{:put, "consequence", "observe"}],
     :consequence_unattested},
    {"declared change contradicts attested external_do",
     [{:put, "capability_consequence", "external_do"}], :consequence_unattested},
    {"unknown consequence is unclassified",
     [{:put, "consequence", "unknown"}, {:put, "capability_consequence", "unknown"}],
     :consequence_unclassified},
    {"blank consequence is unclassified", [{:put, "consequence", "  "}],
     :consequence_unclassified},
    {"absent consequence is unclassified", [{:del, "consequence"}], :consequence_unclassified},
    {"absent principal", [{:del, "principal"}], :envelope_incomplete},
    {"blank principal", [{:put, "principal", "   "}], :envelope_incomplete},
    {"absent capability_id", [{:del, "capability_id"}], :envelope_incomplete},
    {"change without authority", [{:put, "authority", nil}], :authority_required},
    {"authority bound to another subject", [{:auth, "subject", "principal:other"}],
     :authority_mismatch},
    {"authority bound to another capability", [{:auth, "capability_id", "cap:other"}],
     :authority_mismatch},
    {"authority with absent subject never binds", [{:auth, "subject", nil}],
     :authority_mismatch},
    {"authority with blank capability never binds", [{:auth, "capability_id", " "}],
     :authority_mismatch},
    {"authority that is not a map", [{:put, "authority", "str"}], :authority_mismatch},
    {"expired authority", [{:auth, "expires_at", :past}], :authority_mismatch},
    {"unparseable expiry fails closed", [{:auth, "expires_at", "garbage"}],
     :authority_mismatch},
    {"absent evaluated_at is unjudgeable", [{:put, "evaluated_at", nil}], :authority_mismatch},
    {"unparseable evaluated_at is unjudgeable", [{:put, "evaluated_at", "not-a-time"}],
     :authority_mismatch},
    {"evaluated_at past expiry closes the gate",
     [{:auth, "expires_at", :future}, {:put, "evaluated_at", :far_future}],
     :authority_mismatch},
    {"unrecognized envelope version", [{:put, "envelope_version", "other/9"}],
     :decision_envelope_unrecognized}
  ]

  # ---- PEP vectors: {label, actor, scope, opts, expected reason} ----
  @pep_vectors [
    {"source raises", "a", "a2a:x", [source: Fx.RaisingSource], :source_raised},
    {"source throws", "a", "a2a:x", [source: Fx.ThrowingSource], :source_threw},
    {"source exits", "a", "a2a:x", [source: Fx.ExitingSource], :source_exited},
    {"unloaded source module", "a", "a2a:x", [source: Does.Not.Exist.C07], :source_raised},
    {"garbage return", "a", "a2a:x", [source: Fx.GarbageSource], :invalid_source_return},
    {"deny with reason", "a", "a2a:x", [source: Fx.DenyingSource], :source_deny},
    {"bare deny", "a", "a2a:x", [source: Fx.BareDenySource], :source_deny},
    {"source nil", "a", "a2a:x", [source: nil], :invalid_source},
    {"source string", "a", "a2a:x", [source: "str"], :invalid_source},
    {"source 1-tuple", "a", "a2a:x", [source: {Fx.RaisingSource}], :invalid_source},
    {"source non-list opts", "a", "a2a:x", [source: {Fx.ExtraSource, :nope}], :invalid_source},
    {"source integer", "a", "a2a:x", [source: 42], :invalid_source},
    {"source list", "a", "a2a:x", [source: [Fx.ExtraSource]], :invalid_source},
    {"opts not a list", "a", "a2a:x", :bad, :invalid_opts},
    {"nil actor", nil, "a2a:x", [source: Fx.ExtraSource], :invalid_actor_id},
    {"empty actor", "", "a2a:x", [source: Fx.ExtraSource], :invalid_actor_id},
    {"empty scope", "a", "", [source: Fx.ExtraSource], :invalid_scope},
    {"integer scope", "a", 42, [source: Fx.ExtraSource], :invalid_scope},
    {"struct scope", "a", %URI{}, [source: Fx.ExtraSource], :invalid_scope},
    {"string-key scope map", "a", %{"action" => "a"}, [source: Fx.ExtraSource],
     {:invalid_scope_missing_action, ["action"]}}
  ]

  # ---- ClearingGate vectors: {label, spec, expected refusal code} ----
  @clearing_vectors [
    {"counterparty receipt absent", %{cp: :absent}, :counterparty_receipt_missing},
    {"tampered plan digest fails binding", %{cp: :final, tamper: :plan_digest},
     :counterparty_receipt_invalid},
    {"forged input digest fails binding", %{cp: :final, tamper: :input_digest},
     :counterparty_receipt_invalid},
    {"cross-tenant receipt", %{cp: :final, cp_principal: "p-other"}, :foreign_owner},
    {"non-final stage", %{cp: :prepared}, :stage_mismatch},
    {"plan digest mismatch",
     %{
       cp: :final,
       opts: [
         plan_digest:
           "sha512:" <> (:crypto.hash(:sha512, "other") |> Base.encode16(case: :lower))
       ]
     }, :plan_digest_mismatch},
    {"plan digest absent fails closed", %{cp: :final, drop_plan: true}, :plan_digest_mismatch},
    {"idempotency key mismatch", %{cp: :final, cmd_input: %{amount: 99}},
     :idempotency_key_mismatch},
    {"scope digest mismatch", %{cp: :final, lease_cap: "Cap.other"}, :scope_digest_mismatch},
    {"effect already in flight", %{cp: :final, holder: true}, :actuation_refused}
  ]

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp keypair do
    {pub, priv} = :crypto.generate_key(:mldsa87, [])
    %{pub: pub, priv: priv}
  end

  defp sha512(label),
    do: "sha512:" <> (:crypto.hash(:sha512, label) |> Base.encode16(case: :lower))

  defp lease(opts \\ []) do
    at = now()

    Lease.new(
      lease_id: Keyword.get(opts, :lease_id, "lease-c07"),
      scope_digest: sha512("scope"),
      root_digest: sha512("root"),
      not_before: Keyword.get(opts, :not_before, DateTime.add(at, -60, :second)),
      expires_at: Keyword.get(opts, :expires_at, DateTime.add(at, 3600, :second)),
      payload_map: %{"k" => "v"}
    )
  end

  defp start_broker! do
    id = {:c07_broker, System.unique_integer([:positive])}
    {:ok, pid} = start_supervised(%{id: id, start: {InMemory, :start_link, [[name: nil]]}})
    pid
  end

  describe "lease sign/verify" do
    test "signed lease verifies under the matching public key" do
      %{pub: pub, priv: priv} = keypair()
      {:ok, signed} = Lease.sign(lease(), priv)

      assert is_binary(signed.signature)
      assert :ok = Lease.verify(signed, signed.signature, pub)
      refute Lease.wall_expired?(signed)
    end

    test "RED WITNESS: tampered lease is refused" do
      %{pub: pub, priv: priv} = keypair()
      {:ok, signed} = Lease.sign(lease(), priv)

      widened = %{signed | expires_at: DateTime.add(signed.expires_at, 86_400, :second)}
      rescoped = %{signed | scope_digest: sha512("other-scope")}
      renonced = %{signed | nonce: "ffffffffffffffffffffffffffffffff"}

      for tampered <- [widened, rescoped, renonced] do
        assert {:error, :bad_signature} = Lease.verify(tampered, signed.signature, pub)
      end

      # The untouched lease still verifies: the refusals above are state, not setup.
      assert :ok = Lease.verify(signed, signed.signature, pub)
    end

    test "a signature under a different key and a missing signature are refused" do
      %{priv: priv} = keypair()
      %{pub: other_pub} = keypair()
      {:ok, signed} = Lease.sign(lease(), priv)

      assert {:error, :bad_signature} = Lease.verify(signed, signed.signature, other_pub)
      assert {:error, :bad_signature} = Lease.verify(signed, nil, other_pub)
    end

    test "RED WITNESS: classical :eddsa without :profile is refused under default 0x0014" do
      {ed_pub, ed_priv} = :crypto.generate_key(:eddsa, :ed25519)
      l = lease()

      assert {:error, {:"0xE820", {:classical_alg_forbidden_in_0x0014, :eddsa}}} =
               Lease.sign(l, ed_priv, alg: :eddsa)

      {:ok, signed} = Lease.sign(l, ed_priv, alg: :eddsa, profile: :classical)

      assert {:error, {:"0xE820", {:classical_alg_forbidden_in_0x0014, :eddsa}}} =
               Lease.verify(signed, signed.signature, ed_pub, alg: :eddsa)
    end

    test "classical :eddsa with explicit profile: :classical signs and verifies" do
      {ed_pub, ed_priv} = :crypto.generate_key(:eddsa, :ed25519)
      {:ok, signed} = Lease.sign(lease(), ed_priv, alg: :eddsa, profile: :classical)

      assert is_binary(signed.signature)
      assert :ok = Lease.verify(signed, signed.signature, ed_pub, alg: :eddsa, profile: :classical)
    end

    test "expired lease is wall-expired; unexpired is not" do
      %{priv: priv} = keypair()
      past = DateTime.add(now(), -10, :second)
      {:ok, expired} = Lease.sign(lease(expires_at: past), priv)
      {:ok, live} = Lease.sign(lease(), priv)

      assert Lease.wall_expired?(expired)
      refute Lease.wall_expired?(live)
    end
  end

  describe "lease consumption" do
    test "RED WITNESS: second consume of the same lease is :lease_replayed" do
      broker = start_broker!()
      l = lease(lease_id: "lease-once")

      refute InMemory.consumed?(l, name: broker)
      assert :ok = InMemory.consume(l, name: broker)
      assert InMemory.consumed?(l, name: broker)

      assert {:error, %{reason: :lease_replayed, lease_id: "lease-once"}} =
               InMemory.consume(l, name: broker)

      # A distinct lease (fresh nonce) is unaffected.
      other = lease(lease_id: "lease-once")
      assert :ok = InMemory.consume(other, name: broker)
    end
  end

  describe "broker renewal" do
    test "valid renewal extends the grant; invalid expiries are refused and leave it unchanged" do
      broker = start_broker!()
      subject = Identity.principal("c07-renew-subject")
      current = DateTime.add(now(), 3600, :second)

      {:ok, _authority} = InMemory.issue(subject, "c07:cap",
          name: broker,
          expires_at: current,
          token_id: AshA2A.Authority.grant_token_id(subject, "c07:cap")
        )
      assert {:ok, ^current} = InMemory.grant_expires_at(subject, "c07:cap", name: broker)

      past = DateTime.add(now(), -60, :second)
      earlier = DateTime.add(current, -600, :second)
      beyond = DateTime.add(now(), 3 * 3600, :second)

      assert {:error, %{reason: :invalid_expires_at}} =
               InMemory.renew(subject, "c07:cap", nil, name: broker)

      assert {:error, %{reason: :renew_in_past}} =
               InMemory.renew(subject, "c07:cap", past, name: broker)

      assert {:error, %{reason: :renew_not_monotonic}} =
               InMemory.renew(subject, "c07:cap", earlier, name: broker)

      assert {:error, %{reason: :renew_beyond_ceiling}} =
               InMemory.renew(subject, "c07:cap", beyond, name: broker, ceiling_ms: 2 * 3_600_000)

      # RED WITNESS state: every refusal left the grant untouched.
      assert {:ok, ^current} = InMemory.grant_expires_at(subject, "c07:cap", name: broker)

      extended = DateTime.add(current, 1800, :second)
      assert :ok = InMemory.renew(subject, "c07:cap", extended, name: broker)
      assert {:ok, ^extended} = InMemory.grant_expires_at(subject, "c07:cap", name: broker)
      assert InMemory.granted?(subject, "c07:cap", name: broker)
    end

    test "validate_renewal with explicit now and ceiling" do
      at = ~U[2030-01-01 00:00:00Z]
      current = ~U[2030-01-01 01:00:00Z]

      assert :ok =
               Lease.validate_renewal(~U[2030-01-01 02:00:00Z], current,
                 now: at,
                 ceiling_ms: 3 * 3_600_000
               )

      assert {:error, %{reason: :renew_beyond_ceiling}} =
               Lease.validate_renewal(~U[2030-01-01 05:00:00Z], current,
                 now: at,
                 ceiling_ms: 3 * 3_600_000
               )

      assert {:error, %{reason: :renew_not_monotonic}} =
               Lease.validate_renewal(~U[2030-01-01 01:00:00Z], current, now: at)

      assert {:error, %{reason: :invalid_expires_at}} = Lease.validate_renewal(nil, current)
    end

    test "renewing a grant that was never issued is refused" do
      broker = start_broker!()
      subject = Identity.principal("c07-absent-subject")
      future = DateTime.add(now(), 600, :second)

      assert {:error, %{reason: :grant_not_standing}} =
               InMemory.renew(subject, "c07:absent", future, name: broker)
    end
  end

  describe "handover" do
    test "RED WITNESS: claim of a terminal task is refused and the task is untouched" do
      {:ok, agent} = Store.start()
      store = {Store, agent}

      Checkpoint.land(store, "c07-terminal", %{step: 1})
      {:ok, suspended} = Store.get(agent, "c07-terminal")

      # The task finishes while its checkpoint envelope is still attached.
      terminal = %{suspended | status: A2ATask.Status.new(:completed)}
      :ok = Store.put(agent, terminal)
      assert A2ATask.terminal?(terminal)

      assert {:error, %{task_id: "c07-terminal", reason: :not_checkpointed}} =
               Handover.rehydrate_one(store, suspended, fn _t, _f -> {:ok, :resumed} end)

      {:ok, stored} = Store.get(agent, "c07-terminal")
      assert stored == terminal
      refute Map.has_key?(stored.metadata, @claim_key)
      assert :error = Handover.result(stored)
    end

    test "a live checkpointed task is claimed and completed (positive control)" do
      {:ok, agent} = Store.start()
      store = {Store, agent}

      Checkpoint.land(store, "c07-live", %{step: 1})
      {:ok, task} = Store.get(agent, "c07-live")

      assert {:ok, %{task_id: "c07-live", result: :done}} =
               Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, :done} end)

      {:ok, stored} = Store.get(agent, "c07-live")
      assert stored.status.state == :completed
      assert {:ok, :done} = Handover.result(stored)
    end
  end

  # ---------------------------------------------------------------------
  # Decision: host-portable verdict refusal matrix
  # ---------------------------------------------------------------------

  defp iso(offset_seconds),
    do: DateTime.utc_now() |> DateTime.add(offset_seconds, :second) |> DateTime.to_iso8601()

  defp resolve_value(:past), do: iso(-3600)
  defp resolve_value(:future), do: iso(3600)
  defp resolve_value(:far_future), do: iso(7200)
  defp resolve_value(other), do: other

  defp base_envelope do
    %{
      "envelope_version" => Decision.envelope_version(),
      "principal" => "principal:c07",
      "capability_id" => "cap:c07",
      "consequence" => "change",
      "capability_consequence" => "change",
      "evaluated_at" => iso(0),
      "authority" => %{
        "subject" => "principal:c07",
        "capability_id" => "cap:c07",
        "expires_at" => nil
      }
    }
  end

  defp mutate(envelope, {:put, key, value}), do: Map.put(envelope, key, resolve_value(value))
  defp mutate(envelope, {:del, key}), do: Map.delete(envelope, key)

  defp mutate(envelope, {:auth, key, value}),
    do: Map.update!(envelope, "authority", &Map.put(&1, key, resolve_value(value)))

  describe "Decision verdict matrix" do
    for {label, mutations, expected} <- @decision_vectors do
      test "decision vector: #{label}" do
        envelope = Enum.reduce(unquote(Macro.escape(mutations)), base_envelope(), &mutate(&2, &1))
        expected = unquote(expected)
        expected_tag = unquote(if expected == :authority_admitted, do: :admitted, else: :refused)

        {tag, %{code: code}} = Decision.verdict(envelope)

        assert code == expected
        assert tag == expected_tag
      end
    end

    test "RED WITNESS: a request cannot classify itself out of the authority branch" do
      self_declared =
        base_envelope()
        |> Map.put("consequence", "observe")
        |> Map.put("capability_consequence", nil)
        |> Map.put("authority", nil)

      assert {:refused, %{code: :consequence_unattested}} = Decision.verdict(self_declared)

      # The same request with the DSL attestation agreeing is the only way through.
      attested = %{self_declared | "capability_consequence" => "observe"}
      assert {:admitted, %{code: :authority_admitted}} = Decision.verdict(attested)
    end

    test "canonical json is key-order independent and digest is stable" do
      a = %{"b" => 1, "a" => [true, nil]}
      b = %{"a" => [true, nil], "b" => 1}

      assert Decision.canonical_json(a) == ~s({"a":[true,null],"b":1})
      assert Decision.digest(a) == Decision.digest(b)
      refute Decision.digest(a) == Decision.digest(%{"a" => [true, nil], "b" => 2})
    end
  end

  # ---------------------------------------------------------------------
  # PEP / Source / AllowAll
  # ---------------------------------------------------------------------

  describe "PEP refusal matrix" do
    for {label, actor, scope, opts, reason} <- @pep_vectors do
      test "pep vector: #{label}" do
        assert {:refused, :insufficient_authority, %{reason: got}} =
                 PEP.assert_standing(unquote(Macro.escape(actor)), unquote(Macro.escape(scope)), %{},
                   unquote(Macro.escape(opts))
                 )

        assert got == unquote(Macro.escape(reason))
      end
    end

    test "RED WITNESS: default source is fail-closed DenyAll" do
      assert {:refused, :insufficient_authority, %{reason: :source_deny}} =
               PEP.assert_standing("a", "a2a:x", %{})
    end

    test "admitting sources and scope shapes" do
      assert :ok = PEP.assert_standing("a", "a2a:x", %{}, source: Fx.ExtraSource)
      assert :ok = PEP.assert_standing("a", %{action: "a"}, %{}, source: Fx.ExtraSource)
      assert :ok = PEP.assert_standing("a", "a2a:x", %{}, source: {Fx.ExtraSource, []})
    end

    test "deny reason is redacted and raw returns are bounded" do
      assert {:refused, _, %{reason: :source_deny, deny_reason: ":why"}} =
               PEP.assert_standing("a", "a2a:x", %{}, source: Fx.DenyingSource)

      {:refused, _, %{got: got}} =
        PEP.assert_standing("a", "a2a:x", %{}, source: Fx.GarbageSource)

      assert is_binary(got) and byte_size(got) < 100
    end

    test "delegate enforces the Source behaviour" do
      assert :ok = PEP.delegate("a", "s", %{}, Fx.ExtraSource)

      assert {:refused, _, %{reason: :delegate_not_a_source}} =
               PEP.delegate("a", "s", %{}, Fx.NotASource)

      assert {:refused, _, %{reason: :invalid_source}} = PEP.delegate("a", "s", %{}, nil)
    end

    test "Source.resolve and AllowAll prod refusal" do
      assert {:ok, {Fx.ExtraSource, []}} = Source.resolve(Fx.ExtraSource)
      assert {:ok, {Fx.ExtraSource, [k: 1]}} = Source.resolve({Fx.ExtraSource, [k: 1]})
      assert {:error, :invalid_source} = Source.resolve(nil)
      assert {:error, :invalid_source} = Source.resolve(true)

      assert {:deny, :allow_all_in_prod} = Source.AllowAll.__check__(:prod, "a", "s", %{}, [])
      assert :ok = Source.AllowAll.__check__(:test, "a", "s", %{}, [])
    end
  end

  # ---------------------------------------------------------------------
  # GraphPin
  # ---------------------------------------------------------------------

  describe "GraphPin refusals" do
    test "RED WITNESS: pin -> fresh -> mutated digest is stale -> re-pin recovers" do
      id = "c07-order-#{System.unique_integer([:positive])}"

      assert {:error, :unpinned} = GraphPin.assert_fresh(id, @digest)
      assert :ok = GraphPin.pin(id, @digest)
      assert :ok = GraphPin.assert_fresh(id, @digest)
      assert {:error, :stale_graph_identity} = GraphPin.assert_fresh(id, @other_digest)

      assert :ok = GraphPin.pin(id, @other_digest)
      assert :ok = GraphPin.assert_fresh(id, @other_digest)
      assert {:error, :stale_graph_identity} = GraphPin.assert_fresh(id, @digest)
    end

    test "invalid order ids and digests are typed on both ports" do
      id = "c07-order-#{System.unique_integer([:positive])}"

      for bad_id <- [nil, "", 1] do
        assert {:error, :invalid_order_id} = GraphPin.pin(bad_id, @digest)
        assert {:error, :invalid_order_id} = GraphPin.assert_fresh(bad_id, @digest)
      end

      bad_digests = [
        nil,
        "x",
        "sha256:ZZ",
        "sha256:" <> String.duplicate("AB", 32),
        "sha256:" <> String.duplicate("ab", 32),
        "sha512:" <> String.duplicate("ab", 32),
        "sha512:" <> String.duplicate("AB", 64),
        "sha512:" <> String.duplicate("00", 64)
      ]

      for bad <- bad_digests do
        assert {:error, :invalid_digest} = GraphPin.pin(id, bad)
      end

      # Nothing was pinned by the refusals.
      assert {:error, :unpinned} = GraphPin.assert_fresh(id, @digest)

      assert :ok = GraphPin.pin(id, @digest)

      for bad <- bad_digests do
        assert {:error, :invalid_digest} = GraphPin.assert_fresh(id, bad)
      end

      assert :ok = GraphPin.assert_fresh(id, @digest)
    end

    test "store failures are typed store_error, never raised" do
      assert {:error, {:store_error, {:store_raised, RuntimeError}}} =
               GraphPin.pin("o", @digest, store: Fx.RaisingPinStore)

      assert {:error, {:store_error, {:store_raised, RuntimeError}}} =
               GraphPin.assert_fresh("o", @digest, store: Fx.RaisingPinStore)

      assert {:error, {:store_error, {:invalid_return, :weird}}} =
               GraphPin.pin("o", @digest, store: Fx.BadReturnPinStore)

      assert {:error, {:store_error, :disk_full}} =
               GraphPin.pin("o", @digest, store: Fx.ErrorPinStore)
    end
  end

  # ---------------------------------------------------------------------
  # ClearingGate
  # ---------------------------------------------------------------------

  defp clear_command(id, principal, input) do
    Command.new("Cap.clear",
      command_id: id,
      agent_id: "agent-a",
      principal_id: principal,
      input: input
    )
  end

  defp tamper(receipt, :none), do: receipt
  defp tamper(receipt, :plan_digest), do: %{receipt | plan_digest: sha512("evil")}
  defp tamper(receipt, :input_digest), do: %{receipt | input_digest: sha512("forged-input")}

  defp commit_cp(so, cp, stage, tamper_kind) do
    {:execute, exec_id} = ReceiptMemory.claim(cp, so)
    pending = Receipt.pending(cp, exec_id, :change, plan_digest: @plan)

    receipt =
      if stage == :final, do: Receipt.finalize(pending, {:ok, %{done: true}}), else: pending

    :ok = ReceiptMemory.commit(tamper(receipt, tamper_kind), so)
  end

  defp run_clearing(spec) do
    pid =
      start_supervised!(
        Supervisor.child_spec({ReceiptMemory, name: nil},
          id: {:c07_receipts, System.unique_integer([:positive])}
        )
      )

    so = [name: pid]

    cp = clear_command("c07-cp", Map.get(spec, :cp_principal, "p-1"), %{amount: 10})

    if spec.cp != :absent, do: commit_cp(so, cp, spec.cp, Map.get(spec, :tamper, :none))

    cmd = clear_command("c07-mine", "p-1", Map.get(spec, :cmd_input, %{amount: 10}))

    if Map.get(spec, :holder, false) do
      holder = clear_command("c07-holder", "p-1", %{amount: 10})
      {:execute, _} = ReceiptMemory.claim(holder, so)
      :proceed = ReceiptMemory.claim_actuation(Actuation.identity(cmd), holder, so)
    end

    lease = Lease.for_command(%{cmd | capability_id: Map.get(spec, :lease_cap, cmd.capability_id)})

    base = if Map.get(spec, :drop_plan, false), do: [], else: [plan_digest: @plan]
    opts = Keyword.merge([store_opts: so] ++ base, Map.get(spec, :opts, []))

    {ClearingGate.check(cmd, lease, cp.command_id, opts), cmd, so}
  end

  defp assert_still_claimable(:actuation_refused, _cmd, _so), do: :ok

  defp assert_still_claimable(_expected, cmd, so) do
    assert :proceed = ReceiptMemory.claim_actuation(Actuation.identity(cmd), cmd, so)
  end

  describe "ClearingGate refusal matrix" do
    for {label, spec, code} <- @clearing_vectors do
      test "clearing vector: #{label}" do
        spec = unquote(Macro.escape(spec))
        expected = unquote(code)

        {result, cmd, so} = run_clearing(spec)

        assert {:error, {:refused_clearing, ^expected, _detail}} = result

        # Refusals before the claim leave the effect claimable (no actuation state).
        assert_still_claimable(expected, cmd, so)
      end
    end

    test "RED WITNESS: in-flight effect carries the store's typed reason" do
      {result, _cmd, _so} = run_clearing(%{cp: :final, holder: true})

      assert {:error, {:refused_clearing, :actuation_refused, :actuation_in_flight}} = result
    end
  end

  # ---------------------------------------------------------------------
  # Ekv broker refusal matrix (real on-disk EKV)
  # ---------------------------------------------------------------------

  defp start_ekv! do
    name = :c07_ekv
    dir = Path.join(System.tmp_dir!(), "c07_ekv_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    start_supervised!(
      Supervisor.child_spec({EKV, name: name, data_dir: dir, cluster_size: 1, shards: 1, reader_connections: 1}, id: name)
    )

    [name: name]
  end

  defp issue_grant!(subject, capability, opts, extra \\ []) do
    all =
      opts ++ [token_id: Authority.grant_token_id(subject, capability)] ++ extra

    {:ok, authority} = Ekv.issue(subject, capability, all)
    authority
  end

  describe "Ekv broker" do
    test "RED WITNESS: revoked grant never verifies, never stands, never renews" do
      opts = start_ekv!()
      subject = Identity.principal("c07-ekv-revoke")
      authority = issue_grant!(subject, "c07:ekv", opts)

      assert {:ok, ^authority} = Ekv.verify(authority, opts)
      assert Ekv.granted?(subject, "c07:ekv", opts)

      assert :ok = Ekv.revoke(authority, opts)

      assert {:error, %{reason: :revoked}} = Ekv.verify(authority, opts)
      refute Ekv.granted?(subject, "c07:ekv", opts)

      assert {:error, %{reason: :grant_not_standing, status: :revoked}} =
               Ekv.renew(subject, "c07:ekv", DateTime.add(now(), 600, :second), opts)
    end

    test "expired authority is refused" do
      opts = start_ekv!()
      subject = Identity.principal("c07-ekv-expired")
      past = DateTime.add(DateTime.utc_now(), -3600, :second)
      authority = Authority.new(subject, "c07:expired", expires_at: past)

      assert {:error, %{reason: :expired}} = Ekv.verify(authority, opts)
    end

    test "token id already issued is refused and the record is unchanged" do
      opts = start_ekv!()
      subject = Identity.principal("c07-ekv-taken")
      {:ok, first} = Ekv.issue(subject, "c07:read", opts)

      assert {:error, %{reason: :token_id_taken}} =
               Ekv.issue(subject, "c07:write", opts ++ [token_id: first.token_id.value])

      key = Identity.external(first.token_id)
      assert %{status: :issued, capability_id: "c07:read"} = EKV.get(opts[:name], key)
    end

    test "rebound subject or capability is a token-binding mismatch; revoked still wins" do
      opts = start_ekv!()
      holder = Identity.principal("c07-holder")
      {:ok, authority} = Ekv.issue(holder, "c07:read", opts)

      rebound_subject = %{authority | subject: Identity.principal("c07-deputy")}
      rebound_cap = %{authority | capability_id: "c07:write"}

      assert {:error, %{reason: :token_binding_mismatch}} = Ekv.verify(rebound_subject, opts)
      assert {:error, %{reason: :token_binding_mismatch}} = Ekv.verify(rebound_cap, opts)
      assert {:ok, ^authority} = Ekv.verify(authority, opts)

      :ok = Ekv.revoke(authority, opts)
      assert {:error, %{reason: :revoked}} = Ekv.verify(rebound_subject, opts)
    end

    test "rewritten issuance fields are an authority mismatch" do
      opts = start_ekv!()
      {:ok, authority} = Ekv.issue(Identity.principal("c07-rewrite"), "c07:read", opts)

      widened = %{authority | expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)}
      backdated = %{authority | issued_at: DateTime.add(authority.issued_at, -3600, :second)}

      assert {:error, %{reason: :authority_mismatch}} = Ekv.verify(widened, opts)
      assert {:error, %{reason: :authority_mismatch}} = Ekv.verify(backdated, opts)
      assert {:ok, ^authority} = Ekv.verify(authority, opts)
    end

    test "renewal refusals leave the grant untouched; absent grant is not standing" do
      opts = start_ekv!()
      subject = Identity.principal("c07-ekv-renew")
      current = DateTime.add(now(), 3600, :second)
      _ = issue_grant!(subject, "c07:cap", opts, expires_at: current)

      assert {:error, %{reason: :invalid_expires_at}} =
               Ekv.renew(subject, "c07:cap", nil, opts)

      assert {:error, %{reason: :renew_not_monotonic}} =
               Ekv.renew(subject, "c07:cap", DateTime.add(current, -600, :second), opts)

      assert {:ok, ^current} = Ekv.grant_expires_at(subject, "c07:cap", opts)

      extended = DateTime.add(current, 1800, :second)
      assert :ok = Ekv.renew(subject, "c07:cap", extended, opts)
      assert {:ok, ^extended} = Ekv.grant_expires_at(subject, "c07:cap", opts)

      assert {:error, %{reason: :grant_not_standing, status: :absent}} =
               Ekv.renew(Identity.principal("c07-ekv-nobody"), "c07:cap", extended, opts)
    end

    test "lease nonce is single-use on the durable broker" do
      opts = start_ekv!()
      l = lease(lease_id: "c07-ekv-lease")

      refute Ekv.consumed?(l, opts)
      assert :ok = Ekv.consume(l, opts)
      assert Ekv.consumed?(l, opts)
      assert {:error, %{reason: :lease_replayed}} = Ekv.consume(l, opts)
    end
  end

  describe "Grant.renew" do
    test "broker without renew/4 is refused as unsupported" do
      subject = Identity.principal("c07-no-renew")
      future = DateTime.add(now(), 600, :second)

      assert {:error, %{reason: :renew_unsupported, capability_id: "c07:cap"}} =
               Grant.renew(subject, "c07:cap", broker: {Fx.NoRenewBroker, []}, expires_at: future)
    end

    test "broker with renew/4 renews a standing grant (positive control)" do
      broker = start_broker!()
      subject = Identity.principal("c07-grant-renew")
      current = DateTime.add(now(), 3600, :second)

      {:ok, _} =
        InMemory.issue(subject, "c07:cap",
          name: broker,
          expires_at: current,
          token_id: Authority.grant_token_id(subject, "c07:cap")
        )

      extended = DateTime.add(current, 900, :second)

      assert :ok =
               Grant.renew(subject, "c07:cap",
                 broker: {InMemory, [name: broker]},
                 expires_at: extended
               )

      assert {:ok, ^extended} = InMemory.grant_expires_at(subject, "c07:cap", name: broker)
    end
  end

  # Keeps the Authority alias load-bearing: a granted authority is a real struct.
  test "issued authority is an Authority struct bound to the broker's capability" do
    broker = start_broker!()
    subject = Identity.principal("c07-struct-subject")
    assert {:ok, %Authority{capability_id: "c07:struct"}} =
             InMemory.issue(subject, "c07:struct", name: broker)
  end

  describe "COURT-06: RFC-HOR-0001 Human-Oracle Membrane (W-C2)" do
    alias AshA2A.Protocol.AgentCard
    alias AshA2A.Sovereign.{HorMembrane, ReceiptSeal}

    @hor_ttl Path.expand("../../priv/ontology/sovereign/hor_oracle_cards.ttl", __DIR__)
    @now_c2 1_797_861_660
    @hor_hmac_key "c07-hor-phase0-hmac-key-32-bytes!"

    defp valid_oracle_card(did, opts \\ []) do
      %{
        agent_did: did,
        name: Keyword.get(opts, :name, "Licensed CPA Oracle"),
        oracle_role: Keyword.get(opts, :role, :licensed_cpa),
        platform_fee_split_bps: Keyword.get(opts, :split_bps, 0),
        fee_structure: Keyword.get(opts, :fee_structure, :flat_direct_retainer),
        custody_balance_minor_units: Keyword.get(opts, :custody, 0),
        envelope_byte_length: Keyword.get(opts, :env_len, 768),
        zero_vault_disclosure: Keyword.get(opts, :zero_vault, true),
        directs_independent_judgment: Keyword.get(opts, :directs_judgment, false),
        digest_alg: Keyword.get(opts, :digest_alg, "SHA-512"),
        sig_alg: Keyword.get(opts, :sig_alg, "ML-DSA-87"),
        licensure_credential: %{
          status: Keyword.get(opts, :lic_status, :active_good_standing),
          registry_verification_ni: ReceiptSeal.ni_sha512("state-board-registry:" <> did),
          valid_from_utc_sec: Keyword.get(opts, :valid_from, @now_c2 - 86_400),
          valid_to_utc_sec: Keyword.get(opts, :valid_to, @now_c2 + 86_400 * 30),
          liability_coverage: %{coverage_minor_units: Keyword.get(opts, :eo_minor, 200_000_000)}
        }
      }
    end

    defp valid_hor_handshake(dossier_ni, opts) do
      cpa_did = "did:key:z6MkhHorCpaOracle001"
      esq_did = "did:key:z6MkhHorAttorneyOracle002"

      earl_passed = %{
        earl_outcome: :passed,
        proof_digest: "sha512:" <> String.duplicate("ab", 64)
      }

      dossier_facts =
        Keyword.get(opts, :dossier_facts, %{
          entity_lei: "5493001KJTIIGC8Y1R12",
          statute_oid: "urn:oid:2.999.stat.PL119_21_170f8",
          amount_minor_units: 25_000_000,
          clearance_rank: 1
        })

      %{
        llm_request:
          Keyword.get(opts, :llm_request, %{
            entity_lei: "5493001KJTIIGC8Y1R12",
            statute_oid: "urn:oid:2.999.stat.PL119_21_170f8",
            amount_minor_units: 25_000_000,
            direct_firm_fee_cents: 150_000
          }),
        policy: %{direct_firm_budget_cap_cents: 500_000},
        dossier_facts: dossier_facts,
        proof_envelope:
          Keyword.get_lazy(opts, :proof_envelope, fn ->
            case ReceiptSeal.compile_pccfv2_dossier(dossier_facts, max_clearance_rank: 2) do
              {:ok, %{envelope: env}} ->
                env

              {:error, _reason} ->
                {:ok, %{envelope: env}} =
                  ReceiptSeal.compile_pccfv2_dossier(
                    %{entity_lei: "5493001KJTIIGC8Y1R12", clearance_rank: 1},
                    max_clearance_rank: 2
                  )

                env
            end
          end),
        async_lease_ttl_sec: Keyword.get(opts, :ttl, 86_400),
        dispatched_at_utc_sec: Keyword.get(opts, :dispatched_at, @now_c2 - 60),
        evaluated_at_utc_sec: Keyword.get(opts, :evaluated_at, @now_c2),
        quorum_k: Keyword.get(opts, :quorum_k, 2),
        oracles:
          Keyword.get(opts, :oracles, [
            valid_oracle_card(cpa_did),
            valid_oracle_card(esq_did, name: "Tax Counsel Oracle", role: :licensed_attorney)
          ]),
        verdicts:
          Keyword.get(opts, :verdicts, [
            %{
              signer_did: cpa_did,
              verdict: :attest_approved,
              earl_admission: earl_passed,
              alg: "ML-DSA-87",
              digest_alg: "SHA-512",
              dossier_ni: dossier_ni
            },
            %{
              signer_did: esq_did,
              verdict: :attest_approved,
              earl_admission: earl_passed,
              alg: "ML-DSA-87",
              digest_alg: "SHA-512",
              dossier_ni: dossier_ni
            }
          ])
      }
    end

    test "loads hor_oracle_cards.ttl, projects AgentCard, and seals k-of-n Phase-0 ORACLE-RECEIPT" do
      assert {:ok, %{triples: triples, ni: ttl_ni}} = HorMembrane.load_hor_cards_ttl(@hor_ttl)
      assert triples > 50
      assert String.starts_with?(ttl_ni, "ni:///sha-512;")
      assert byte_size(ttl_ni) == 100

      assert {:ok, %{a2a_card: %AgentCard{} = card}} =
               HorMembrane.register_card(valid_oracle_card("did:key:z6MkhHorCpaOracle001"), @now_c2)

      assert card.name == "Licensed CPA Oracle"

      facts = %{
        entity_lei: "5493001KJTIIGC8Y1R12",
        statute_oid: "urn:oid:2.999.stat.PL119_21_170f8",
        amount_minor_units: 25_000_000,
        clearance_rank: 1
      }

      assert {:ok, %{envelope: env, dossier_ni: dossier_ni, byte_length: 768}} =
               ReceiptSeal.compile_pccfv2_dossier(facts, max_clearance_rank: 2)

      assert byte_size(env) == 768

      handshake = valid_hor_handshake(dossier_ni, dossier_facts: facts, proof_envelope: env)

      assert {:ok, %{outcome: :attest_approved, dossier_ni: ^dossier_ni, receipt: receipt, lease_epoch: 1}} =
               HorMembrane.dispatch_and_reconcile(handshake, %{epoch_seq: 0, prev_receipt_ni: nil}, key: @hor_hmac_key)

      assert receipt["domain_separator"] == "RFC-HOR-0001|ORACLE-RECEIPT|v1|"
      assert receipt["receipt_profile"] == "SHA-512-CHAIN-PHASE0"
      assert :ok = ReceiptSeal.verify_receipt(receipt, expected_domain: "RFC-HOR-0001|ORACLE-RECEIPT|v1|", key: @hor_hmac_key)

      for sym <- ["HOR-E001", "HOR-E002", "HOR-E003", "HOR-E004", "HOR-E005", "0xE549"] do
        assert {:ok, {_atom, _class}} = ReceiptSeal.classify_code(sym)
      end
    end

    test "RED WITNESS RW-HOR-01: Wave 1 Pre-Call LLM Firewall refuses incomplete/over-budget intent at 0 pages" do
      {:ok, %{dossier_ni: dni}} =
        ReceiptSeal.compile_pccfv2_dossier(%{entity_lei: "5493001KJTIIGC8Y1R12", clearance_rank: 1}, max_clearance_rank: 2)

      incomplete = valid_hor_handshake(dni, llm_request: %{entity_lei: "5493001KJTIIGC8Y1R12", direct_firm_fee_cents: 100_000})
      assert {:error, :hor_e001, %{pages_sent: 0, oracle_spend_cents: 0, lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(incomplete, %{epoch_seq: 0}, key: @hor_hmac_key)

      over_budget =
        valid_hor_handshake(dni,
          llm_request: %{
            entity_lei: "5493001KJTIIGC8Y1R12",
            statute_oid: "urn:oid:2.999.stat.PL119_21_170f8",
            amount_minor_units: 25_000_000,
            direct_firm_fee_cents: 900_000
          }
        )

      assert {:error, :hor_e001, %{pages_sent: 0, oracle_spend_cents: 0, lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(over_budget, %{epoch_seq: 0}, key: @hor_hmac_key)
    end

    test "RED WITNESS RW-HOR-02: expired licensure at signing time refuses HOR-E002 and trips breaker OPEN_TRIPPED" do
      facts = %{entity_lei: "5493001KJTIIGC8Y1R12", statute_oid: "urn:oid:2.999.stat.PL119_21_170f8", amount_minor_units: 25_000_000, clearance_rank: 1}
      {:ok, %{dossier_ni: dni}} = ReceiptSeal.compile_pccfv2_dossier(facts, max_clearance_rank: 2)

      expired_oracle = valid_oracle_card("did:key:z6MkhHorExpired", valid_to: @now_c2 - 1)
      hs = valid_hor_handshake(dni, dossier_facts: facts, oracles: [expired_oracle, valid_oracle_card("did:key:z6MkhHorOk")])

      assert {:error, :hor_e002, %{outcome: :policy_or_license_refused, breaker_state: :open_tripped, receipt: r, lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(hs, %{epoch_seq: 0}, key: @hor_hmac_key)

      assert r["domain_separator"] == "RFC-HOR-0001|NON-ATTESTATION|v1|"
      assert :ok = ReceiptSeal.verify_receipt(r, key: @hor_hmac_key)
    end

    test "RED WITNESS RW-HOR-03: ABA Rule 5.4 fee-split or non-zero custody refuses HOR-E003" do
      assert {:error, :hor_e003, _} =
               HorMembrane.register_card(valid_oracle_card("did:key:z6MkhSplit", split_bps: 500), @now_c2)

      assert {:error, :hor_e003, _} =
               HorMembrane.register_card(valid_oracle_card("did:key:z6MkhCustody", custody: 100), @now_c2)
    end

    test "RED WITNESS RW-HOR-04: split quorum / duplicate DID refuses HOR-E004 and preserves COUNTER_BOUND" do
      facts = %{entity_lei: "5493001KJTIIGC8Y1R12", statute_oid: "urn:oid:2.999.stat.PL119_21_170f8", amount_minor_units: 25_000_000, clearance_rank: 1}
      {:ok, %{dossier_ni: dni}} = ReceiptSeal.compile_pccfv2_dossier(facts, max_clearance_rank: 2)

      earl_passed = %{
        earl_outcome: :passed,
        proof_digest: "sha512:" <> String.duplicate("ab", 64)
      }

      split_verdicts = [
        %{
          signer_did: "did:key:z6MkhHorCpaOracle001",
          verdict: :attest_approved,
          earl_admission: earl_passed,
          alg: "ML-DSA-87",
          digest_alg: "SHA-512",
          dossier_ni: dni
        },
        %{
          signer_did: "did:key:z6MkhHorAttorneyOracle002",
          verdict: :counter_bound,
          earl_admission: %{earl_outcome: :failed},
          alg: "ML-DSA-87",
          digest_alg: "SHA-512",
          dossier_ni: dni,
          counter_bound: %{missing_form: "IRC_170f8_CWA"}
        }
      ]

      hs = valid_hor_handshake(dni, dossier_facts: facts, verdicts: split_verdicts)

      assert {:error, :hor_e004, %{outcome: "QUORUM_CONTRADICTION_HALTED", counter_bounds: [%{missing_form: "IRC_170f8_CWA"}], receipt: r, lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(hs, %{epoch_seq: 0}, key: @hor_hmac_key)

      assert r["domain_separator"] == "RFC-HOR-0001|NON-ATTESTATION|v1|"
      assert :ok = ReceiptSeal.verify_receipt(r, key: @hor_hmac_key)

      dup_signer_verdicts = [
        %{
          signer_did: "did:key:z6MkhHorCpaOracle001",
          verdict: :attest_approved,
          earl_admission: earl_passed,
          alg: "ML-DSA-87",
          digest_alg: "SHA-512",
          dossier_ni: dni
        },
        %{
          signer_did: "did:key:z6MkhHorCpaOracle001",
          verdict: :attest_approved,
          earl_admission: earl_passed,
          alg: "ML-DSA-87",
          digest_alg: "SHA-512",
          dossier_ni: dni
        }
      ]

      assert {:error, :hor_e004, %{outcome: "QUORUM_CONTRADICTION_HALTED", lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(
                 valid_hor_handshake(dni, dossier_facts: facts, verdicts: dup_signer_verdicts),
                 %{epoch_seq: 0},
                 key: @hor_hmac_key
               )
    end

    test "RED WITNESS RW-HOR-05: expired async TTL or out-of-bounds TTL fails closed EXPIRED_DENIED (HOR-E005)" do
      facts = %{entity_lei: "5493001KJTIIGC8Y1R12", statute_oid: "urn:oid:2.999.stat.PL119_21_170f8", amount_minor_units: 25_000_000, clearance_rank: 1}
      {:ok, %{dossier_ni: dni}} = ReceiptSeal.compile_pccfv2_dossier(facts, max_clearance_rank: 2)

      expired_hs = valid_hor_handshake(dni, dossier_facts: facts, ttl: 600, dispatched_at: @now_c2 - 601, evaluated_at: @now_c2)
      assert {:error, :hor_e005, %{outcome: "EXPIRED_DENIED", receipt: r, lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(expired_hs, %{epoch_seq: 0}, key: @hor_hmac_key)

      assert :ok = ReceiptSeal.verify_receipt(r, key: @hor_hmac_key)

      unbounded_hs = valid_hor_handshake(dni, dossier_facts: facts, ttl: 604_801)
      assert {:error, :hor_e005, %{outcome: "EXPIRED_DENIED", lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(unbounded_hs, %{epoch_seq: 0}, key: @hor_hmac_key)
    end

    test "RED WITNESS RW-HOR-VAULT: 767B/769B envelopes and private vault attachments fail closed (0xE549)" do
      facts = %{entity_lei: "5493001KJTIIGC8Y1R12", clearance_rank: 1}
      {:ok, %{dossier_ni: dni}} = ReceiptSeal.compile_pccfv2_dossier(facts, max_clearance_rank: 2)

      assert {:error, :pccf_len_not_768, %{lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(
                 valid_hor_handshake(dni, dossier_facts: facts, proof_envelope: :binary.copy(<<0>>, 767)),
                 %{epoch_seq: 0}
               )

      assert {:error, :pccf_len_vault_spill, %{lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(
                 valid_hor_handshake(dni, dossier_facts: facts, proof_envelope: :binary.copy(<<0>>, 769)),
                 %{epoch_seq: 0}
               )

      assert {:error, :pccf_len_vault_spill, %{lease_epoch: 0}} =
               HorMembrane.dispatch_and_reconcile(
                 valid_hor_handshake(dni, dossier_facts: Map.put(facts, :vault_attachment, "private_ledger.csv")),
                 %{epoch_seq: 0}
               )
    end
  end

  describe "COURT-07/L2: HumanOracle Quorum k-of-n reconcile + TTL classifier (RFC-HOR-0001 Waves 3-5)" do
    alias AshA2A.Genesis.DigestCanon
    alias AshA2A.HumanOracle.Quorum

    doctest AshA2A.HumanOracle.Quorum

    @cpa "did:key:z6MkhL2CpaOracle"
    @esq "did:key:z6MkhL2AttorneyOracle"

    defp dni(seed) do
      {:ok, ni} =
        DigestCanon.encode_canon(:crypto.hash(:sha512, "c07-l2-dossier-" <> Integer.to_string(seed)))

      ni
    end

    defp verdict(did, kind, digest, extra \\ %{}) do
      Map.merge(%{did: did, verdict: kind, dossier_digest: digest}, extra)
    end

    test "2-of-2 distinct-did unanimity over one dossier digest attests approved with a Phase-0 receipt" do
      digest = dni(1)

      assert {:ok, :attest_approved, receipt} =
               Quorum.reconcile([verdict(@cpa, :approved, digest), verdict(@esq, :approved, digest)],
                 k: 2
               )

      assert receipt.outcome == :attest_approved
      assert receipt.dossier_digest == digest
      assert receipt.quorum_required_k == 2
      assert receipt.signer_dids == [@cpa, @esq]
      assert receipt.receipt_profile == "SHA-512-CHAIN-PHASE0"
      assert receipt.domain_separator == "RFC-HOR-0001|ORACLE-RECEIPT|v1|"
      assert receipt.hardware_hsm_present == false
      assert receipt.lease_epoch_delta == 1
    end

    test "RED WITNESS: split quorum refuses :quorum_contradiction_halted preserving the structured counter_bound" do
      digest = dni(2)

      split = [
        verdict(@cpa, :approved, digest),
        verdict(@esq, :counter_bound, digest, %{counter_bound: %{missing_form: "IRC_170f8_CWA"}})
      ]

      assert {:error,
              %{
                outcome: :quorum_contradiction_halted,
                counter_bound: %{missing_form: "IRC_170f8_CWA"},
                domain_separator: "RFC-HOR-0001|NON-ATTESTATION|v1|",
                lease_epoch_delta: 0
              }} = Quorum.reconcile(split, k: 2)
    end

    test "RED WITNESS: fewer than k distinct dids over one digest refuses :quorum_unmet" do
      digest = dni(3)

      assert {:error, %{outcome: :quorum_unmet, distinct_signer_dids: 1, quorum_required_k: 2}} =
               Quorum.reconcile(
                 [verdict(@cpa, :approved, digest), verdict(@cpa, :approved, digest)],
                 k: 2
               )

      assert {:error, %{outcome: :quorum_unmet, distinct_signer_dids: 1}} =
               Quorum.reconcile([verdict(@esq, :approved, digest)], k: 2)
    end

    test "RED WITNESS: verdicts binding different dossier digests fail closed as contradiction" do
      digest_a = dni(4)
      digest_b = dni(5)

      assert {:error, %{outcome: :quorum_contradiction_halted, reason: :dossier_digest_mismatch}} =
               Quorum.reconcile(
                 [verdict(@cpa, :approved, digest_a), verdict(@esq, :approved, digest_b)],
                 k: 2
               )
    end

    test "RED WITNESS: TTL bounds [60..604800] fail closed and expiry classifies :expired_denied" do
      assert :ok = Quorum.validate_ttl(60)
      assert :ok = Quorum.validate_ttl(604_800)
      assert {:error, %{code: :hor_e005, reason: :ttl_out_of_bounds}} = Quorum.validate_ttl(59)
      assert {:error, %{code: :hor_e005, reason: :ttl_out_of_bounds}} = Quorum.validate_ttl(604_801)
      assert {:error, %{code: :hor_e005, reason: :float_forbidden}} = Quorum.validate_ttl(86_400.0)

      assert {:error, %{code: :hor_e005, field: :evaluated_at_utc_sec, reason: :missing_required_field}} =
               Quorum.classify_outcome(1_000, ttl_sec: 86_400)

      assert {:error, %{code: :hor_e005, reason: :ttl_out_of_bounds}} =
               Quorum.classify_outcome(1_000, evaluated_at_utc_sec: 1_100, ttl_sec: 59)

      assert :expired_denied =
               Quorum.classify_outcome(1_000, evaluated_at_utc_sec: 1_000 + 86_400, ttl_sec: 86_400)

      assert :input_required_parked =
               Quorum.classify_outcome(1_000, evaluated_at_utc_sec: 1_000 + 86_399, ttl_sec: 86_400)
    end
  end

  # ---------------------------------------------------------------------
  # W-INT / WB-L1-CRONLEASE: AshPPlan.Cron.Lease seam legs
  # (deferred W-C1 integration; sealed ash_pplan heads 4105c19+70b803f+09a87b6)
  #
  # Path-mode probe per docs/explanation/pplan-seams.md: the seam legs compile
  # only when the sealed ash_pplan cron surface is loadable
  # (ASH_A2A_LOCAL_DEPS=1); Hex-pin mode stays green with a loud [SKIP].
  # KEY LAW: every arbiter starts with a unique name atom through
  # start_supervised! (the module default name would collide across stacked
  # runs); every refusal law below is exercised through the same public
  # acquire/complete/classify_missed functions as its positive, and final
  # state is asserted after each refusal.
  # ---------------------------------------------------------------------
  if Code.ensure_loaded?(AshPPlan.Cron.Lease) do
    defp cronlease_t0, do: 1_797_861_600

    # Real compensation collaborator for the TTL-expiry leg: the arbiter
    # invokes this exported MFA exactly once with the expiry receipt appended
    # as the final argument. The receipt content and the sealed terminal tick
    # state are what is asserted -- no fakes, no interaction-only assertions.
    def cronlease_compensate_probe(parent, receipt),
      do: send(parent, {:cronlease_compensated, receipt})

    defp start_cron_lease! do
      # Anonymous arbiter (name: nil): unnamed GenServer and unnamed ETS table,
      # collision-free even across multiple arbiters in one test or stacked runs.
      # Explicit unique child id: ExUnit's supervisor keys children by the
      # spec's module atom, so a second start_supervised! of the same module
      # reads the supervisor's {:already_started, pid}.
      start_supervised!(%{
        id: {:c07_cron_lease, System.unique_integer([:positive])},
        start: {AshPPlan.Cron.Lease, :start_link, [[name: nil]]}
      })
    end

    describe "COURT-07/WB-L1-CRONLEASE: AshPPlan.Cron.Lease seam legs (RFC-CRON-0001 §3.2 / §6.1)" do
      alias AshPPlan.Cron.Lease, as: CronLease
      alias AshA2A.Semantic.Refusal

      @tag :pplan_court
      test "unique-named arbiters run the acquire/complete digest chain; per-instance tables do not collide" do
        a = start_cron_lease!()
        b = start_cron_lease!()
        sid = "c07-cron-chain"

        assert {:ok, granted} =
                 CronLease.acquire(a, sid, cronlease_t0(),
                   tick_seq: 1,
                   now: cronlease_t0(),
                   ttl: 10
                 )

        assert granted.state == :lease_active
        assert granted.tick_seq == 1
        assert granted.granted_at == cronlease_t0()
        assert granted.expires_at == cronlease_t0() + 10

        assert {:ok, sealed} =
                 CronLease.complete(a, sid, cronlease_t0(), now: cronlease_t0() + 3)

        assert sealed.state == :fired_completed
        assert sealed.receipt.tick_seq == 1
        assert sealed.receipt.completed_at == cronlease_t0() + 3
        assert is_binary(sealed.digest) and byte_size(sealed.digest) == 128

        assert {:ok, snap_a} = CronLease.snapshot(a, sid)
        assert snap_a.seq == 1
        assert snap_a.last_digest == sealed.digest
        assert snap_a.active == nil
        assert snap_a.ticks[cronlease_t0()].state == :fired_completed
        assert snap_a.ticks[cronlease_t0()].receipt == sealed.receipt

        # The second unique-named arbiter owns an independent register for the
        # SAME schedule id: its first tick_seq is 1 again and its digest chain
        # is empty (a shared table would refuse tick_seq 1 as a seq gap).
        assert {:ok, granted_b} =
                 CronLease.acquire(b, sid, cronlease_t0(), tick_seq: 1, now: cronlease_t0(), ttl: 10)

        assert granted_b.tick_seq == 1

        assert {:ok, snap_b} = CronLease.snapshot(b, sid)
        assert snap_b.seq == 1
        assert snap_b.last_digest == nil
        assert snap_b.active.tick_seq == 1
      end

      @tag :pplan_court
      test "RED WITNESS: CRON-E003 terminal replay, tick-seq gap, and prev-digest mismatch refuse and leave the chain untouched" do
        arbiter = start_cron_lease!()
        sid = "c07-cron-e003"

        assert {:ok, _} =
                 CronLease.acquire(arbiter, sid, cronlease_t0(),
                   tick_seq: 1,
                   now: cronlease_t0(),
                   ttl: 100
                 )

        assert {:ok, sealed} =
                 CronLease.complete(arbiter, sid, cronlease_t0(), now: cronlease_t0() + 1)

        d1 = sealed.digest

        # (1) terminal replay: an already-terminal tick can never be re-acquired
        assert {:error, %{reason: :lease_replay_refused, wire_code: "CRON-E003"} = r1} =
                 CronLease.acquire(arbiter, sid, cronlease_t0(),
                   tick_seq: 2,
                   now: cronlease_t0() + 2,
                   prev_digest: d1
                 )

        assert r1.sealed_state == :fired_completed
        assert r1.scheduled_utc_sec == cronlease_t0()

        # (2) a seq gap 2 -> 5 on the next admissible tick refuses with the
        # exact expected/got sequence numbers
        assert {:error, %{reason: :tick_seq_gap_refused, wire_code: "CRON-E003"} = r2} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 60,
                   tick_seq: 5,
                   now: cronlease_t0() + 60,
                   prev_digest: d1
                 )

        assert r2.expected_seq == 2
        assert r2.got_seq == 5

        # (3) prev_digest mismatch (and its missing-prev_digest spelling) both
        # disclose the expected digest and seal nothing
        assert {:error, %{reason: :prev_digest_mismatch_refused, wire_code: "CRON-E003"} = r3} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 60,
                   tick_seq: 2,
                   now: cronlease_t0() + 60,
                   prev_digest: "c07-not-the-chain-digest"
                 )

        assert r3.expected_digest == d1
        assert r3.got_digest == "c07-not-the-chain-digest"

        assert {:error,
                %{
                  reason: :prev_digest_mismatch_refused,
                  wire_code: "CRON-E003",
                  expected_digest: ^d1,
                  got_digest: nil
                }} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 60,
                   tick_seq: 2,
                   now: cronlease_t0() + 60
                 )

        # RED WITNESS state closure: every refusal left the committed sequence,
        # the digest chain, and the lease register exactly as the positive
        # control sealed them (zero partial mutation)
        assert {:ok, snap} = CronLease.snapshot(arbiter, sid)
        assert snap.seq == 1
        assert snap.last_digest == d1
        assert snap.active == nil

        # ...and the chain still advances with the correct prev_digest
        assert {:ok, granted} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 120,
                   tick_seq: 2,
                   now: cronlease_t0() + 120,
                   prev_digest: d1
                 )

        assert granted.tick_seq == 2

        assert {:ok, snap2} = CronLease.snapshot(arbiter, sid)
        assert snap2.seq == 2
        assert snap2.last_digest == d1
        assert snap2.active.scheduled_utc_sec == cronlease_t0() + 120
      end

      @tag :pplan_court
      test "RED WITNESS: CRON-E008 overlap refuses tick k+1 and the duplicate trigger; the active lease is preserved undisturbed" do
        arbiter = start_cron_lease!()
        sid = "c07-cron-e008"

        assert {:ok, first} =
                 CronLease.acquire(arbiter, sid, cronlease_t0(),
                   tick_seq: 1,
                   now: cronlease_t0(),
                   ttl: 100
                 )

        assert {:error, %{reason: :lease_overlap_refused, wire_code: "CRON-E008"} = r2} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 60,
                   tick_seq: 2,
                   now: cronlease_t0() + 1
                 )

        assert r2.active_tick == cronlease_t0()
        assert r2.active_tick_seq == 1
        assert r2.active_expires_at == cronlease_t0() + 100

        assert {:error, %{reason: :lease_overlap_refused, detail: :duplicate_trigger_on_live_lease}} =
                 CronLease.acquire(arbiter, sid, cronlease_t0(), tick_seq: 2, now: cronlease_t0() + 1)

        # a completion proof aimed at a tick other than the active one is a
        # typed no-active-lease refusal; the active lease is not disturbed
        assert {:error, %{reason: :no_active_lease}} =
                 CronLease.complete(arbiter, sid, cronlease_t0() + 60, now: cronlease_t0() + 2)

        assert {:ok, sealed} =
                 CronLease.complete(arbiter, sid, cronlease_t0(), now: cronlease_t0() + 2)

        assert sealed.receipt.tick_seq == 1
        assert first.granted_at == cronlease_t0()

        assert {:ok, snap} = CronLease.snapshot(arbiter, sid)
        assert snap.active == nil
        assert snap.seq == 1
        assert snap.last_digest == sealed.digest
        assert snap.ticks[cronlease_t0()].state == :fired_completed
      end

      @tag :pplan_court
      test "TTL expiry compensates exactly once per expired tick through the injected clock" do
        arbiter = start_cron_lease!()
        sid = "c07-cron-ttl"
        parent = self()

        assert {:ok, granted} =
                 CronLease.acquire(arbiter, sid, cronlease_t0(),
                   tick_seq: 1,
                   now: cronlease_t0(),
                   ttl: 10,
                   on_expire: {__MODULE__, :cronlease_compensate_probe, [parent]}
                 )

        assert granted.expires_at == cronlease_t0() + 10

        # completing the still-active lease after its TTL is a typed refusal
        # (compensation owns the tick); no acquire has run, so the expired
        # lease is still the active one and no compensation has fired yet
        assert {:error,
                %{
                  reason: :lease_already_expired,
                  expires_at: expired_at,
                  detail: :compensation_on_next_acquire
                }} =
                 CronLease.complete(arbiter, sid, cronlease_t0(), now: cronlease_t0() + 11)

        assert expired_at == cronlease_t0() + 10

        # detecting acquire past the TTL: the sweep compensates the expired
        # lease synchronously inside the arbiter BEFORE the reply -- the typed
        # refusal discloses the compensation digest and proves the rollback
        # already fired exactly once
        assert {:error, %{reason: :prev_digest_mismatch_refused, expected_digest: d1}} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 60,
                   tick_seq: 2,
                   now: cronlease_t0() + 11,
                   ttl: 10
                 )

        assert_receive {:cronlease_compensated, r1}, 2_000
        assert r1.state == :lease_expired_compensated
        assert r1.scheduled_utc_sec == cronlease_t0()
        assert r1.tick_seq == 1
        assert r1.granted_at == cronlease_t0()
        assert r1.compensated_at == cronlease_t0() + 11
        assert r1.digest == d1

        # the detecting tick is admitted once the disclosed digest is presented
        assert {:ok, granted2} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 60,
                   tick_seq: 2,
                   now: cronlease_t0() + 11,
                   ttl: 10,
                   prev_digest: d1,
                   # the exactly-once law is per-lease: each new lease carries
                   # its own rollback probe, or its expiry compensates without
                   # notifying this test process
                   on_expire: {__MODULE__, :cronlease_compensate_probe, [parent]}
                 )

        assert granted2.tick_seq == 2

        # second cycle: the same exactly-once law on the next tick -- one
        # compensation per expired tick, never two for one tick
        assert {:error,
                %{
                  reason: :lease_already_expired,
                  expires_at: second_expires_at,
                  detail: :compensation_on_next_acquire
                }} =
                 CronLease.complete(arbiter, sid, cronlease_t0() + 60, now: cronlease_t0() + 30)

        assert second_expires_at == cronlease_t0() + 21

        assert {:error, %{reason: :prev_digest_mismatch_refused, expected_digest: d2}} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 120,
                   tick_seq: 3,
                   now: cronlease_t0() + 40
                 )

        assert_receive {:cronlease_compensated, r2}, 2_000
        assert r2.state == :lease_expired_compensated
        assert r2.scheduled_utc_sec == cronlease_t0() + 60
        assert r2.tick_seq == 2
        assert r2.compensated_at == cronlease_t0() + 40
        assert r2.digest == d2

        assert {:ok, granted3} =
                 CronLease.acquire(arbiter, sid, cronlease_t0() + 120,
                   tick_seq: 3,
                   now: cronlease_t0() + 40,
                   ttl: 10,
                   prev_digest: d2
                 )

        assert granted3.tick_seq == 3

        # exactly once, structurally: no third compensation can fire while the
        # tick-3 lease is live, and the sealed terminals can never re-fire
        refute_receive {:cronlease_compensated, _}, 100

        assert {:ok, snap} = CronLease.snapshot(arbiter, sid)
        assert snap.ticks[cronlease_t0()].state == :lease_expired_compensated
        assert snap.ticks[cronlease_t0() + 60].state == :lease_expired_compensated
        assert snap.seq == 3
        assert snap.active.tick_seq == 3
        assert snap.last_digest == d2
      end

      @tag :pplan_court
      test "SEAM: the bounded FOND recovery classifier joins the ash_a2a S42 refusal taxonomy" do
        ticks = Enum.map(1..10, fn i -> cronlease_t0() + 3600 * i end)

        # CRON-E012 positive through the same public function as the refusal:
        # a lawful batch (n <= k_max) replays sequentially, zero attested
        assert {:ok, lawful} = CronLease.classify_missed(:bounded_replay_n, Enum.take(ticks, 2), 2)
        assert lawful.mode == :bounded_replay_n
        assert lawful.catchup == Enum.take(ticks, 2)
        assert lawful.attested == []
        assert lawful.sequential == true

        # CRON-E012 red: 10 missed ticks against a declared K_max of 2 refuse
        # fail-closed (thundering herd), never a silent cap-and-continue
        assert {:error, herd} = CronLease.classify_missed(:bounded_replay_n, ticks, 2)
        assert herd.reason == :thundering_herd_catchup_breach
        assert herd.wire_code == "CRON-E012"
        assert herd.requested_catchup == 10
        assert herd.declared_k_max == 2

        # Cross-repo vocabulary join: the ash_pplan refusal lifts through the
        # total ash_a2a S42 lift without renaming -- the original refusal map
        # (reason atom + wire code) is preserved verbatim as :detail. The
        # closed 18-class taxonomy carries no CRON class yet, so the honest
        # fail-closed landing is BLOCKED_UNKNOWN (:unknown standing), never a
        # silent admit and never a crash.
        lifted = Refusal.from_error({:error, herd}, :cron_lease_classify_missed)
        assert %Refusal{} = lifted
        assert lifted.class == :blocked_unknown
        assert lifted.code == :unclassified_error
        assert lifted.stage == :cron_lease_classify_missed
        assert lifted.detail == herd
        assert lifted.lawful? == true
        assert Refusal.class?(:blocked_unknown)
        assert Refusal.terminal_standing(lifted) == :unknown

        # the direct atom classification agrees with the lifted envelope
        assert Refusal.classify(:thundering_herd_catchup_breach) == :blocked_unknown

        # Anti-vacuity contrast: the same helper and the same call shape
        # classify a shared-vocabulary code positively -- :blocked_unknown
        # above is the taxonomy's real verdict on the CronLease vocabulary,
        # not a dead classifier.
        assert %Refusal{class: :refused_authority, code: :authority_required, stage: :cron_lease_classify_missed} =
                 Refusal.from_error({:error, %{code: :authority_required}}, :cron_lease_classify_missed)
      end
    end
  else
    IO.puts(
      "[SKIP] 07_lease_handover_reactor_court_test.exs: AshPPlan.Cron.Lease not loadable (Hex-pin mode) -- CronLease seam legs not compiled"
    )
  end
end
