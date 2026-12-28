# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.ConsequenceKernelCourtTest do
  @moduledoc """
  Court C15: `AshA2A.ConsequenceKernel` (+ Claims, Canonical it touches).

  Table-driven vectors harvested from the retired black-box tests, deduped to one row per
  distinct (module, input class, expected token). Pure policy modules are driven through their
  public entry points; stateful modules (claim store, prepared store, journal, durable file
  store) are real processes / real files and the assertions read the final stored state back.

  Skipped refusal tokens (not constructible without faking a collaborator or an OS-level
  condition): boom, disk_full, invalid_message, invalid_request, invalid_pid,
  journal_lock_held, journal_lock_timeout, journal_truncated, claim_store_lock_held,
  lock_held, lock_not_found, lock_not_holder, claims_corrupt, actuation_in_flight,
  already_complete (covered as `{:already_complete, r}` only), not_consequential,
  unknown_dispatch_kind (covered), claim_key_missing (depends on app env),
  effect_claim_state_mismatch, effect_claim_not_found (covered), refused.
  """

  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.Claims.Authenticator
  alias AshA2A.ConsequenceKernel.Claims.CrashWindow, as: ClaimCrashWindow
  alias AshA2A.ConsequenceKernel.Claims.Fence, as: ClaimFence
  alias AshA2A.ConsequenceKernel.Claims.Identity, as: ClaimIdentity
  alias AshA2A.ConsequenceKernel.Claims.Independent, as: ClaimIndependent
  alias AshA2A.ConsequenceKernel.Claims.Protocol
  alias AshA2A.ConsequenceKernel.Claims.Receipt, as: ClaimReceipt
  alias AshA2A.ConsequenceKernel.Claims.ReceiptChain, as: ClaimReceiptChain
  alias AshA2A.ConsequenceKernel.Claims.RecoveryGate
  alias AshA2A.ConsequenceKernel.Claims.ReplayEvidence
  alias AshA2A.ConsequenceKernel.Claims.Standing, as: ClaimStanding
  alias AshA2A.ConsequenceKernel.Claims.Subject, as: ClaimSubject
  alias AshA2A.ConsequenceKernel.Claims.Transition, as: ClaimTransition
  alias AshA2A.ConsequenceKernel.Closure.AdmittedTopology
  alias AshA2A.ConsequenceKernel.Closure.CallerPolicy
  alias AshA2A.ConsequenceKernel.Closure.ChicagoAdapter
  alias AshA2A.ConsequenceKernel.Closure.Counterexample
  alias AshA2A.ConsequenceKernel.Closure.DispatcherPolicy
  alias AshA2A.ConsequenceKernel.Closure.EdgeIdentity
  alias AshA2A.ConsequenceKernel.Closure.Evaluation
  alias AshA2A.ConsequenceKernel.Closure.Exceptions
  alias AshA2A.ConsequenceKernel.Closure.GraphEdge
  alias AshA2A.ConsequenceKernel.Closure.GraphReport
  alias AshA2A.ConsequenceKernel.Closure.KernelFilter
  alias AshA2A.ConsequenceKernel.Closure.MigrationTarget
  alias AshA2A.ConsequenceKernel.Closure.Predicate
  alias AshA2A.ConsequenceKernel.Closure.RawEffectEdges
  alias AshA2A.ConsequenceKernel.Closure.Receipt, as: ClosureReceipt
  alias AshA2A.ConsequenceKernel.Closure.ReceiptDigest
  alias AshA2A.ConsequenceKernel.Closure.ReportSchema
  alias AshA2A.ConsequenceKernel.Closure.Status
  alias AshA2A.ConsequenceKernel.Closure.UnresolvedApply
  alias AshA2A.ConsequenceKernel.Closure.ZeroEdgeGuard
  alias AshA2A.ConsequenceKernel.ClosureCourt
  alias AshA2A.ConsequenceKernel.CompleteMediation
  alias AshA2A.ConsequenceKernel.Dispatch.ArchitecturePolicy
  alias AshA2A.ConsequenceKernel.Dispatch.EffectorToken, as: DispatchToken
  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile
  alias AshA2A.ConsequenceKernel.EffectClaimStore.Memory, as: ClaimMemory
  alias AshA2A.ConsequenceKernel.EffectIdentity
  alias AshA2A.ConsequenceKernel.Effects.Dedupe
  alias AshA2A.ConsequenceKernel.ExactSubject
  alias AshA2A.ConsequenceKernel.Guards.BypassClassification
  alias AshA2A.ConsequenceKernel.Guards.CallPathPolicy
  alias AshA2A.ConsequenceKernel.Guards.EntryPolicy
  alias AshA2A.ConsequenceKernel.Guards.MediationReceipt
  alias AshA2A.ConsequenceKernel.Guards.MigrationRegistry
  alias AshA2A.ConsequenceKernel.Guards.RawEffect
  alias AshA2A.ConsequenceKernel.Guards.UnknownOutcomePolicy
  alias AshA2A.ConsequenceKernel.IdentityBundle
  alias AshA2A.ConsequenceKernel.IdentityGuard
  alias AshA2A.ConsequenceKernel.IdentityVersion
  alias AshA2A.ConsequenceKernel.KeyCustody.HmacSha512
  alias AshA2A.ConsequenceKernel.Ocel
  alias AshA2A.ConsequenceKernel.PreparedEffectStore
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Journal
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Memory, as: PreparedMemory
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Transition, as: PreparedTransition
  alias AshA2A.ConsequenceKernel.PreparedRecordCodec
  alias AshA2A.ConsequenceKernel.ReceiptChain, as: KernelReceiptChain
  alias AshA2A.ConsequenceKernel.RefusalCodes
  alias AshA2A.ConsequenceKernel.RefusalRegistry
  alias AshA2A.ConsequenceKernel.RequestIdentity
  alias AshA2A.ConsequenceKernel.Runtime.CrashWindow, as: RuntimeCrashWindow
  alias AshA2A.ConsequenceKernel.Runtime.EffectorToken, as: RuntimeToken
  alias AshA2A.ConsequenceKernel.Runtime.OutcomeStage
  alias AshA2A.ConsequenceKernel.Runtime.PrepareStage
  alias AshA2A.ConsequenceKernel.Runtime.PreparedDigest
  alias AshA2A.ConsequenceKernel.Runtime.ReconciliationStage
  alias AshA2A.ConsequenceKernel.Runtime.ReleaseStage
  alias AshA2A.ConsequenceKernel.Runtime.StoreHandle
  alias AshA2A.ConsequenceKernel.Standing, as: KernelStanding
  alias AshA2A.ConsequenceKernel.Wire
  alias AshA2A.Identity.Canonical
  alias AshA2A.Identity.Canonical.Migration
  alias AshA2A.Genesis.HeuristicQuarantine
  alias AshA2A.Genesis.Ingress

  @claim_key32 "0123456789abcdef0123456789abcdef"
  @key32 String.duplicate("k", 32)
  @other32 String.duplicate("z", 32)

  # -- shared vectors ---------------------------------------------------------------------

  @raw %{caller: AshA2A.Agent, callee: AshA2A.Dispatcher, kind: :dispatcher}
  @kernel_edge %{
    caller: AshA2A.ConsequenceKernel.Runtime.Pipeline,
    callee: AshA2A.Dispatcher,
    kind: :dispatcher
  }
  @observe_edge %{caller: AshA2A.Agent, callee: AshA2A.Dispatcher, kind: :observe}

  # {module, function, args, expected}: one row per distinct (module, input class, token).
  @pure [
    # EntryPolicy (old c1_w4b change/observe/external/unknown x kernel/agent/dispatcher/test)
    {EntryPolicy, :admit, [:observe, :observation], :ok},
    {EntryPolicy, :admit, [:observe, :kernel], :ok},
    {EntryPolicy, :admit, [:change, :kernel], :ok},
    {EntryPolicy, :admit, [:external_do, :kernel], :ok},
    {EntryPolicy, :admit, [:unknown, :kernel], {:error, :consequence_unclassified}},
    {EntryPolicy, :admit, [:unknown, :observation], {:error, :consequence_unclassified}},
    {EntryPolicy, :admit, [:change, :agent], {:error, :consequence_kernel_required}},
    {EntryPolicy, :admit, [:change, :dispatcher], {:error, :consequence_kernel_required}},
    {EntryPolicy, :admit, [:external_do, :observation], {:error, :consequence_kernel_required}},
    {EntryPolicy, :admit, [:external_do, nil], {:error, :consequence_kernel_required}},
    {EntryPolicy, :admit, [:observe, :dispatcher], {:error, :invalid_consequence}},
    {EntryPolicy, :admit, [:observe, nil], {:error, :invalid_consequence}},
    {EntryPolicy, :admit, [:bogus, :kernel], {:error, :invalid_consequence}},
    # RawEffect
    {RawEffect, :admit, [%{consequence: :change, fence: true}], :ok},
    {RawEffect, :admit, [%{consequence: :external_do, fence: true}], :ok},
    {RawEffect, :admit, [%{consequence: :observe, observation_only: true}], :ok},
    {RawEffect, :admit, [%{consequence: :change, fence: false}], {:error, :raw_effect_path}},
    {RawEffect, :admit, [%{consequence: :observe}], {:error, :raw_effect_path}},
    {RawEffect, :admit, [%{consequence: :unknown}], {:error, :consequence_unclassified}},
    {RawEffect, :admit, [%{}], {:error, :raw_effect_path}},
    # CallPathPolicy
    {CallPathPolicy, :admit, [:change, :kernel], :ok},
    {CallPathPolicy, :admit, [:external_do, :kernel], :ok},
    {CallPathPolicy, :admit, [:observe, :agent_observation], :ok},
    {CallPathPolicy, :admit, [:observe, :kernel], :ok},
    {CallPathPolicy, :admit, [:change, :agent_observation], {:error, :raw_effect_path}},
    {CallPathPolicy, :admit, [:external_do, :dispatcher], {:error, :raw_effect_path}},
    {CallPathPolicy, :admit, [:unknown, :kernel], {:error, :raw_effect_path}},
    # BypassClassification
    {BypassClassification, :classify, [:observe], :non_consequential},
    {BypassClassification, :classify, [:change], :consequential},
    {BypassClassification, :classify, [:external_do], :consequential},
    {BypassClassification, :classify, [:unknown], :unclassified},
    # UnknownOutcomePolicy
    {UnknownOutcomePolicy, :next, [:unknown_outcome, :retry], {:error, :reconciliation_required}},
    {UnknownOutcomePolicy, :next, [:unknown_outcome, :reconcile], {:ok, :reconcile}},
    {UnknownOutcomePolicy, :next, [:unknown_outcome, :compensate], {:ok, :compensate}},
    {UnknownOutcomePolicy, :next, [:completed, :retry], {:ok, :terminal}},
    {UnknownOutcomePolicy, :next, [:failed, :retry], {:ok, :terminal}},
    {UnknownOutcomePolicy, :next, [:applying, :retry], {:error, :invalid_outcome}},
    # CompleteMediation (kernel_bypass)
    {CompleteMediation, :admit_call_path, [[AshA2A.Dispatcher]], {:error, :kernel_bypass}},
    {CompleteMediation, :admit_call_path, [[Enum, AshA2A.Effector]], {:error, :kernel_bypass}},
    {CompleteMediation, :admit_call_path, [[AshA2A.C2.Effector]], {:error, :kernel_bypass}},
    {CompleteMediation, :admit_call_path, [[Enum, String]], :ok},
    {CompleteMediation, :admit_call_edge,
     [%{caller: "a", callee: "Elixir.AshA2A.ConsequenceKernel.Runtime.Pipeline"}],
     {:ok, :kernel_mediated}},
    {CompleteMediation, :admit_call_edge, [%{caller: "a", callee: AshA2A.Dispatcher}],
     {:error, :legacy_bypass}},
    {CompleteMediation, :admit_call_edge, [%{caller: "", callee: "b"}],
     {:error, :incomplete_call_edge}},
    {CompleteMediation, :admit_call_edge, [%{caller: "a", callee: "b", operation: "dispatch"}],
     {:error, :direct_consequence_operation}},
    {CompleteMediation, :admit_call_edge, [%{caller: "a", callee: "b"}],
     {:ok, :non_consequence_edge}},
    # ArchitecturePolicy
    {ArchitecturePolicy, :violations, ["x = AshA2A.Dispatcher.dispatch(a)"],
     ["AshA2A.Dispatcher.dispatch("]},
    {ArchitecturePolicy, :violations, ["Ash.create(r) ; Ash.destroy(r)"],
     ["Ash.create(", "Ash.destroy("]},
    {ArchitecturePolicy, :violations, ["Enum.map([], & &1)"], []},
    # Claims.Transition
    {ClaimTransition, :admit, [:claimed, :doing], :ok},
    {ClaimTransition, :admit, [:doing, :completed], :ok},
    {ClaimTransition, :admit, [:doing, :failed], :ok},
    {ClaimTransition, :admit, [:doing, :unknown_outcome], :ok},
    {ClaimTransition, :admit, [:unknown_outcome, :reconciled_completed], :ok},
    {ClaimTransition, :admit, [:unknown_outcome, :reconciled_not_applied], :ok},
    {ClaimTransition, :admit, [:unknown_outcome, :reconciled_unknown], :ok},
    {ClaimTransition, :admit, [:completed, :doing], {:error, :effect_claim_transition_refused}},
    {ClaimTransition, :admit, [:claimed, :completed], {:error, :effect_claim_transition_refused}},
    {ClaimTransition, :admit, [:doing, :claimed], {:error, :effect_claim_transition_refused}},
    {ClaimTransition, :admit, [:unknown_outcome, :completed],
     {:error, :effect_claim_transition_refused}},
    {ClaimTransition, :admit, [:failed, :doing], {:error, :effect_claim_transition_refused}},
    # Claims.RecoveryGate
    {RecoveryGate, :retry, [:reconciled_not_applied], :ok},
    {RecoveryGate, :retry, [:unknown_outcome], {:error, :retry_forbidden_until_reconciliation}},
    {RecoveryGate, :retry, [:doing], {:error, :retry_forbidden_while_doing}},
    {RecoveryGate, :retry, [:completed], {:error, :already_completed}},
    {RecoveryGate, :retry, [:reconciled_completed], {:error, :already_completed}},
    {RecoveryGate, :retry, [:reconciled_unknown], {:error, :retry_not_admitted}},
    # Claims.Subject
    {ClaimSubject, :bind,
     [
       %{
         prepared_digest: "sha512:" <> String.duplicate("a", 128),
         instance: %{subject_digest: "sha512:" <> String.duplicate("b", 128)}
       },
       %{
         prepared_digest: "sha512:" <> String.duplicate("a", 128),
         subject_digest: "sha512:" <> String.duplicate("b", 128)
       }
     ], :ok},
    {ClaimSubject, :bind,
     [
       %{
         prepared_digest: "sha512:" <> String.duplicate("a", 128),
         instance: %{subject_digest: "sha512:" <> String.duplicate("b", 128)}
       },
       %{
         prepared_digest: "sha512:" <> String.duplicate("a", 128),
         subject_digest: "sha512:" <> String.duplicate("c", 128)
       }
     ], {:error, :effect_claim_exact_subject_mismatch}},
    {ClaimSubject, :bind,
     [
       %{
         prepared_digest: "sha512:" <> String.duplicate("a", 128),
         instance: %{subject_digest: "sha512:" <> String.duplicate("b", 128)}
       },
       %{
         prepared_digest: "sha512:" <> String.duplicate("d", 128),
         subject_digest: "sha512:" <> String.duplicate("b", 128)
       }
     ], {:error, :effect_claim_exact_subject_mismatch}},
    {ClaimSubject, :bind, [%{}, %{}], {:error, :effect_claim_subject_invalid}},
    # Claims.Independent / Fence
    {ClaimIndependent, :admit, ["req", "claim"], :ok},
    {ClaimIndependent, :admit, ["same", "same"], {:error, :independent_effect_claim_required}},
    {ClaimIndependent, :admit, [1, "claim"], {:error, :independent_effect_claim_required}},
    {ClaimFence, :admit,
     [
       %{
         request_claim: "r",
         effect_claim: "e",
         prepared_digest: "sha512:" <> String.duplicate("a", 128),
         claimed_prepared_digest: "sha512:" <> String.duplicate("a", 128)
       }
     ], :ok},
    {ClaimFence, :admit,
     [
       %{
         request_claim: "r",
         effect_claim: "e",
         prepared_digest: "sha512:" <> String.duplicate("a", 128),
         claimed_prepared_digest: "sha512:" <> String.duplicate("d", 128)
       }
     ], {:error, :prepared_digest_mismatch}},
    {ClaimFence, :admit, [%{request_claim: "r"}], {:error, :claim_fence_refused}},
    {ClaimFence, :admit, [:junk], {:error, :claim_fence_refused}},
    # Claims.CrashWindow / Runtime.CrashWindow
    {ClaimCrashWindow, :classify, [:before_do], :not_applied},
    {ClaimCrashWindow, :classify, [:after_do_before_receipt], :unknown_outcome},
    {ClaimCrashWindow, :classify, [:after_receipt], :recorded},
    {ClaimCrashWindow, :classify, [:never_heard_of_it], :unknown_outcome},
    {RuntimeCrashWindow, :disposition, [:prepared], :safe_to_release},
    {RuntimeCrashWindow, :disposition, [:claimed], :safe_to_release},
    {RuntimeCrashWindow, :disposition, [:applying], :unknown_outcome},
    {RuntimeCrashWindow, :disposition, [:unknown_outcome], :reconcile_required},
    {RuntimeCrashWindow, :disposition, [:completed], :terminal},
    {RuntimeCrashWindow, :disposition, [:compensated], :terminal},
    {RuntimeCrashWindow, :disposition, [:mystery], :refuse},
    # Claims.Identity
    {ClaimIdentity, :bind, [1, "e", "p", "s"], {:error, :invalid_claim_identity}},
    {ClaimIdentity, :bind, ["r", nil, "p", "s"], {:error, :invalid_claim_identity}},
    # Claims.ReceiptChain
    {ClaimReceiptChain, :append, [:root, %{}], {:error, :invalid_receipt_chain}},
    {ClaimReceiptChain, :append, ["sha512:root", :not_a_map], {:error, :invalid_receipt_chain}},
    {ClaimReceipt, :verify_chain, [:not_a_list], {:error, :receipt_chain_invalid}},
    # ReplayEvidence
    {ReplayEvidence, :derive, [%{claim_id: "c"}], {:error, :insufficient_replay_evidence}},
    {ReplayEvidence, :verify, [%{}, :not_a_map], {:error, :replay_evidence_mismatch}},
    # Kernel Standing
    {KernelStanding, :derive, [%{outcome: :observed, receipt_verified?: true}], {:ok, :evidenced}},
    {KernelStanding, :derive, [%{outcome: :unknown}], {:error, :standing_unknown_outcome}},
    {KernelStanding, :derive, [%{outcome: :observed, receipt_verified?: false}],
     {:error, :standing_evidence_missing}},
    {KernelStanding, :derive, [%{}], {:error, :standing_evidence_missing}},
    # Identity guards / version / subject drift
    {IdentityVersion, :admit, ["sa2a.c1.identity.v1"], :ok},
    {IdentityVersion, :admit, ["sa2a.c1.identity.v0"], {:error, :canonical_schema_tag_required}},
    {IdentityVersion, :admit, [nil], {:error, :canonical_schema_tag_required}},
    {IdentityGuard, :admit,
     [
       %{
         request_id: "sha512:" <> String.duplicate("a", 128),
         effect_id: "sha512:" <> String.duplicate("b", 128),
         subject_digest: "sha512:" <> String.duplicate("c", 128)
       }
     ], :ok},
    {IdentityGuard, :admit,
     [
       %{
         request_id: "sha256:short",
         effect_id: "sha256:" <> String.duplicate("b", 64),
         subject_digest: "sha256:" <> String.duplicate("c", 64)
       }
     ], {:error, :prepared_record_identity_mismatch}},
    {IdentityGuard, :admit, [%{}], {:error, :prepared_record_identity_mismatch}},
    {ExactSubject, :bind, ["subject", "subject"], :ok},
    {ExactSubject, :bind, ["subject", "projected"], {:error, :prepared_record_identity_mismatch}},
    {ExactSubject, :admit, [%{"a" => 1}, "sha512:" <> String.duplicate("0", 128)], {:error, :canonical_digest_mismatch}},
    # Canonical + Migration (refusal tokens)
    {Canonical, :digest, [%{"a" => 1.5}], {:error, :canonical_float_forbidden}},
    {Canonical, :digest, [%{"a" => :an_atom}], {:error, :canonical_type_forbidden}},
    {Canonical, :digest, [%{1 => 2}], {:error, :canonical_key_type_forbidden}},
    {Canonical, :digest, [%{"a" => 1, a: 2}], {:error, :canonical_key_collision}},
    {Canonical, :digest, [%{"a" => 9_007_199_254_740_992}],
     {:error, :canonical_integer_out_of_range}},
    {Canonical, :digest, [%{"a" => <<255>>}], {:error, :canonical_invalid_utf8}},
    {Migration, :tagged_digest, [:not_binary, %{}], {:error, :canonical_schema_tag_required}},
    {EffectIdentity, :derive, ["sha512:" <> String.duplicate("0", 128), %{"x" => 1.5}], {:error, :canonical_float_forbidden}},
    {RequestIdentity, :derive, [%{"x" => 1.5}], {:error, :canonical_float_forbidden}},
    # Closure scalar policies
    {DispatcherPolicy, :classify, [:dispatch], :consequence},
    {DispatcherPolicy, :classify, [:dispatch_observe], :observation},
    {DispatcherPolicy, :classify, [:teleport], {:error, {:refused, :unknown_dispatch_kind, :teleport}}},
    {DispatcherPolicy, :classify, ["dispatch"],
     {:error, {:refused, :unknown_dispatch_kind, "dispatch"}}},
    {CallerPolicy, :kernel?, [AshA2A.ConsequenceKernel.Runtime.Pipeline], true},
    {CallerPolicy, :kernel?, ["Elixir.AshA2A.ConsequenceKernel"], true},
    {CallerPolicy, :kernel?, [AshA2A.Agent], false},
    {AdmittedTopology, :admitted?, [AshA2A.ConsequenceKernel.Runtime.Pipeline, :effect], true},
    {AdmittedTopology, :admitted?, [AshA2A.Agent, :effect], false},
    {AdmittedTopology, :admitted?, [AshA2A.Agent, :dispatcher], false},
    {AdmittedTopology, :admitted?, [AshA2A.Agent, :dynamic_effect], false},
    {AdmittedTopology, :admitted?, [AshA2A.Agent, :observe], true},
    {AdmittedTopology, :admitted?, [AshA2A.Agent, :bogus], false},
    {Status, :from_edges, [[]], :closed},
    {Status, :from_edges, [[@raw]], :open},
    {Evaluation, :closed?, [[]], true},
    {Evaluation, :closed?, [[@raw]], false},
    {ZeroEdgeGuard, :admit, [[]], :ok},
    {ZeroEdgeGuard, :admit, [[@raw, @raw]], {:error, {:raw_effect_edges, 2}}},
    {Counterexample, :minimal, [[]], nil},
    {Counterexample, :minimal, [[:first, :second]], :first},
    {MigrationTarget, :for_kind, [:observe], :dispatch_observe},
    {MigrationTarget, :for_kind, [:effect], :consequence_kernel},
    {ReportSchema, :valid?, [%{edges: []}], true},
    {ReportSchema, :valid?, [%{edges: :nope}], false},
    {ReportSchema, :valid?, [[]], false},
    {EdgeIdentity, :key, [@raw], {AshA2A.Agent, AshA2A.Dispatcher, :dispatcher}},
    {ChicagoAdapter, :evaluate, [:junk], {:error, :invalid_chicago_report}},
    {ChicagoAdapter, :evaluate, [%{edges: :not_a_list}], {:error, :invalid_chicago_report}},
    {ChicagoAdapter, :evaluate, [%{edges: [@kernel_edge, @observe_edge]}],
     {:ok, :zero_consequential_raw_effect_edges}},
    {ChicagoAdapter, :evaluate, [[@kernel_edge]], {:ok, :zero_consequential_raw_effect_edges}},
    {Predicate, :evaluate, [[]], {:ok, :zero_consequential_raw_effect_edges}},
    {Predicate, :evaluate, [[@kernel_edge, @observe_edge]],
     {:ok, :zero_consequential_raw_effect_edges}},
    # Migration registry
    {MigrationRegistry, :target, [:agent_observe], {:ok, :dispatch_observe}},
    {MigrationRegistry, :target, [:command_bus_change], {:ok, :kernel}},
    {MigrationRegistry, :target, [:command_bus_external_do], {:ok, :kernel}},
    {MigrationRegistry, :target, [:unregistered_edge], :error},
    # Refusal registry
    {RefusalRegistry, :classify, [:kernel_bypass], {:ok, :blocked_architecture}},
    {RefusalRegistry, :classify, [:canonical_float_forbidden], {:ok, :blocked_invalid}},
    {RefusalRegistry, :classify, [:consequence_unclassified], {:ok, :blocked_policy}},
    {RefusalRegistry, :classify, [:prepared_record_identity_mismatch], {:ok, :blocked_integrity}},
    {RefusalRegistry, :classify, [:standing_unknown_outcome], {:ok, :blocked_state}},
    {RefusalRegistry, :classify, [:not_a_registered_code], :error},
    {RefusalCodes, :known?, [:kernel_bypass], true},
    {RefusalCodes, :known?, [:not_a_registered_code], false},
    # Runtime identity/digest accessors
    {PreparedDigest, :fetch, [%{prepared_digest: "sha512:" <> String.duplicate("a", 128)}],
     {:ok, "sha512:" <> String.duplicate("a", 128)}},
    {PreparedDigest, :fetch, [%{prepared_digest: ""}], {:error, :prepared_digest_missing}},
    {PreparedDigest, :fetch, [%{}], {:error, :prepared_digest_missing}}
  ]

  @prepared_ok [
    {:prepared, :claimed},
    {:prepared, :refused},
    {:prepared, :released},
    {:claimed, :applying},
    {:claimed, :released},
    {:applying, :completed},
    {:applying, :unknown_outcome},
    {:unknown_outcome, :reconciled},
    {:unknown_outcome, :compensated}
  ]

  @prepared_refused [
    {:unknown_outcome, :released},
    {:unknown_outcome, :completed},
    {:released, :claimed},
    {:reconciled, :applying},
    {:prepared, :completed},
    {:prepared, :applying},
    {:prepared, :unknown_outcome},
    {:completed, :released},
    {:completed, :applying},
    {:compensated, :applying},
    {:claimed, :unknown_outcome},
    {:claimed, :completed},
    {:applying, :released},
    {:applying, :claimed},
    {:refused, :claimed}
  ]

  # -- helpers ----------------------------------------------------------------------------

  setup do
    claims = start_supervised!(Supervisor.child_spec({ClaimMemory, []}, id: :c15_claims))
    prepared = start_supervised!(Supervisor.child_spec({PreparedMemory, []}, id: :c15_prepared))
    %{claims: claims, prepared: prepared}
  end

  defp fresh_dir do
    dir = Path.join([File.cwd!(), "_build", "court15_#{System.unique_integer([:positive])}"])
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp sha512_fixture(label),
    do: "sha512:" <> Base.encode16(:crypto.hash(:sha512, label), case: :lower)

  defp claim_prepared(n, request \\ nil) do
    %{
      prepared_digest: sha512_fixture("prep-#{n}"),
      instance: %{
        request_id: request || "req-#{n}",
        effect_id: "eff-#{n}",
        subject_digest: sha512_fixture("subj-#{n}")
      }
    }
  end

  defp claim_opts(store), do: [claim_store: ClaimMemory, claim_store_handle: store, claim_key: @claim_key32]

  defp sealed_prepared(n) do
    %{
      prepared_digest: sha512_fixture("seal-#{n}"),
      instance: %{
        request_id: sha512_fixture("req-#{n}"),
        effect_id: sha512_fixture("eff-#{n}"),
        subject_digest: sha512_fixture("subj-#{n}")
      },
      authority_epoch: 3,
      consequence_class: :change
    }
  end

  defp seal_opts(key), do: [key_provider: HmacSha512, key_opts: [key: key]]

  defp put_state(pstore, digest, state),
    do: assert(:ok = PreparedMemory.put(pstore, %{digest: digest, state: state}))

  defp stored_state(pstore, digest) do
    {:ok, %{state: state}} = PreparedMemory.fetch(pstore, digest)
    state
  end

  # -- pure tables ------------------------------------------------------------------------

  test "pure policy vectors: every (module, input class) yields the pinned token" do
    for {module, fun, args, expected} <- @pure do
      assert apply(module, fun, args) == expected,
             "#{inspect(module)}.#{fun}(#{inspect(args)}) expected #{inspect(expected)}"
    end
  end

  test "RED WITNESS: a wrong expectation does not hold, so the vector table can fail" do
    assert {:error, _} = EntryPolicy.admit(:change, :agent)
    assert {:error, _} = RawEffect.admit(%{consequence: :change, fence: false})
    assert {:error, _} = ClaimTransition.admit(:completed, :doing)
    assert {:error, _} = CompleteMediation.admit_call_path([AshA2A.Dispatcher])
    assert {:error, :canonical_float_forbidden} = Canonical.digest(%{"a" => 1.5})
  end

  # -- closure ----------------------------------------------------------------------------

  test "RED WITNESS: a raw dispatcher edge outside the kernel opens the closure and is refused" do
    assert {:error, {:raw_effect_edges, [edge]}} =
             Predicate.evaluate([@raw, @kernel_edge, @observe_edge])

    assert %GraphEdge{caller: AshA2A.Agent, callee: AshA2A.Dispatcher, kind: :dispatcher} = edge

    assert %{standing: :refused, raw_edges: 1} == ClosureReceipt.issue([@raw, @kernel_edge])

    assert %{standing: :derived, predicate: :zero_consequential_raw_effect_edges, raw_edges: 0} ==
             ClosureReceipt.issue([@kernel_edge, @observe_edge])

    assert {:error, {:raw_effect_edges, [%GraphEdge{}]}} = ChicagoAdapter.evaluate(%{edges: [@raw]})
    assert {:error, {:raw_effect_edges, [%GraphEdge{}]}} = ChicagoAdapter.evaluate([@raw])
  end

  test "closure edge plumbing: normalize, filter, dedupe, unresolved apply, digest" do
    assert [%GraphEdge{source: nil}] = GraphReport.normalize([@raw])

    assert [%GraphEdge{source: "lib/x.ex:1"}] =
             GraphReport.normalize([Map.put(@raw, :source, "lib/x.ex:1")])

    struct_edge = %GraphEdge{caller: AshA2A.Agent, callee: :x, kind: :effect}
    assert [^struct_edge] = GraphReport.normalize([struct_edge])

    assert [@raw] == KernelFilter.outside([@raw, @kernel_edge])

    assert [%GraphEdge{kind: :dispatcher}] = RawEffectEdges.from_report([@raw, @kernel_edge, @observe_edge])

    assert [] == RawEffectEdges.from_report([@kernel_edge, @observe_edge])

    assert %GraphEdge{caller: AshA2A.Agent, callee: :unresolved_apply, kind: :dynamic_effect, source: "s"} =
             UnresolvedApply.edge(AshA2A.Agent, "s")

    assert {:error, {:raw_effect_edges, [%GraphEdge{callee: :unresolved_apply}]}} =
             Predicate.evaluate([UnresolvedApply.edge(AshA2A.Agent, "lib/a.ex:3")])

    duplicated = [@raw, Map.put(@raw, :source, "elsewhere"), @observe_edge]
    assert [first, second] = Dedupe.edges(duplicated)
    assert first == @raw
    assert second == @observe_edge

    d1 = ReceiptDigest.digest([@raw])
    assert d1 == ReceiptDigest.digest([@raw])
    assert d1 != ReceiptDigest.digest([@kernel_edge])
    assert d1 =~ ~r/\Asha512:[0-9a-f]{128}\z/
  end

  test "closure exceptions are exact, unique and name their proving court; entry points pinned" do
    edges = Exceptions.edges()
    ids = Enum.map(edges, & &1.id)
    assert ids == Enum.uniq(ids)

    for e <- edges do
      assert is_binary(e.caller) and is_binary(e.callee) and is_atom(e.class)
      assert String.starts_with?(e.court, "test/")
    end

    sites = Exceptions.dynamic_sites()
    site_ids = Enum.map(sites, & &1.id)
    assert site_ids == Enum.uniq(site_ids)
    assert "AshA2A.Agent" in Exceptions.dynamic_sensitive_prefixes()

    assert ClosureCourt.sole_path() == AshA2A.ConsequenceKernel.Runtime.Pipeline
    kinds = Enum.map(ClosureCourt.entry_points(), & &1.kind)
    assert :dispatcher in kinds and :brce_anchor in kinds
  end

  # -- canonical / identity ---------------------------------------------------------------

  test "canonical digests: depth cap, format, determinism, tagged separation" do
    deep = Enum.reduce(1..40, 1, fn _, acc -> [acc] end)
    assert {:error, :canonical_depth_exceeded} = Canonical.digest(%{"d" => deep})

    assert {:ok, d} = Canonical.digest(%{"a" => 1, "b" => [true, nil, "x"]})
    assert d =~ ~r/\Asha256:[0-9a-f]{64}\z/
    assert {:ok, ^d} = Canonical.digest(%{"b" => [true, nil, "x"], "a" => 1})

    assert {:ok, wd} = Wire.digest(%{"a" => 1, "b" => [true, nil, "x"]})
    assert wd =~ ~r/\Asha512:[0-9a-f]{128}\z/
    assert {:ok, ^wd} = Wire.digest(%{"b" => [true, nil, "x"], "a" => 1})
    assert {:ok, "{\"a\":1}"} = Wire.encode(%{"a" => 1})

    assert {:ok, tagged_a} = Migration.tagged_digest("tag.a", %{"v" => 1})
    assert {:ok, tagged_b} = Migration.tagged_digest("tag.b", %{"v" => 1})
    assert tagged_a != tagged_b
    assert :ok = Migration.verify("tag.a", %{"v" => 1}, tagged_a)
    assert {:error, :canonical_digest_mismatch} = Migration.verify("tag.a", %{"v" => 2}, tagged_a)
  end

  test "identity bundle: request, effect and subject digests are separate and bound" do
    assert {:ok, %{request_id: r, effect_id: e, subject_digest: s}} =
             IdentityBundle.build(%{"q" => 1}, %{"do" => "x"}, %{"who" => "a"})

    assert r != e and e != s and r != s
    assert :ok = IdentityGuard.admit(%{request_id: r, effect_id: e, subject_digest: s})

    assert {:ok, %{request_id: ^r, effect_id: e2}} =
             IdentityBundle.build(%{"q" => 1}, %{"do" => "y"}, %{"who" => "a"})

    assert e2 != e

    assert {:ok, %{request_id: r2}} = IdentityBundle.build(%{"q" => 2}, %{"do" => "x"}, %{"who" => "a"})
    assert r2 != r

    assert {:error, :canonical_float_forbidden} =
             IdentityBundle.build(%{"q" => 1}, %{"do" => 1.5}, %{"who" => "a"})

    assert :ok = ExactSubject.admit(%{"who" => "a"}, s)
  end

  test "refusal registry is total: every code classifies and the canonical codes are registered" do
    for code <- RefusalRegistry.codes() do
      assert RefusalRegistry.known?(code)
      assert {:ok, class} = RefusalRegistry.classify(code)
      assert is_atom(class)
    end

    for code <- [
          :canonical_float_forbidden,
          :canonical_depth_exceeded,
          :canonical_type_forbidden,
          :canonical_key_type_forbidden,
          :canonical_key_collision,
          :canonical_schema_tag_required,
          :canonical_digest_mismatch,
          :kernel_bypass,
          :standing_unknown_outcome,
          :consequence_unclassified,
          :prepared_record_identity_mismatch
        ] do
      assert code in RefusalRegistry.codes()
    end
  end

  # -- dispatch/guard structs -------------------------------------------------------------

  test "mediation receipts, effector tokens and OCEL projection carry the admitted facts" do
    assert %MediationReceipt{consequence: :change, route: :kernel, admitted: true, refusal: nil} =
             MediationReceipt.admitted(:change, :kernel)

    assert %MediationReceipt{admitted: false, refusal: :raw_effect_path} =
             MediationReceipt.refused(:change, :agent, :raw_effect_path)

    digest = "sha512:" <> String.duplicate("d", 128)

    assert %DispatchToken{exact_subject: "s", prepared_digest: ^digest} =
             DispatchToken.mint("s", digest)

    assert_raise FunctionClauseError, fn -> apply(DispatchToken, :mint, [:s, digest]) end

    prepared = %{
      prepared_digest: digest,
      instance: %{request_id: "r", effect_id: "e", subject_digest: "s"}
    }

    assert %RuntimeToken{request_id: "r", effect_id: "e", prepared_digest: ^digest, owner: :me} =
             RuntimeToken.issue(prepared, :me)

    assert %{
             "ocel:type" => "SA2A.Consequence",
             "effect_id" => "e",
             "prepared_digest" => digest,
             "outcome" => "unknown_outcome",
             "subject_digest" => "s"
           } == Ocel.project(prepared, :unknown_outcome)
  end

  test "kernel receipt chain links to its predecessor" do
    assert {:ok, a} = KernelReceiptChain.next("sha512:root", %{"n" => 1})
    assert a =~ ~r/\Asha512:[0-9a-f]{128}\z/
    assert {:ok, b} = KernelReceiptChain.next(a, %{"n" => 1})
    assert {:ok, ^a} = KernelReceiptChain.next("sha512:root", %{"n" => 1})
    assert a != b
  end

  # -- claims: authenticator / receipts / standing ----------------------------------------

  defp issue_claim(n) do
    Authenticator.issue(
      %{
        request_id: "req-#{n}",
        effect_id: "eff-#{n}",
        prepared_digest: sha512_fixture("prep-#{n}"),
        subject_digest: sha512_fixture("subj-#{n}"),
        owner: "worker-#{n}"
      },
      @claim_key32
    )
  end

  test "claim authenticator: issue verifies; key, attrs and field tamper are refused" do
    assert {:ok, c} = issue_claim(1)
    assert c.state == :claimed
    assert :ok = Authenticator.verify(c, @claim_key32)

    assert {:ok, c_again} =
             ClaimIdentity.bind("req-1", "eff-1", sha512_fixture("prep-1"), sha512_fixture("subj-1"))

    assert c.claim_id == c_again

    assert {:error, :effect_claim_authentication_failed} =
             Authenticator.verify(c, "fedcba9876543210fedcba9876543210")
    assert {:error, :effect_claim_authentication_failed} = Authenticator.verify(%{c | effect_id: "other"}, @claim_key32)
    assert {:error, :effect_claim_authentication_failed} = Authenticator.verify(%{c | mac: "00"}, @claim_key32)
    assert {:error, :effect_claim_authentication_failed} = Authenticator.verify(:not_a_claim, @claim_key32)

    # state is deliberately outside the MAC
    assert :ok = Authenticator.verify(%{c | state: :completed}, @claim_key32)

    assert {:error, :effect_claim_key_invalid} = Authenticator.issue(%{}, "short")

    assert {:error, :effect_claim_attrs_incomplete} =
             Authenticator.issue(%{request_id: "r", effect_id: "e"}, @claim_key32)

    assert {:error, :invalid_claim_identity} =
             Authenticator.issue(
               %{request_id: 1, effect_id: "e", prepared_digest: "p", subject_digest: "s", owner: :o},
               @claim_key32
             )
  end

  test "claim receipts chain from the root; reorder and tamper break the chain" do
    assert {:ok, c} = issue_claim(2)
    assert {:ok, r1} = ClaimReceipt.build(c, :claimed)
    assert r1["previous"] == "sha512:root"
    assert {:ok, r2} = ClaimReceipt.build(c, :doing, r1["chain_digest"])

    # Empty chain is refused fail-closed (zero evidenced links)
    assert {:error, :receipt_chain_invalid} = ClaimReceipt.verify_chain([])
    assert :ok = ClaimReceipt.verify_chain([r1])
    assert :ok = ClaimReceipt.verify_chain([r1, r2])
    assert {:error, :receipt_chain_invalid} = ClaimReceipt.verify_chain([r2, r1])
    assert {:error, :receipt_chain_invalid} = ClaimReceipt.verify_chain([r1, %{r2 | "event" => "completed"}])
    assert {:error, :receipt_chain_invalid} = ClaimReceipt.verify_chain([Map.put(r1, "chain_digest", sha512_fixture("tampered"))])
  end

  # -- claims protocol over a real claim store --------------------------------------------

  test "claim protocol success path: claimed -> doing -> completed with a verifying chain",
       %{claims: store} do
    p = claim_prepared(10)
    assert {:ok, ctx} = Protocol.claim(p, "worker-1", claim_opts(store))
    assert :ok = Protocol.begin_do(ctx)
    assert :ok = Protocol.record_outcome(ctx, {:ok, :applied})

    assert {:ok, %{state: :completed} = c} = ClaimMemory.fetch(store, ctx.claim_id)
    assert {:ok, %{claim_id: cid}} = ClaimMemory.fetch_effect(store, "eff-10")
    assert cid == ctx.claim_id

    assert {:ok, rs} = Protocol.receipts(ctx)
    assert Enum.map(rs, & &1["event"]) == ["claimed", "doing", "completed"]
    assert :ok = ClaimReceipt.verify_chain(rs)

    replay = ReplayEvidence.derive(c)
    assert %{authority: :none, effect_id: "eff-10"} = replay

    assert {:ok, :evidenced} = ClaimStanding.derive(c, rs, replay, :completed, @claim_key32)
    assert {:ok, :evidenced} = ClaimStanding.derive(c, rs, replay, :reconciled_completed, @claim_key32)

    assert {:error, :standing_unknown_outcome} = ClaimStanding.derive(c, rs, replay, :unknown_outcome, @claim_key32)
    assert {:error, :standing_unknown_outcome} = ClaimStanding.derive(c, rs, replay, :reconciled_unknown, @claim_key32)
    assert {:error, :standing_not_established} = ClaimStanding.derive(c, rs, replay, :doing, @claim_key32)

    assert {:error, :replay_evidence_mismatch} =
             ClaimStanding.derive(c, rs, %{replay | effect_id: "forged"}, :completed, @claim_key32)

    assert {:error, :effect_claim_authentication_failed} =
             ClaimStanding.derive(c, rs, replay, :completed, "fedcba9876543210fedcba9876543210")

    tampered = [Map.put(hd(rs), "event", "completed") | tl(rs)]
    assert {:error, :receipt_chain_invalid} = ClaimStanding.derive(c, tampered, replay, :completed, @claim_key32)
  end

  test "claim protocol refuses duplicates and leaves the first claim untouched", %{claims: store} do
    p = claim_prepared(11)
    assert {:ok, ctx} = Protocol.claim(p, "worker-1", claim_opts(store))

    assert {:error, :effect_claim_duplicate} = Protocol.claim(p, "worker-1", claim_opts(store))

    other_request = claim_prepared(11, "req-11-other")
    assert {:error, :effect_already_claimed} = Protocol.claim(other_request, "worker-1", claim_opts(store))

    assert {:ok, %{state: :claimed}} = ClaimMemory.fetch(store, ctx.claim_id)
    assert {:ok, [%{"event" => "claimed"}]} = Protocol.receipts(ctx)
  end

  test "claim protocol refuses weak configuration and records nothing", %{claims: store} do
    p = claim_prepared(12)

    assert {:error, :independent_effect_claim_store_required} = Protocol.claim(p, "worker-1", [])

    short = Keyword.put(claim_opts(store), :claim_key, "short")
    assert {:error, :independent_effect_claim_store_required} = Protocol.claim(p, "worker-1", short)

    no_store = Keyword.delete(claim_opts(store), :claim_store)
    assert {:error, :independent_effect_claim_store_required} = Protocol.claim(p, "worker-1", no_store)

    assert :not_found = ClaimMemory.fetch_effect(store, "eff-12")
  end

  test "begin_do twice and wrong-state outcomes are refused; state is unchanged", %{claims: store} do
    assert {:ok, ctx} = Protocol.claim(claim_prepared(13), "worker-1", claim_opts(store))

    assert {:error, :effect_claim_transition_refused} = Protocol.record_outcome(ctx, {:ok, 1})
    assert {:ok, %{state: :claimed}} = ClaimMemory.fetch(store, ctx.claim_id)

    assert :ok = Protocol.begin_do(ctx)
    assert {:error, :effect_claim_transition_refused} = Protocol.begin_do(ctx)
    assert {:ok, %{state: :doing}} = ClaimMemory.fetch(store, ctx.claim_id)

    assert {:error, :effect_claim_transition_refused} =
             ClaimMemory.transition(store, ctx.claim_id, :claimed, :doing)

    assert {:error, :effect_claim_not_found} =
             Protocol.fetch_verified(%{store: ClaimMemory, server: store, key: @claim_key32, claim_id: "nope"})

    assert {:error, :effect_claim_not_found} =
             ClaimMemory.append_receipt(store, "nope", %{"x" => 1})
  end

  test "unknown outcome blocks retry until reconciled; reconciliation maps observations",
       %{claims: store} do
    for {n, observation, expected_state, retry} <- [
          {20, :observed_applied, :reconciled_completed, {:error, :already_completed}},
          {21, :observed_not_applied, :reconciled_not_applied, :ok},
          {22, :inconclusive, :reconciled_unknown, {:error, :retry_not_admitted}}
        ] do
      assert {:ok, ctx} = Protocol.claim(claim_prepared(n), "worker-1", claim_opts(store))
      assert :ok = Protocol.begin_do(ctx)
      assert :ok = Protocol.record_outcome(ctx, {:error, :boom})

      assert {:ok, %{state: :unknown_outcome}} = ClaimMemory.fetch(store, ctx.claim_id)
      assert {:error, :retry_forbidden_until_reconciliation} = RecoveryGate.retry(:unknown_outcome)

      assert {:ok, ^expected_state} = Protocol.recover(ctx, observation)
      assert {:ok, %{state: ^expected_state}} = ClaimMemory.fetch(store, ctx.claim_id)
      assert retry == RecoveryGate.retry(expected_state)

      assert {:error, :reconciliation_requires_unknown_outcome} = Protocol.recover(ctx, observation)

      assert {:ok, rs} = Protocol.receipts(ctx)
      assert :ok = ClaimReceipt.verify_chain(rs)
      assert List.last(rs)["event"] == Atom.to_string(expected_state)
    end

    assert {:ok, ctx} = Protocol.claim(claim_prepared(23), "worker-1", claim_opts(store))
    assert {:error, :reconciliation_requires_unknown_outcome} = Protocol.recover(ctx, :observed_applied)
    assert {:ok, %{state: :claimed}} = ClaimMemory.fetch(store, ctx.claim_id)
  end

  test "RED WITNESS: a forged claim MAC is refused on every protocol step and state is unchanged",
       %{claims: store} do
    assert {:ok, genuine} = issue_claim(30)
    forged = %{genuine | mac: String.duplicate("0", 128)}
    assert :ok = ClaimMemory.put(store, forged)

    ctx = %{store: ClaimMemory, server: store, key: @claim_key32, claim_id: forged.claim_id}

    assert {:error, :effect_claim_authentication_failed} = Protocol.fetch_verified(ctx)
    assert {:error, :effect_claim_authentication_failed} = Protocol.begin_do(ctx)
    assert {:error, :effect_claim_authentication_failed} = Protocol.record_outcome(ctx, {:ok, 1})
    assert {:error, :effect_claim_authentication_failed} = Protocol.recover(ctx, :observed_applied)

    assert {:ok, %{state: :claimed}} = ClaimMemory.fetch(store, forged.claim_id)
    assert {:ok, []} = ClaimMemory.receipts(store, forged.claim_id)
  end

  test "claim store cap refuses new claims without evicting existing ones" do
    tiny = start_supervised!(Supervisor.child_spec({ClaimMemory, [max_entries: 1]}, id: :c15_tiny))
    assert {:ok, first} = issue_claim(40)
    assert {:ok, second} = issue_claim(41)

    assert :ok = ClaimMemory.put(tiny, first)
    assert {:error, :effect_claim_store_full} = ClaimMemory.put(tiny, second)
    assert {:ok, %{claim_id: id}} = ClaimMemory.fetch(tiny, first.claim_id)
    assert id == first.claim_id
    assert :not_found = ClaimMemory.fetch(tiny, second.claim_id)
  end

  # -- prepared store ---------------------------------------------------------------------

  test "prepared transition law: admit/2 and the real store agree on every vector",
       %{prepared: pstore} do
    for {from, to} <- @prepared_ok do
      assert :ok = PreparedTransition.admit(from, to)
      digest = "ok-#{from}-#{to}"
      put_state(pstore, digest, from)
      assert :ok = PreparedMemory.transition(pstore, digest, from, to)
      assert stored_state(pstore, digest) == to, "#{from} -> #{to}"
    end

    for {from, to} <- @prepared_refused do
      assert {:error, :prepared_transition_refused} = PreparedTransition.admit(from, to)
      digest = "no-#{from}-#{to}"
      put_state(pstore, digest, from)
      assert {:error, :prepared_transition_refused} = PreparedMemory.transition(pstore, digest, from, to)
      assert stored_state(pstore, digest) == from, "#{from} -> #{to} must not move"
    end

    # caller's claimed `from` must match the stored state; unknown digest is refused
    put_state(pstore, "drift", :prepared)
    assert {:error, :prepared_transition_refused} = PreparedMemory.transition(pstore, "drift", :claimed, :applying)
    assert stored_state(pstore, "drift") == :prepared
    assert {:error, :prepared_transition_refused} = PreparedMemory.transition(pstore, "absent", :prepared, :claimed)
  end

  test "prepared store: duplicate put, claim ownership, complete only after completed",
       %{prepared: pstore} do
    put_state(pstore, "d1", :prepared)
    assert {:error, :prepared_duplicate} = PreparedMemory.put(pstore, %{digest: "d1", state: :claimed})
    assert stored_state(pstore, "d1") == :prepared

    assert :ok = PreparedMemory.claim_request(pstore, "req", :owner_a)
    assert :ok = PreparedMemory.claim_request(pstore, "req", :owner_a)
    assert {:error, :claim_conflict} = PreparedMemory.claim_request(pstore, "req", :owner_b)
    assert :ok = PreparedMemory.claim_effect(pstore, "eff", :owner_a)
    assert {:error, :claim_conflict} = PreparedMemory.claim_effect(pstore, "eff", :owner_b)

    assert {:error, :prepared_not_completed} = PreparedMemory.complete(pstore, "d1", :out)
    assert {:error, :prepared_record_missing} = PreparedMemory.complete(pstore, "absent", :out)

    assert :ok = PreparedMemory.transition(pstore, "d1", :prepared, :claimed)
    assert :ok = PreparedMemory.transition(pstore, "d1", :claimed, :applying)
    assert :ok = PreparedMemory.transition(pstore, "d1", :applying, :completed)
    assert :ok = PreparedEffectStore.complete(pstore, "d1", :out, [])
    assert {:ok, %{state: :completed, outcome: :out}} = PreparedMemory.fetch(pstore, "d1")

    assert :not_found = PreparedMemory.fetch(pstore, "absent")
  end

  test "prepared store cap refuses new keys without eviction" do
    tiny = start_supervised!(Supervisor.child_spec({PreparedMemory, [max_entries: 1]}, id: :c15_ptiny))
    assert :ok = PreparedMemory.put(tiny, %{digest: "a", state: :prepared})
    assert {:error, :prepared_store_full} = PreparedMemory.put(tiny, %{digest: "b", state: :prepared})
    assert :ok = PreparedMemory.claim_request(tiny, "r1", :o)
    assert {:error, :prepared_store_full} = PreparedMemory.claim_request(tiny, "r2", :o)
    assert {:ok, %{digest: "a"}} = PreparedMemory.fetch(tiny, "a")
    assert :not_found = PreparedMemory.fetch(tiny, "b")
  end

  test "sealed prepared records: idempotent re-prepare, wrong key and short key refused",
       %{prepared: pstore} do
    prepared = sealed_prepared(1)
    digest = prepared.prepared_digest

    assert :ok = PreparedEffectStore.prepare(pstore, prepared, seal_opts(@key32))
    assert {:ok, %{state: :prepared, digest: ^digest, bytes: bytes, tag: "hmac-sha512:" <> _}} =
             PreparedMemory.fetch(pstore, digest)

    assert bytes =~ PreparedRecordCodec.schema()
    assert :ok = PreparedEffectStore.prepare(pstore, prepared, seal_opts(@key32))

    assert {:error, :prepared_authentication_failed} =
             PreparedEffectStore.prepare(pstore, prepared, seal_opts(@other32))

    assert {:error, :prepared_key_unavailable} =
             PreparedEffectStore.prepare(pstore, sealed_prepared(2), seal_opts("short"))

    assert :not_found = PreparedMemory.fetch(pstore, sha512_fixture("seal-2"))

    assert {:error, :canonical_float_forbidden} =
             PreparedEffectStore.prepare(
               pstore,
               %{sealed_prepared(3) | authority_epoch: 1.5},
               seal_opts(@key32)
             )

    assert {:ok, b1} = PreparedRecordCodec.encode(prepared)
    assert {:ok, b2} = PreparedRecordCodec.encode(%{prepared | prepared_digest: sha512_fixture("other")})
    assert b1 != b2
  end

  test "hmac key custody: tag format, verify, tamper and missing key" do
    {:ok, tag} = HmacSha512.mac("payload", key: @key32)

    expected = "hmac-sha512:" <> Base.encode16(:crypto.mac(:hmac, :sha512, @key32, "payload"), case: :lower)
    assert tag == expected
    assert byte_size(tag) == 12 + 128

    assert :ok = HmacSha512.verify("payload", tag, key: @key32)
    assert {:error, :prepared_authentication_failed} = HmacSha512.verify("payload!", tag, key: @key32)
    assert {:error, :prepared_authentication_failed} = HmacSha512.verify("payload", tag, key: @other32)

    # Red Witness: reject legacy hmac-sha256 and truncated 64-hex hmac-sha512 tags
    legacy_tag = "hmac-sha256:" <> Base.encode16(:crypto.mac(:hmac, :sha256, @key32, "payload"), case: :lower)
    truncated_tag = binary_part(tag, 0, 12 + 64)
    assert {:error, :prepared_authentication_failed} = HmacSha512.verify("payload", legacy_tag, key: @key32)
    assert {:error, :prepared_authentication_failed} = HmacSha512.verify("payload", truncated_tag, key: @key32)

    assert {:error, :prepared_key_unavailable} = HmacSha512.mac("payload", key: "short")
    assert {:error, :prepared_key_unavailable} = HmacSha512.mac("payload", [])
    # verify preserves :prepared_key_unavailable when key is missing or unusable
    assert {:error, :prepared_key_unavailable} = HmacSha512.verify("payload", tag, key: 5)
  end

  # -- runtime stages over a real prepared store ------------------------------------------

  test "runtime stages drive the store through prepare, release, outcome and reconcile",
       %{prepared: pstore} do
    handle = StoreHandle.new(PreparedMemory, pstore)

    rt1 = "sha512:" <> String.duplicate("1", 128)
    rt2 = "sha512:" <> String.duplicate("2", 128)
    rt3 = "sha512:" <> String.duplicate("3", 128)
    rt4 = "sha512:" <> String.duplicate("4", 128)

    p1 = %{prepared_digest: rt1}
    assert :ok = PrepareStage.run(handle, p1)
    assert {:error, :prepared_duplicate} = PrepareStage.run(handle, p1)
    assert {:error, :prepared_digest_missing} = PrepareStage.run(handle, %{})
    assert stored_state(pstore, rt1) == :prepared

    assert :ok = ReleaseStage.release(handle, p1, :prepared)
    assert stored_state(pstore, rt1) == :released

    # a release request from a state that is not the stored one is refused
    p2 = %{prepared_digest: rt2}
    assert :ok = PrepareStage.run(handle, p2)
    assert :ok = PreparedMemory.transition(pstore, rt2, :prepared, :claimed)
    assert :ok = PreparedMemory.transition(pstore, rt2, :claimed, :applying)
    assert {:error, :prepared_transition_refused} = ReleaseStage.release(handle, p2, :claimed)
    assert {:error, {:release_after_apply_forbidden, :applying}} = ReleaseStage.release(handle, p2, :applying)
    assert {:error, :prepared_digest_missing} = ReleaseStage.release(handle, %{}, :prepared)
    assert stored_state(pstore, rt2) == :applying

    assert {:ok, :value} = OutcomeStage.persist(handle, p2, {:ok, :value})
    assert stored_state(pstore, rt2) == :completed
    assert {:error, :prepared_transition_refused} = OutcomeStage.persist(handle, p2, {:ok, :again})
    assert {:error, :prepared_digest_missing} = OutcomeStage.persist(handle, %{}, {:ok, :x})

    for {digest, result, expected} <- [
          {rt3, {:unknown, :timeout}, {:unknown, :timeout}},
          {rt4, {:error, :refused_by_peer}, {:unknown, {:effector_error_after_apply_boundary, :refused_by_peer}}}
        ] do
      p = %{prepared_digest: digest}
      assert :ok = PrepareStage.run(handle, p)
      assert :ok = PreparedMemory.transition(pstore, digest, :prepared, :claimed)
      assert :ok = PreparedMemory.transition(pstore, digest, :claimed, :applying)
      assert expected == OutcomeStage.persist(handle, p, result)
      assert stored_state(pstore, digest) == :unknown_outcome

      assert {:error, {:invalid_reconciliation, :retry}} = ReconciliationStage.reconcile(handle, digest, :retry)
      assert stored_state(pstore, digest) == :unknown_outcome
    end

    assert :ok = ReconciliationStage.reconcile(handle, rt3, :reconciled)
    assert stored_state(pstore, rt3) == :reconciled
    assert :ok = ReconciliationStage.reconcile(handle, rt4, :compensated)
    assert stored_state(pstore, rt4) == :compensated

    # reconcile is only legal out of unknown_outcome
    assert {:error, :prepared_transition_refused} = ReconciliationStage.reconcile(handle, rt2, :reconciled)
    assert stored_state(pstore, rt2) == :completed
  end

  # -- durable stores on a real filesystem ------------------------------------------------

  test "prepared journal refuses volatile dirs and weak keys; persists real state" do
    provider = {HmacSha512, [key: @key32]}

    assert {:error, :journal_dir_not_durable} = Journal.open("/tmp/c15_journal", provider)
    assert {:error, :journal_dir_not_durable} = Journal.open(nil, provider)
    dir = fresh_dir()
    assert {:error, :journal_key_missing} = Journal.open(dir, nil)
    assert {:error, :prepared_key_unavailable} = Journal.open(dir, {HmacSha512, [key: "short"]})

    assert {:ok, h} = Journal.open(dir, provider)
    assert Journal.durable?()

    assert :ok = Journal.put(h, %{digest: "j1", state: :prepared})
    assert {:error, :prepared_duplicate} = Journal.put(h, %{digest: "j1", state: :claimed})
    assert {:ok, %{state: :prepared}} = Journal.fetch(h, "j1")
    assert :not_found = Journal.fetch(h, "absent")

    assert {:error, :prepared_transition_refused} = Journal.transition(h, "j1", :prepared, :applying)
    assert {:ok, %{state: :prepared}} = Journal.fetch(h, "j1")
    assert :ok = Journal.transition(h, "j1", :prepared, :claimed)
    assert {:ok, %{state: :claimed}} = Journal.fetch(h, "j1")

    assert :ok = Journal.claim_request(h, "req", :a)
    assert :ok = Journal.claim_request(h, "req", :a)
    assert {:error, :claim_conflict} = Journal.claim_request(h, "req", :b)
    assert :ok = Journal.claim_effect(h, "eff", :a)
    assert {:error, :claim_conflict} = Journal.claim_effect(h, "eff", :b)

    assert {:error, :prepared_not_completed} = Journal.complete(h, "j1", :out)
    assert {:error, :prepared_record_missing} = Journal.complete(h, "absent", :out)

    assert :ok = Journal.transition(h, "j1", :claimed, :applying)
    assert :ok = Journal.transition(h, "j1", :applying, :completed)
    assert :ok = Journal.complete(h, "j1", :out)
    assert {:error, :already_completed} = Journal.complete(h, "j1", :again)
    assert {:ok, %{state: :completed, outcome: :out}} = Journal.fetch(h, "j1")

    # a fresh handle on the same directory replays the same state (the state is the disk)
    assert {:ok, h2} = Journal.open(dir, provider)
    assert {:ok, %{state: :completed, outcome: :out}} = Journal.fetch(h2, "j1")
    assert {:error, :claim_conflict} = Journal.claim_request(h2, "req", :b)
    assert {:ok, head} = Journal.head(h2)
    assert head > 0
  end

  test "durable claim file store: CAS claim, fence, complete-once, and authenticated reads" do
    assert {:error, :claim_store_dir_not_durable} = DurableFile.open("/tmp/c15_claims", key: @key32)
    dir = fresh_dir()
    assert {:error, :claim_key_unavailable} = DurableFile.open(dir, key: "short")
    assert {:ok, h} = DurableFile.open(dir, key: @key32)
    assert DurableFile.durable?()

    assert :not_found = DurableFile.fetch("d1", h)
    assert :ok = DurableFile.claim("d1", 5, h)
    assert {:error, :already_claimed} = DurableFile.claim("d1", 5, h)
    assert {:error, :already_claimed} = DurableFile.claim("d1", 9, h)

    # a lower generation than the highest ever claimed writes nothing
    assert {:error, :stale_generation} = DurableFile.claim("d2", 3, h)
    assert :not_found = DurableFile.fetch("d2", h)
    assert :ok = DurableFile.claim("d2", 5, h)

    assert {:error, :invalid_generation} = DurableFile.claim("d3", -1, h)
    assert {:error, :invalid_digest} = DurableFile.claim(12_345, 6, h)

    assert {:error, :not_claimed} = DurableFile.complete("never-claimed", :r, h)
    assert {:ok, %{state: :claimed, generation: 5, result: nil}} = DurableFile.fetch("d1", h)

    assert :ok = DurableFile.complete("d1", {:done, 1}, h)
    assert {:error, {:already_complete, {:done, 1}}} = DurableFile.complete("d1", {:done, 2}, h)
    assert {:ok, %{state: :complete, result: {:done, 1}}} = DurableFile.fetch("d1", h)

    # a second handle on the same directory sees the same claims (state is the filesystem)
    assert {:ok, h2} = DurableFile.open(dir, key: @key32)
    assert {:error, :already_claimed} = DurableFile.claim("d2", 5, h2)

    # records written under another key are never trusted
    assert {:ok, wrong} = DurableFile.open(dir, key: @other32)
    assert {:error, :claim_record_corrupt} = DurableFile.fetch("d1", wrong)
    assert {:error, :claim_record_corrupt} = DurableFile.claim("d9", 9, wrong)
  end

  test "durable claim file store detects edited and deleted records" do
    edited = fresh_dir()
    assert {:ok, h} = DurableFile.open(edited, key: @key32)
    assert :ok = DurableFile.claim("e1", 1, h)

    [record] = edited |> Path.join("claims") |> File.ls!() |> Enum.reject(&String.contains?(&1, ".tmp."))
    File.write!(Path.join([edited, "claims", record]), "not an authenticated record")
    assert {:error, :claim_record_corrupt} = DurableFile.fetch("e1", h)
    assert {:error, :claim_record_corrupt} = DurableFile.claim("e2", 2, h)

    deleted = fresh_dir()
    assert {:ok, h2} = DurableFile.open(deleted, key: @key32)
    assert :ok = DurableFile.claim("x1", 1, h2)
    [record2] = deleted |> Path.join("claims") |> File.ls!() |> Enum.reject(&String.contains?(&1, ".tmp."))
    File.rm!(Path.join([deleted, "claims", record2]))

    # record loss must not re-open the claim
    assert {:error, :claim_log_corrupt} = DurableFile.claim("x1", 1, h2)
    assert {:error, :claim_log_corrupt} = DurableFile.fetch("x1", h2)
  end

  # -- genesis ingress slots 5/6 wiring + PccfV2 envelope bound ----------------------------

  test "genesis slot refusal vocabulary atoms are registered in the kernel refusal registry" do
    # The four slot-5/6 band codes exist as handlers (McpPin / McpAffordance /
    # A2aDelegation, proven through Ingress) and are now registered rows:
    # every code classifies and every class is an atom.
    for {code, class} <- [
          {:"0xE840", :blocked_integrity},
          {:"0xE843", :blocked_integrity},
          {:"0xE844", :blocked_policy},
          {:"0xE847", :blocked_integrity}
        ] do
      assert RefusalCodes.known?(code)
      assert {:ok, ^class} = RefusalCodes.classify(code)
      assert RefusalRegistry.known?(code)
      assert {:ok, ^class} = RefusalRegistry.classify(code)
    end
  end

  test "PccfV2 envelope bound: EXACTLY 768 bytes admits through the ingress proof path" do
    assert :ok = Ingress.check_proof_envelope(:crypto.strong_rand_bytes(768))
    assert :ok = Ingress.check_proof_envelope(String.duplicate("x", 768))

    # Anti-vacuity through the same code path: the law is value-exact, not
    # shape-exact -- one byte off the bound must not admit.
    refute match?(:ok, Ingress.check_proof_envelope(String.duplicate("x", 767)))
    refute match?(:ok, Ingress.check_proof_envelope(String.duplicate("x", 769)))
  end

  test "RED WITNESS: a 767-byte envelope refuses exact-typed :pccf_len_not_768" do
    assert {:error, :pccf_len_not_768} = Ingress.check_proof_envelope(String.duplicate("x", 767))
    assert {:error, :pccf_len_not_768} = Ingress.check_proof_envelope(<<>>)
  end

  test "RED WITNESS: a 769-byte envelope refuses exact-typed :pccf_len_vault_spill" do
    assert {:error, :pccf_len_vault_spill} = Ingress.check_proof_envelope(String.duplicate("x", 769))
  end

  test "RED WITNESS: vault-shaped overflow and non-binary input refuse exact-typed" do
    # Vault-shaped overflow: a well-formed 768-byte envelope prefix that spills
    # past the fixed boundary. The spill must never be admitted.
    envelope = String.duplicate("x", 768)
    spill = envelope <> "vault-spill-bytes"
    assert {:error, :pccf_len_vault_spill} = Ingress.check_proof_envelope(spill)

    # Fail-closed on non-binary input: typed refusal, never raised on.
    assert {:error, :pccf_len_not_binary} = Ingress.check_proof_envelope(42)
    assert {:error, :pccf_len_not_binary} = Ingress.check_proof_envelope(nil)
  end

  test "cross-compartment proof path: bounded envelope admits, oversized envelope refuses AND is held" do
    proof = "sha512:" <> String.duplicate("ab", 64)
    bounded = %{earl_outcome: :passed, proof_digest: proof, proof_envelope: String.duplicate("x", 768)}

    # Positive: an exactly-768-byte envelope rides through certification.
    assert {:admit, ^bounded} = Ingress.quarantine(bounded)

    oversized = %{earl_outcome: :passed, proof_digest: proof, proof_envelope: String.duplicate("x", 769)}

    # A bad envelope refuses typed BEFORE certification -- it is never
    # laundered into an 0xE801 missing-proof or malformed-digest refusal.
    assert {:error, :pccf_len_vault_spill} = Ingress.quarantine(oversized)

    # Trace law: the pccf-held output stays listed; the certified one does not.
    registry =
      HeuristicQuarantine.empty()
      |> Ingress.record(bounded)
      |> Ingress.record(oversized)

    assert Ingress.held(registry) == [oversized]
  end

  # -- BCR Airlock: shadow->sovereign promotion + non-custodial lease validation ----------
  #
  # RFC-BCR-0001 base sections, W-C2 lane L4-BCR-AIRLOCK. Pure gate; every
  # refusal law is witnessed through the same public function as its positive leg.

  describe "BCR Airlock: shadow->sovereign promotion and non-custodial lease (RFC-BCR-0001)" do
    alias AshA2A.BCR.Airlock
    alias AshA2A.Genesis.DigestCanon

    @shadow_tier "urn:oid:2.999.obs.tier.SHADOW_ADVISORY_ONLY"

    defp fresh_proof_ni do
      {:ok, ni} = DigestCanon.encode_canon(:crypto.hash(:sha512, "live-ledger-snapshot-1"))
      ni
    end

    defp promotion_opts do
      [live_ledger_verified: true, live_ledger_proof_ni: fresh_proof_ni()]
    end

    test "positive leg: a sovereign delta with fresh live-ledger proof promotes" do
      delta = %{sovereign_authority: true, assurance_tier: "urn:oid:2.999.obs.tier.LIVE_LEDGER_VERIFIED"}
      assert Airlock.promote(delta, promotion_opts()) == {:ok, :sovereign_promoted}
    end

    test "RED WITNESS: a SHADOW_ADVISORY_ONLY or sovereign_authority:false delta refuses BCR-E025" do
      shadow = %{sovereign_authority: true, assurance_tier: @shadow_tier}
      assert Airlock.promote(shadow, promotion_opts()) == {:error, :bcr_e025}

      non_sovereign = %{sovereign_authority: false, assurance_tier: "urn:oid:2.999.obs.tier.LIVE_LEDGER_VERIFIED"}
      assert Airlock.promote(non_sovereign, promotion_opts()) == {:error, :bcr_e025}

      # O*_E untouched: the refusal is total regardless of how fresh the proof is
      assert Airlock.promote(%{assurance_tier: @shadow_tier}, live_ledger_verified: true) ==
               {:error, :bcr_e025}
    end

    test "RED WITNESS: promotion without fresh live-ledger proof refuses BCR-E006" do
      delta = %{sovereign_authority: true, assurance_tier: "urn:oid:2.999.obs.tier.LIVE_LEDGER_VERIFIED"}

      assert Airlock.promote(delta, []) == {:error, :bcr_e006}
      assert Airlock.promote(delta, live_ledger_verified: false, live_ledger_proof_ni: fresh_proof_ni()) ==
               {:error, :bcr_e006}

      # a proof digest outside the canonical ni:///sha-512; 86-char unpadded form is no proof
      assert Airlock.promote(delta, live_ledger_verified: true, live_ledger_proof_ni: "deadbeef") ==
               {:error, :bcr_e006}

      assert Airlock.promote(delta, live_ledger_verified: true, live_ledger_proof_ni: 42) ==
               {:error, :bcr_e006}

      # a float in the delta is a typed BCR-E012 precision refusal, never promoted
      assert Airlock.promote(Map.put(delta, :custody_balance_minor_units, 0.5), promotion_opts()) ==
               {:error, :bcr_e012}
    end

    test "positive leg: a zero-custody, zero-split integer lease validates" do
      lease = %{custody_balance_minor_units: 0, platformFeeSplitBps: 0, agreed_fee_minor_units: 250_000}
      assert Airlock.validate_lease(lease) == {:ok, :lease_admitted}
    end

    test "RED WITNESS: custody or brokerage split above zero refuses BCR-E010" do
      assert Airlock.validate_lease(%{custody_balance_minor_units: 100, platformFeeSplitBps: 0}) ==
               {:error, :bcr_e010}

      assert Airlock.validate_lease(%{custody_balance_minor_units: 0, platformFeeSplitBps: 15}) ==
               {:error, :bcr_e010}

      assert Airlock.validate_lease(%{custody_balance_minor_units: -1, platformFeeSplitBps: 0}) ==
               {:error, :bcr_e010}
    end

    test "RED WITNESS: float minor units refuse BCR-E012 (exact integers only)" do
      assert Airlock.validate_lease(%{custody_balance_minor_units: 100.5, platformFeeSplitBps: 0}) ==
               {:error, :bcr_e012}

      assert Airlock.validate_lease(%{custody_balance_minor_units: 0, platformFeeSplitBps: 15.0}) ==
               {:error, :bcr_e012}

      assert Airlock.validate_lease(%{
               custody_balance_minor_units: 0,
               platformFeeSplitBps: 0,
               agreed_fee_minor_units: 250_000.00
             }) == {:error, :bcr_e012}

      # a non-integer minor unit (string) is a precision violation, never admitted
      assert Airlock.validate_lease(%{custody_balance_minor_units: "0", platformFeeSplitBps: 0}) ==
               {:error, :bcr_e012}

      assert Airlock.validate_lease("not a lease") == {:error, :bcr_e012}
    end
  end

  # -- V-TAS proxies + 1-safe Petri guard --------------------------------------------------
  #
  # RFC-BCR-0001 Amendment A1 S13.9 (1-safe Petri guard matrix) and S13.10
  # (Commercial Margin / Operational Workload proxy invariants), W-C3 lane
  # L2-PROXIES. Pure gate; every refusal law is witnessed through the same
  # public function as its positive leg, with hand-computed counter-bounds.

  describe "V-TAS Domain Governance Proxies and 1-safe Petri guard (RFC-BCR-0001 A1)" do
    alias AshA2A.Vtas.Proxies

    @floor 2800

    test "INV-CM-01 positive leg: margin at and above the floor admits" do
      assert Proxies.margin_proxy(%{revenue_minor: 100_000, cost_parts_minor: 70_000},
               margin_floor_bps: @floor
             ) == {:ok, :margin_admitted}

      # exact boundary: 10000*(100000-72000) == 2800*100000
      assert Proxies.margin_proxy(%{revenue_minor: 100_000, cost_parts_minor: 72_000},
               margin_floor_bps: @floor
             ) == {:ok, :margin_admitted}
    end

    test "RED WITNESS INV-CM-01: RFC S13.10 vector refuses with the exact counter-bound 4167" do
      # 10000*(100000-75000) = 250_000_000 < 2800*100000 = 280_000_000
      # dR_min = ceil((2800*100000 - 10000*25000) / (10000-2800)) = ceil(30_000_000/7200) = 4167
      assert Proxies.margin_proxy(%{revenue_minor: 100_000, cost_parts_minor: 75_000},
               margin_floor_bps: @floor
             ) == {:error, {:bcr_e018, :inv_cm_01, %{min_revenue_uplift_minor: 4167}}}
    end

    test "INV-CM-02: penalty exactly at the exposure cap admits; one bps over refuses with the exact cap" do
      base = %{revenue_minor: 100_000, cost_parts_minor: 70_000}
      opts = [margin_floor_bps: @floor, sla_exposure_cap_bps: 1500]

      # 450*100000 == 1500*30000 -> equality admits
      assert Proxies.margin_proxy(Map.put(base, :sla_penalty_bps, 450), opts) ==
               {:ok, :margin_admitted}

      # 451*100000 = 45_100_000 > 45_000_000; max lawful P_sla = floor(1500*30000/100000) = 450
      assert Proxies.margin_proxy(Map.put(base, :sla_penalty_bps, 451), opts) ==
               {:error, {:bcr_e018, :inv_cm_02, %{max_penalty_bps: 450}}}
    end

    test "INV-CM-03: billed step admits, headroom absorbs an unbilled step, no headroom refuses" do
      opts = [margin_floor_bps: @floor]

      # offsetting billable line item: R_eff = 105000, C_eff = 75000, 300M >= 294M
      assert Proxies.margin_proxy(
               %{
                 revenue_minor: 100_000,
                 cost_parts_minor: 70_000,
                 scope_steps: [%{parts_minor: 5000, labor_minor: 0, billed_minor: 5000}]
               },
               opts
             ) == {:ok, :margin_admitted}

      # existing headroom: C_eff = 65000, 350M >= 280M
      assert Proxies.margin_proxy(
               %{
                 revenue_minor: 100_000,
                 cost_parts_minor: 60_000,
                 scope_steps: [%{parts_minor: 5000, labor_minor: 0, billed_minor: 0}]
               },
               opts
             ) == {:ok, :margin_admitted}

      # no headroom: folded C_eff = 75000 -> folded CM-01 fails -> INV-CM-03 refusal,
      # counter-bound computed on the folded totals: ceil(30_000_000/7200) = 4167
      assert Proxies.margin_proxy(
               %{
                 revenue_minor: 100_000,
                 cost_parts_minor: 70_000,
                 scope_steps: [%{parts_minor: 5000, labor_minor: 0, billed_minor: 0}]
               },
               opts
             ) == {:error, {:bcr_e018, :inv_cm_03, %{min_revenue_uplift_minor: 4167}}}
    end

    test "INV-CM-04: a custodial balance refuses bcr_e010; zero custody admits" do
      assert Proxies.margin_proxy(%{revenue_minor: 100_000, cost_parts_minor: 70_000, custody_minor: 100},
               margin_floor_bps: @floor
             ) == {:error, :bcr_e010}

      assert Proxies.margin_proxy(%{revenue_minor: 100_000, cost_parts_minor: 70_000, custody_minor: 0},
               margin_floor_bps: @floor
             ) == {:ok, :margin_admitted}
    end

    test "RED WITNESS: float operands refuse typed bcr_e012 through the same public functions" do
      assert Proxies.margin_proxy(%{revenue_minor: 100_000.0, cost_parts_minor: 70_000},
               margin_floor_bps: @floor
             ) == {:error, {:bcr_e012, :revenue_minor}}

      assert Proxies.margin_proxy(%{revenue_minor: 100_000}, []) ==
               {:error, {:bcr_e012, :margin_floor_bps}}

      assert Proxies.margin_proxy(%{revenue_minor: 100_000}, [margin_floor_bps: 28.0]) ==
               {:error, {:bcr_e012, :margin_floor_bps}}

      assert Proxies.workload_proxy(
               %{
                 peak_daily_arrivals: 10,
                 mean_job_minutes: 60.0,
                 active_crew_count: 3,
                 shift_minutes: 480
               },
               []
             ) == {:error, {:bcr_e012, :mean_job_minutes}}

      assert Proxies.petri(%{places: %{p: 1}, transitions: %{}, marking: 1.0}, :p) ==
               {:error, {:bcr_e012, :marking}}
    end

    test "INV-OW-01: Littles Law admits under the ceiling and at exact equality, refuses with the exact minimum crew count" do
      # 10000*(10*60) = 6_000_000 <= 8500*(3*480) = 12_240_000
      assert Proxies.workload_proxy(
               %{peak_daily_arrivals: 10, mean_job_minutes: 60, active_crew_count: 3, shift_minutes: 480},
               []
             ) == {:ok, :workload_admitted}

      # 10000*(85*10) = 8_500_000 == 8500*(2*500) -> equality admits
      assert Proxies.workload_proxy(
               %{peak_daily_arrivals: 85, mean_job_minutes: 10, active_crew_count: 2, shift_minutes: 500},
               []
             ) == {:ok, :workload_admitted}

      # 10000*(40*60) = 24_000_000 > 12_240_000;
      # N_crew_min = ceil(24_000_000 / (8500*480)) = ceil(24_000_000/4_080_000) = 6
      assert Proxies.workload_proxy(
               %{peak_daily_arrivals: 40, mean_job_minutes: 60, active_crew_count: 3, shift_minutes: 480},
               []
             ) == {:error, {:bcr_e018, :inv_ow_01, %{min_crew_count: 6}}}
    end

    test "INV-OW-02: shift ceiling and cooldown floor admit at the bounds and refuse one step past" do
      crews_at_bounds = [%{work_minutes: 480, cooldown_minutes: 15}]

      assert Proxies.workload_proxy(%{crews: crews_at_bounds}, []) == {:ok, :workload_admitted}

      assert Proxies.workload_proxy(%{crews: [%{work_minutes: 481, cooldown_minutes: 15}]}, []) ==
               {:error, {:bcr_e018, :inv_ow_02, %{max_shift_minutes: 480}}}

      assert Proxies.workload_proxy(%{crews: [%{work_minutes: 480, cooldown_minutes: 14}]}, []) ==
               {:error, {:bcr_e018, :inv_ow_02, %{min_cooldown_minutes: 15}}}

      # config above the hard ceiling (720) is itself a typed precision refusal
      assert Proxies.workload_proxy(%{crews: crews_at_bounds}, shift_ceiling_minutes: 721) ==
               {:error, {:bcr_e012, :shift_ceiling_minutes}}
    end

    test "INV-OW-03: RFC S13.10 trace refuses SLA 30 below the transit floor 45; 45 admits" do
      delta = %{mobilization_minutes: 10, transit_p95_minutes: 35}

      assert Proxies.workload_proxy(Map.put(delta, :proposed_sla_minutes, 30), []) ==
               {:error, {:bcr_e018, :inv_ow_03, 45}}

      assert Proxies.workload_proxy(Map.put(delta, :proposed_sla_minutes, 45), []) ==
               {:ok, :workload_admitted}
    end

    test "INV-OW-04: WIP at the cap admits; zero and one over the cap refuse naming the cap" do
      assert Proxies.workload_proxy(%{crew_wip: 3}, []) == {:ok, :workload_admitted}
      assert Proxies.workload_proxy(%{crew_wip: 4}, []) == {:error, {:bcr_e018, :inv_ow_04, 3}}
      assert Proxies.workload_proxy(%{crew_wip: 0}, []) == {:error, {:bcr_e018, :inv_ow_04, 3}}

      assert Proxies.workload_proxy(%{crew_wip: 8}, crew_wip_cap: 8) == {:ok, :workload_admitted}
      assert Proxies.workload_proxy(%{crew_wip: 9}, crew_wip_cap: 8) == {:error, {:bcr_e018, :inv_ow_04, 8}}
    end

    test "workload proxy with no evaluable invariant group is a typed precision refusal" do
      assert Proxies.workload_proxy(%{unrelated: 1}, []) == {:error, {:bcr_e012, :no_evaluable_invariant}}
    end

    test "Petri positive leg: T2 and T4_PROX fire per the RFC transition guard matrix" do
      net = %{places: places(), transitions: transitions()}

      # T2: PRE 0x0002, POST 0x0006 at M = 0x0002 -> (0x0002 & ~0x0002) | 0x0006 = 0x0006
      assert Proxies.petri(Map.put(net, :marking, 0x0002), :t2) == {:ok, 0x0006}

      # T4_PROX: PRE 0x0004, POST 0x0018 at M = 0x0004 -> 0x0018
      assert Proxies.petri(Map.put(net, :marking, 0x0004), :t4_prox) == {:ok, 0x0018}
    end

    test "RED WITNESS Petri: contact violation (1-safeness) refuses naming the occupied output place" do
      net = %{places: places(), transitions: transitions()}

      # T1 at M = 0x0003: PRE (P0) held, INH 0x0C00 clear, but POST & ~PRE = 0x0002
      # (P1 edit_armed) already holds a token -> strict 1-safeness contact refusal
      assert Proxies.petri(Map.put(net, :marking, 0x0003), :t1) ==
               {:error, {:bcr_e018, {:petri_contact_violation, :edit_armed}}}
    end

    test "RED WITNESS Petri: missing PRE token refuses naming the starved input place" do
      net = %{places: places(), transitions: transitions()}
      assert Proxies.petri(Map.put(net, :marking, 0x0000), :t4_prox) ==
               {:error, {:bcr_e018, {:petri_pre_missing, :staged_delta}}}
    end

    test "RED WITNESS Petri: inhibitor places refuse and are named" do
      net = %{places: places(), transitions: transitions()}

      # M = 0x0804: PRE (P2) present but INH 0x0818 & M = 0x0800 (P11 refusal hold)
      assert Proxies.petri(Map.put(net, :marking, 0x0804), :t4_prox) ==
               {:error, {:bcr_e018, {:petri_inhibited, :refusal_hold}}}

      # M = 0x001C: PRE held, refusal hold clear, but INH 0x0818 & M = 0x0018
      # (P3 margin quote + P4 workload quote already present) -> lowest named bit 0x0008
      assert Proxies.petri(Map.put(net, :marking, 0x001C), :t4_prox) ==
               {:error, {:bcr_e018, {:petri_inhibited, :margin_quote}}}

      # T2 with a staged delta (M = 0x0006): INH 0x0804 & M = 0x0004 (P2) inhibits re-edit
      assert Proxies.petri(Map.put(net, :marking, 0x0006), :t2) ==
               {:error, {:bcr_e018, {:petri_inhibited, :staged_delta}}}
    end

    test "Petri malformed input refuses typed: unknown transition, negative and float markings" do
      net = %{places: places(), transitions: transitions()}

      assert Proxies.petri(Map.put(net, :marking, 0x0002), :no_such_transition) ==
               {:error, {:bcr_e012, :transition}}

      assert Proxies.petri(Map.put(net, :marking, -1), :t2) == {:error, {:bcr_e012, :marking}}
    end

    defp places do
      %{
        sandbox_idle: 0x0001,
        edit_armed: 0x0002,
        staged_delta: 0x0004,
        margin_quote: 0x0008,
        workload_quote: 0x0010,
        ui_projection: 0x0020,
        parity_mirror: 0x0040,
        dispatch_sim: 0x0080,
        sandbox_receipt: 0x0100,
        cutover_lease: 0x0200,
        sovereign_compartment: 0x0400,
        refusal_hold: 0x0800
      }
    end

    defp transitions do
      %{
        t1: %{pre: 0x0001, post: 0x0002, inh: 0x0C00},
        t2: %{pre: 0x0002, post: 0x0006, inh: 0x0804},
        t4_prox: %{pre: 0x0004, post: 0x0018, inh: 0x0818}
      }
    end
  end

  # -- FM shadow-parity conservation kernel ------------------------------------------------
  #
  # ARDPRD_FM_REVOPS_ENGINE.md PRD capability 4 / CTQ-04 (`14` consecutive
  # days with `0` unexplained integer-cent drift), W-FM lane L3-FM-PARITY.
  # Pure gate; every refusal law is witnessed through the same public
  # function as its positive leg, with hand-computed integer-cent vectors.
  # Hex codes 0xE541-0xE545 are COLLIDED (avec band + B-9): the interim
  # symbolic atom :custody_breach (the 0xE545 conservation/custody law)
  # and the registered :bcr_e012 precision code are used instead.

  describe "FM shadow-parity conservation kernel and 14-day parity law (ARDPRD_FM)" do
    alias AshA2A.FM.Parity

    doctest Parity

    test "positive leg: aligned integer-cent ledgers diff to the exact drift_cents" do
      # |500-500| + |250-250| = 0 -> perfect parity
      assert Parity.check(%{pricing: 500, metering: 250}, %{pricing: 500, metering: 250}) ==
               {:ok, %{drift_cents: 0}}

      # |500-480| + |250-250| = 20 (legacy records 20 more cents than projected)
      assert Parity.check(%{pricing: 500, metering: 250}, %{pricing: 480, metering: 250}) ==
               {:ok, %{drift_cents: 20}}

      # drift integrates in both directions: |100-130| = 30
      assert Parity.check(%{pricing: 100}, %{pricing: 130}) == {:ok, %{drift_cents: 30}}

      # signed cents are lawful ledger values: |-30 - (-25)| = 5
      assert Parity.check(%{refund: -30}, %{refund: -25}) == {:ok, %{drift_cents: 5}}

      # multi-key vector: |1000-997| + |42-45| + |7-7| = 6
      assert Parity.check(%{a: 1000, b: 42, c: 7}, %{a: 997, b: 45, c: 7}) ==
               {:ok, %{drift_cents: 6}}
    end

    test "RED WITNESS: a legacy-only key refuses :custody_breach naming the key" do
      assert Parity.check(%{pricing: 500, ghost: 12}, %{pricing: 500}) ==
               {:error, :custody_breach, %{key: :ghost, side: :legacy_only}}
    end

    test "RED WITNESS: a projected-only key refuses :custody_breach naming the key" do
      assert Parity.check(%{pricing: 500}, %{pricing: 500, phantom: 12}) ==
               {:error, :custody_breach, %{key: :phantom, side: :projected_only}}

      # an empty legacy ledger against a non-empty projected one is a custody
      # break, never a 100%-drift measurement
      assert Parity.check(%{}, %{pricing: 480}) ==
               {:error, :custody_breach, %{key: :pricing, side: :projected_only}}
    end

    test "RED WITNESS: float cents refuse typed :bcr_e012 through check/2" do
      assert Parity.check(%{pricing: 500.5}, %{pricing: 500}) ==
               {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}

      assert Parity.check(%{pricing: 500}, %{pricing: 499.25}) ==
               {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}

      # a float in an otherwise aligned ledger refuses before any alignment or
      # drift work is performed
      assert Parity.check(%{pricing: 500, metering: 250.0}, %{pricing: 480, metering: 250}) ==
               {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}

      # even a float KEY refuses (fail-closed precision scan covers keys)
      assert Parity.check(%{500.5 => 1}, %{500.5 => 1}) ==
               {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}
    end

    test "RED WITNESS: non-integer cents and non-map ledgers refuse typed :bcr_e012" do
      assert Parity.check(%{pricing: "500"}, %{pricing: 500}) ==
               {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}

      assert Parity.check(%{pricing: nil}, %{pricing: 500}) ==
               {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}

      assert Parity.check("not a ledger", %{pricing: 500}) ==
               {:error, :bcr_e012, %{detail: :ledgers_not_maps}}
    end

    test "positive leg: 14 (and more) all-zero days prove cutover parity" do
      assert Parity.parity_days(List.duplicate(0, 14)) ==
               {:ok, %{status: :proven, first_bad_day: nil}}

      assert Parity.parity_days(List.duplicate(0, 15)) ==
               {:ok, %{status: :proven, first_bad_day: nil}}
    end

    test "RED WITNESS: 13 clean days cannot prove the 14-day window" do
      assert Parity.parity_days(List.duplicate(0, 13)) ==
               {:ok, %{status: :unproven, first_bad_day: nil}}
    end

    test "RED WITNESS: any nonzero day anywhere unproves the log at its exact index" do
      # 13 clean days then a 7-cent day: unproven at 0-based day 13
      assert Parity.parity_days(List.duplicate(0, 13) ++ [7]) ==
               {:ok, %{status: :unproven, first_bad_day: 13}}

      # a nonzero day disqualifies the whole log even with clean days after it
      assert Parity.parity_days([1 | List.duplicate(0, 20)]) ==
               {:ok, %{status: :unproven, first_bad_day: 0}}

      assert Parity.parity_days([0, 5, 0]) == {:ok, %{status: :unproven, first_bad_day: 1}}
    end

    test "RED WITNESS: float, negative and non-integer day entries refuse typed :bcr_e012" do
      assert Parity.parity_days(List.duplicate(0, 13) ++ [0.5]) ==
               {:error, :bcr_e012, %{detail: :parity_days_not_exact_non_negative_integers}}

      assert Parity.parity_days([-1, 0, 0]) ==
               {:error, :bcr_e012, %{detail: :parity_days_not_exact_non_negative_integers}}

      assert Parity.parity_days(["0", 0, 0]) ==
               {:error, :bcr_e012, %{detail: :parity_days_not_exact_non_negative_integers}}

      assert Parity.parity_days(:not_a_list) ==
               {:error, :bcr_e012, %{detail: :parity_days_not_a_list}}
    end
  end
end
