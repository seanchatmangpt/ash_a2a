# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Semantic.Refusal do
  @moduledoc """
  RFC-SA2A-001 S42 refusal-class taxonomy for the semantic boundary.

  ## A refusal is a lawful outcome, not an error

  RFC S42 is explicit on this point and this module encodes it structurally:
  every `t:t/0` carries `lawful?: true`, and a refusal is something the
  boundary *produces on purpose* when the evidence required to proceed is
  absent, malformed, or insufficient. It is not an exception, not a crash,
  and not a bug report. "The system refused" and "the system failed" are
  different observations and must never be collapsed -- an unhandled crash
  is `:blocked_resource`/`BLOCKED_RESOURCE`, a lawfully withheld admission
  is one of the `REFUSED_*` classes, and an unmodelled situation is
  `BLOCKED_UNKNOWN` (which is *not* a refusal of the subject, only an
  admission that no classification exists yet).

  This is the S43 fail-closed posture: when in doubt the boundary refuses
  with a named class, it never proceeds on silence.

  ## The 18 classes

  Fifteen `REFUSED_*` classes, two `BLOCKED_*` classes, one `UNSUPPORTED_*`
  class:

    * `:refused_identity` -- the subject cannot be identified, or two
      identities that must be distinct collide (envelope id, request id,
      command dedup, continuation fingerprint, semantic-subject digest).
    * `:refused_namespace` -- a term, prefix, predicate, or object is
      outside the registered/closed namespace for this profile.
    * `:refused_structure` -- the payload's shape is wrong: missing fields,
      wrong arity, unparsable wire form, or a failed ShEx structural check.
    * `:refused_shacl` -- a real SHACL validation report is non-conformant.
    * `:refused_rule` -- a rule/derivation-level check refused the content
      (N3/Datalog entailment, content admissibility rules).
    * `:refused_falsifier` -- a declared falsifier actually fired.
    * `:refused_provenance` -- an assertion is not grounded in its declared
      source, or provenance is absent where it is required.
    * `:refused_profile` -- the declared profile is malformed or does not
      admit this envelope. (A profile that is well-formed but simply not
      implemented here is `:unsupported_profile`, not this.)
    * `:refused_plan` -- planning refused: no operators, no goal, a
      synthesis/compilation failure, or an inadmissible plan shape.
    * `:refused_capability` -- the named capability does not resolve, is not
      canonical, or has no projected action.
    * `:refused_authority` -- authority is required and absent, mismatched,
      or the authority ceiling for candidate-standing state was violated.
    * `:refused_consequence` -- consequence class is unclassified, or a
      consequence-bearing transition is barred (kill switch, not cancelable).
    * `:refused_receipt` -- a receipt could not be anchored, committed, or
      found, or a receipt identity required as evidence is missing.
    * `:refused_bounds` -- a declared bound (`bounds` on the envelope,
      resource ceilings) would be exceeded.
    * `:refused_meta_rigor` -- the *claim about rigor itself* fails: a
      standing asserted without the evidence that standing requires, a
      required predecessor skipped, standing inferred from a forbidden
      source, or standing self-declared by the sender.
    * `:blocked_unknown` -- no classification exists for this situation.
      `UNKNOWN != ADMITTED` and `UNKNOWN != REFUSED`: this records that the
      boundary does not know, which is itself a fail-closed stop.
    * `:blocked_resource` -- a real local resource is unavailable (a binary
      not built, a store down, a worker exit, a crash). The subject was
      never judged.
    * `:unsupported_profile` -- the profile is well-formed and legible but
      this runtime does not implement it. `UNSUPPORTED != REFUSED`.

  ## Mapping layer, not a migration

  `ash_a2a` already carries typed refusal codes across `AshA2A.CommandBus`,
  `AshA2A.Planning`, `AshA2A.Planning.GoalFacts`, `AshA2A.Semantic.Admission`,
  `AshA2A.SemanticSubject`, and the receipt/store layer. Those codes are
  load-bearing and directly asserted on by existing tests. This module does
  **not** rename, wrap, or replace any of them.

  `classify/1` is a total function from an existing native code to its S42
  class, and `from_error/2` lifts an existing `{:error, %{code: ..}}` /
  `{:error, atom}` / bare-atom refusal into a `t:t/0` while **preserving the
  original code verbatim** in the `:code` field. Callers that already match
  on `%{code: :authority_required}` keep working unchanged; callers that want
  the taxonomy ask for `.class`.

  `classify/1` is total by construction: every code present in `lib/` today
  is explicitly mapped (see `mapping/0`), and anything unmapped falls through
  to `:blocked_unknown` rather than raising -- because "I have no
  classification for this" is itself a real, honest, fail-closed answer, and
  a crash in the classifier would be a worse outcome than an admitted
  unknown.

  ## Fields

    * `:class` -- one of `classes/0`. The S42 taxonomy class.
    * `:code` -- the originating native code, preserved verbatim.
    * `:stage` -- the boundary stage that refused (conventionally one of
      `AshA2A.Semantic.Standing.states/0`, but any atom naming a real stage
      is accepted; the stage is evidence about *where*, not a second
      taxonomy).
    * `:detail` -- free term carrying the specific detail.
    * `:lawful?` -- always `true`. Present so that code reading a refusal
      cannot accidentally treat it as an exception without seeing the flag.
    * `:receipt` -- optional opaque 32-byte committed receipt (`nil` until
      `commit/2` attaches one). Provenance: the derivation shape is parity
      with the strata-valve-pack refusal receipt (pack commit `8210f1b24`,
      parity court `seam-29-l26` verdict IDENTICAL): SHA-256 over the class
      label, a zero separator byte, and `:erlang.term_to_binary/1` of
      `{code, stage, subject}`.
  """

  @refused_classes [
    :refused_identity,
    :refused_namespace,
    :refused_structure,
    :refused_shacl,
    :refused_rule,
    :refused_falsifier,
    :refused_provenance,
    :refused_profile,
    :refused_plan,
    :refused_capability,
    :refused_authority,
    :refused_consequence,
    :refused_receipt,
    :refused_bounds,
    :refused_meta_rigor
  ]

  @blocked_classes [:blocked_unknown, :blocked_resource]
  @unsupported_classes [:unsupported_profile]
  @classes @refused_classes ++ @blocked_classes ++ @unsupported_classes

  @enforce_keys [:class, :code, :stage]
  defstruct [:class, :code, :stage, :detail, :receipt, lawful?: true]

  @type class ::
          :refused_identity
          | :refused_namespace
          | :refused_structure
          | :refused_shacl
          | :refused_rule
          | :refused_falsifier
          | :refused_provenance
          | :refused_profile
          | :refused_plan
          | :refused_capability
          | :refused_authority
          | :refused_consequence
          | :refused_receipt
          | :refused_bounds
          | :refused_meta_rigor
          | :blocked_unknown
          | :blocked_resource
          | :unsupported_profile

  @type t :: %__MODULE__{
          class: class(),
          code: atom(),
          stage: atom(),
          detail: term(),
          receipt: binary() | nil,
          lawful?: true
        }

  # Total map from every native refusal code present in `lib/` (plus the
  # codes this semantic-envelope layer itself emits) to its S42 class.
  # Grouped by class, in the S42 order, so a reader can audit one class at
  # a time. Codes here are NEVER renamed -- this is a projection of the
  # existing vocabulary, not a replacement for it.
  @mapping %{
    # --- WAVE_R1 X07 FM-RevOps (0xE560-0xE565), DFLSS CAS (0xE201), & Genesis/V27 A2A (0xE840-0xE84B) ---
    :"0xE201" => :refused_consequence,
    :"0xE560" => :refused_rule,
    :"0xE561" => :refused_rule,
    :"0xE562" => :refused_bounds,
    :"0xE563" => :refused_rule,
    :"0xE564" => :refused_bounds,
    :"0xE565" => :refused_consequence,
    :"0xE840" => :refused_identity,
    :"0xE841" => :refused_profile,
    :"0xE842" => :refused_consequence,
    :"0xE843" => :refused_plan,
    :"0xE844" => :refused_bounds,
    :"0xE845" => :refused_provenance,
    :"0xE846" => :refused_authority,
    :"0xE847" => :refused_rule,
    :"0xE848" => :refused_identity,
    :"0xE849" => :refused_provenance,
    :"0xE84A" => :refused_authority,
    :"0xE84B" => :refused_rule,
    # RFC-SJIRA-26.12.11 §4 / L9 (refusal_registry.toml)
    :"0xE811" => :refused_receipt,
    :"0xE820" => :refused_authority,
    :"0xE546" => :refused_rule,
    :"0xE547" => :refused_receipt,
    :"0xE880" => :refused_structure,
    :"0xE881" => :refused_profile,
    :"0xE882" => :refused_receipt,
    :"0xE883" => :refused_rule,
    :"0xE884" => :refused_authority,
    :"0xE885" => :refused_identity,
    :"0xE886" => :refused_structure,
    :"0xE887" => :refused_structure,
    :"0xE888" => :refused_structure,
    :"0xE889" => :refused_structure,
    :"0xE88A" => :refused_receipt,
    :"0xE88B" => :refused_structure,
    :"0xE88C" => :refused_structure,
    :"0xE88D" => :refused_rule,
    :"0xE88E" => :refused_plan,
    :"0xE88F" => :refused_bounds,
    :"0xE890" => :refused_plan,
    :"0xE891" => :refused_plan,
    :"0xE892" => :refused_bounds,
    :"0xE893" => :refused_rule,
    :"0xE894" => :refused_receipt,
    :"0xE895" => :refused_bounds,
    :"0xE896" => :refused_rule,
    :"0xE897" => :refused_receipt,
    :"0xE898" => :refused_plan,
    am_clip: :refused_rule,
    fm_clip: :refused_rule,
    collation_floor: :refused_bounds,
    station_floor: :refused_bounds,
    zero_custom: :refused_rule,
    horizon_trap: :refused_bounds,
    custody_breach: :refused_consequence,
    configsec_ambient_bypass_refused: :refused_profile,
    # --- email / inbound-channel codes ---
    ambiguous: :refused_structure,
    bad_token: :refused_identity,
    missing_from: :refused_identity,
    no_decisions: :refused_structure,
    sender_not_allowlisted: :refused_authority,
    unknown_action: :refused_capability,
    unresolvable: :refused_structure,
    no_kernel_entry: :refused_authority,
    unsigned: :refused_identity,
    unsupported_input: :refused_structure,
    # --- v26.9.30 SPIFFE identity / DfCM fleet-court / semantic-interchange / standing receipts ---
    https_required: :refused_profile,
    denied: :refused_authority,
    invalid_attested_identity: :refused_identity,
    invalid_decision: :refused_structure,
    invalid_dfcm_court: :refused_structure,
    agent_exit: :blocked_resource,
    agent_unavailable: :blocked_resource,
    invalid_max_tasks: :refused_structure,
    invalid_dfcm_court_json: :refused_structure,
    invalid_dfcm_donor: :refused_structure,
    invalid_endpoint: :refused_structure,
    invalid_policy_context: :refused_structure,
    invalid_policy_decision_point: :refused_structure,
    invalid_spiffe_id: :refused_identity,
    invalid_spiffe_scheme: :refused_identity,
    missing_dfcm_court: :refused_structure,
    missing_local_certificate_issuer: :refused_authority,
    missing_policy_evidence: :refused_authority,
    missing_trust_domain: :refused_identity,
    pagination_request_mutated: :refused_structure,
    pdp_mixup: :refused_identity,
    refused_dfcm_projection: :refused_structure,
    refused_dfcm_projection_shape: :refused_structure,
    external_standing_conflated: :refused_authority,
    runtime_authority_conflated: :refused_authority,
    semantic_interchange_external_standing_conflated: :refused_authority,
    semantic_interchange_identity_mismatch: :refused_identity,
    semantic_interchange_invalid_input: :refused_structure,
    semantic_interchange_runtime_authority_conflated: :refused_authority,
    semantic_interchange_self_declared_standing: :refused_authority,
    spiffe_authority_invalid: :refused_identity,
    spiffe_pdp_binding_mismatch: :refused_identity,
    spiffe_query_fragment_forbidden: :refused_structure,
    standing_receipt_digest_replay_mismatch: :refused_receipt,
    standing_receipt_source_invalid: :refused_receipt,
    unknown_dfcm_donor: :refused_identity,
    # --- AuthZEN PolicyEvidence / PDP client / MCP projection (below authority)
    decision_malformed: :refused_structure,
    mcp_arguments_malformed: :refused_structure,
    mcp_tool_name_missing: :refused_structure,
    pdp_bad_response: :refused_structure,
    pdp_endpoint_missing: :refused_structure,
    pdp_endpoint_not_https: :refused_profile,
    pdp_not_https: :refused_profile,
    pdp_mismatch: :refused_identity,
    pdp_unreachable: :blocked_resource,
    policy_evidence_mismatch: :refused_authority,
    policy_evidence_missing: :refused_authority,
    # --- merged C1/C2 consequence-kernel + replan-port codes (v26.9.28) ----
    # --- v26.9.29 hardening codes (authority/actuator/strict JSON) ----------
    duplicate_json_key: :refused_structure,
    # --- framing / parse / field codes ---
    bad_magic: :refused_structure,
    crc_mismatch: :refused_structure,
    invalid_last_seen_generation: :refused_structure,
    invalid_load_avg: :refused_structure,
    invalid_p28_fields: :refused_structure,
    invalid_pccf_fields: :refused_structure,
    invalid_plane: :refused_structure,
    invalid_receipt_header: :refused_structure,
    invalid_target_binary: :refused_structure,
    invalid_utc: :refused_structure,
    invalid_wire_frame_args: :refused_structure,
    json: :refused_structure,
    llm_output_not_a_string: :refused_structure,
    malformed_receipt_header: :refused_structure,
    missing_entries: :refused_structure,
    truncated_frame: :refused_structure,
    truncated_gzip: :refused_structure,
    pccf_len_export_not_found: :refused_structure,
    pccf_len_vault_spill: :refused_bounds,
    pccf_wasm_refused: :refused_structure,
    payload_too_large: :refused_bounds,
    # --- claim / session identity ---
    claim_lost: :refused_identity,
    not_claim_owner: :refused_identity,
    no_such_session: :refused_identity,
    already_complete: :refused_identity,
    # --- resource-blocked ---
    cores_unavailable: :blocked_resource,
    effect_claim_store_full: :blocked_resource,
    prepared_store_full: :blocked_resource,
    git_identity_missing: :blocked_resource,
    audience_not_registered: :refused_authority,
    audience_unconfigured: :refused_authority,
    email_token_key_missing: :refused_authority,
    email_token_key_too_short: :refused_authority,
    reply_token_expired: :refused_authority,
    expired_token: :refused_authority,
    approver_revoked_during_issuance: :refused_authority,
    already_claimed: :refused_consequence,
    effect_claim_missing: :refused_consequence,
    effect_in_flight: :refused_consequence,
    effector_contract_violation: :refused_consequence,
    authority_unknown_decision: :blocked_unknown,
    kernel_bypass: :refused_consequence,
    prepared_effect_digest_mismatch: :refused_consequence,
    prepared_record_identity_mismatch: :refused_consequence,
    certificate_refused: :refused_authority,
    refused: :refused_authority,
    budget_exceeded: :refused_bounds,
    canonical_unencodable: :refused_structure,
    effect_instance_missing_field: :refused_structure,
    invalid_enum: :refused_structure,
    invalid_portable_replan_envelope: :refused_structure,
    missing_domain: :refused_plan,
    missing_initial: :refused_plan,
    plan_not_found: :refused_plan,
    replan_subject_drift: :refused_plan,
    replay_effect_divergence: :refused_receipt,
    ash_pplan_unavailable: :blocked_resource,
    beam4pm_unavailable: :blocked_resource,
    ferroplan_unavailable: :blocked_resource,
    replan_provider_unavailable: :blocked_resource,
    provider_required: :blocked_resource,
    reconcile_required: :blocked_unknown,
    standing_unknown_outcome: :blocked_unknown,
    unsupported_algorithm: :unsupported_profile,
    unsupported_formalism: :unsupported_profile,

    # --- transport / receipt-store codes (merge reconciliation) ------------
    bad_signature: :refused_authority,
    bad_key: :refused_authority,
    malformed: :refused_structure,
    stale_timestamp: :refused_bounds,
    unconfirmed: :refused_receipt,
    receipt_store_not_configured: :blocked_resource,
    # --- R projection receipt codes (lib/ash_a2a/receipt/r_projection.ex) -
    r_projection_receipt_required: :refused_receipt,
    r_projection_binding_unverified: :refused_receipt,
    r_projection_anchor_missing: :refused_provenance,
    r_projection_anchor_malformed: :refused_structure,
    r_projection_work_order_unavailable: :refused_receipt,
    r_projection_consequence_unknown: :refused_consequence,
    r_projection_standing_not_durable: :refused_receipt,
    # --- C1 canonical identity / prepared-effect store (merged factory branches) ---
    canonical_depth_exceeded: :refused_bounds,
    canonical_digest_mismatch: :refused_identity,
    effect_digest_mismatch: :refused_identity,
    envelope_message_mismatch: :refused_identity,
    invalid_certificate_wire: :refused_structure,
    malformed_certificate: :refused_structure,
    payload_profile: :refused_structure,
    bad_time: :refused_structure,
    sub_second_time: :refused_structure,
    authority_transport_refused: :blocked_resource,
    actuator_transport_refused: :blocked_resource,
    canonical_schema_tag_required: :refused_structure,
    canonical_type_forbidden: :refused_structure,
    prepared_authentication_failed: :refused_receipt,
    prepared_key_unavailable: :blocked_resource,
    prepared_state_unknown: :refused_receipt,
    prepared_transition_refused: :refused_receipt,
    principal_mismatch: :refused_identity,
    unknown_refusal_code: :blocked_unknown,
    resume_timeout: :blocked_resource,
    too_late: :blocked_resource,
    canonical_float_forbidden: :refused_structure,
    canonical_key_collision: :refused_structure,
    canonical_key_type_forbidden: :refused_structure,
    canonical_non_finite_number: :refused_structure,
    claim_conflict: :refused_identity,
    prepared_duplicate: :refused_identity,
    stale_fence: :refused_consequence,
    stale_generation: :refused_consequence,
    unknown_effector: :refused_capability,
    blocked_unknown: :blocked_unknown,
    # --- merged C1 W3-W5 consequence-kernel codes (v26.9.29) ----------------
    claim_fence_refused: :refused_consequence,
    consequence_kernel_required: :refused_consequence,
    direct_dispatch_forbidden: :refused_consequence,
    independent_effect_claim_required: :refused_consequence,
    insufficient_replay_evidence: :refused_receipt,
    invalid_chicago_report: :refused_structure,
    invalid_claim_identity: :refused_identity,
    invalid_consequence: :refused_consequence,
    invalid_outcome: :refused_structure,
    invalid_receipt_chain: :refused_receipt,
    not_consequential: :refused_consequence,
    not_unknown_outcome: :refused_consequence,
    prepared_digest_mismatch: :refused_identity,
    prepared_digest_missing: :refused_identity,
    prepared_not_completed: :refused_consequence,
    prepared_record_missing: :refused_receipt,
    raw_effect_path: :refused_consequence,
    reconciliation_required: :refused_consequence,
    refused_semantic_evidence: :refused_provenance,
    already_completed: :refused_consequence,
    # CASTLE edge-capability intake (lib/ash_a2a/castle_capability_intake.ex, PR #64).
    unknown_castle_edge_donor: :refused_identity,
    retry_forbidden: :refused_consequence,
    # --- merged W5 authenticated effect claims and recovery (origin/main) ---
    effect_already_claimed: :refused_identity,
    effect_claim_authentication_failed: :refused_receipt,
    effect_claim_duplicate: :refused_identity,
    effect_claim_exact_subject_mismatch: :refused_identity,
    effect_claim_key_invalid: :blocked_resource,
    effect_claim_not_found: :refused_receipt,
    effect_claim_subject_invalid: :refused_identity,
    effect_claim_transition_refused: :refused_receipt,
    independent_effect_claim_store_required: :refused_consequence,
    receipt_chain_invalid: :refused_receipt,
    reconciliation_requires_unknown_outcome: :refused_consequence,
    replay_evidence_mismatch: :refused_receipt,
    retry_forbidden_until_reconciliation: :refused_consequence,
    retry_forbidden_while_doing: :refused_consequence,
    retry_not_admitted: :refused_consequence,
    standing_not_established: :refused_consequence,
    # RFC-SA2A-004 receipt outbox integrity (lib/ash_a2a/receipt_outbox.ex).
    outbox_bad_tag: :refused_receipt,
    outbox_untagged_entry: :refused_receipt,
    outbox_key_unavailable: :blocked_resource,
    # --- REFUSED_IDENTITY -------------------------------------------------
    semantic_identity_invalid: :refused_identity,
    policy_phenotype_digest_mismatch: :refused_identity,
    policy_population_digest_mismatch: :refused_identity,
    policy_population_rdf_identity_mismatch: :refused_identity,
    semantic_ir_unsealed: :refused_identity,
    semantic_ir_seal_invalid: :refused_identity,
    semantic_source_mismatch: :refused_identity,
    invalid_request_id: :refused_identity,
    command_conflict: :refused_identity,
    unclaimed_command: :refused_identity,
    continuation_fingerprint_invalid: :refused_identity,
    refused_semantic_subject: :refused_identity,
    already_exists: :refused_identity,
    conflict: :refused_identity,
    in_flight: :refused_identity,
    envelope_id_missing: :refused_identity,
    # GALL-029/030 candidate/receipt identity-binding checks
    # (lib/ash_a2a/gall/process_intervention.ex).
    candidate_digest_mismatch: :refused_identity,
    candidate_binding_mismatch: :refused_identity,
    receipt_candidate_binding_mismatch: :refused_identity,
    # v26.9.25/26 durable execution snapshots
    # (lib/ash_a2a/execution_snapshot.ex): the claim/start/checkpoint/lose
    # lifecycle refuses a transition whose execution-identity precondition is
    # absent -- same shape as `unclaimed_command` / `in_flight` above. The
    # worker binding, the claimed state, or the monotonic history digest that
    # names this exact execution is missing or conflicting.
    claim_not_allowed: :refused_identity,
    start_not_allowed: :refused_identity,
    checkpoint_not_monotonic: :refused_identity,
    worker_loss_not_applicable: :refused_identity,
    # `AshA2A.Semantic.WorkEnvelope` (ash_a2a#27): a lease/receipt offered
    # against something that is not a bound checkpoint has no subject to be
    # about; a supplied graph digest that differs from the digest the peer
    # observed is two identities that must agree colliding.
    refused_unbound_checkpoint: :refused_identity,
    refused_graph_identity_mismatch: :refused_identity,

    # AshA2A.Email.Webhook / Plug.ApiKeyVerifier: provider/credential authentication refusals.
    bad_cert_url: :refused_identity,
    bad_signature_encoding: :refused_identity,
    bad_signature_version: :refused_identity,
    signature_unverified: :refused_identity,
    topic_mismatch: :refused_identity,
    unknown_provider: :refused_identity,
    not_configured: :refused_identity,
    missing_api_key: :refused_identity,
    gen_smtp_not_available: :refused_capability,

    # --- REFUSED_NAMESPACE ------------------------------------------------
    unknown_condition_axis: :refused_namespace,
    undeclared_predicate: :refused_namespace,
    policy_population_custom_rdf_predicate: :refused_namespace,
    policy_population_custom_rdf_class: :refused_namespace,
    undeclared_object: :refused_namespace,
    foreign_format: :refused_namespace,
    kind_namespace_unregistered: :refused_namespace,

    # --- REFUSED_STRUCTURE ------------------------------------------------
    semantic_fields_missing: :refused_structure,
    invalid_policy_phenotype: :refused_structure,
    invalid_policy_phenotype_transport: :refused_structure,
    invalid_policy_population: :refused_structure,
    invalid_policy_population_rdf: :refused_structure,
    invalid_population_kind: :refused_structure,
    population_requires_member: :refused_structure,
    homogeneous_population_requires_one_phenotype: :refused_structure,
    adaptive_population_requires_reaction_norm: :refused_structure,
    invalid_population_weight: :refused_structure,
    invalid_reaction_norm: :refused_structure,
    semantic_item_invalid: :refused_structure,
    semantic_goal_missing: :refused_structure,
    invalid_semantic_ir: :refused_structure,
    parse_yielded_no_triples: :refused_structure,
    parse_witness_inconclusive: :refused_structure,
    invalid_goal_facts: :refused_structure,
    ambiguous_goal_facts_shape: :refused_structure,
    invalid_fact_entry: :refused_structure,
    invalid_object_entry: :refused_structure,
    invalid_task_sequence_entry: :refused_structure,
    empty_task_sequence: :refused_structure,
    invalid_command_input: :refused_structure,
    invalid_phrase_template: :refused_structure,
    request_router_missing_input: :refused_structure,
    semantic_request_missing_text: :refused_structure,
    inconsistent_predicate_arity: :refused_structure,
    non_json_stdout: :refused_structure,
    bad_term: :refused_structure,
    kind_missing: :refused_structure,
    envelope_field_invalid: :refused_structure,
    envelope_payload_invalid: :refused_structure,
    envelope_json_invalid: :refused_structure,
    graph_shape_invalid: :refused_structure,
    standing_state_unknown: :refused_structure,
    # GALL-003 command receipt's own subject-carrying field is absent, or
    # the receipt shape itself is not one this runtime understands
    # (lib/ash_a2a/gall/command_receipt.ex).
    semantic_subject_missing: :refused_structure,
    # `AshA2A.Semantic.WorkEnvelope` (ash_a2a#27): a descriptor that is not a
    # map, or a required semantic field that is absent or the wrong shape.
    refused_semantic_work_descriptor: :refused_structure,
    refused_missing_semantic_field: :refused_structure,
    refused_invalid_semantic_field: :refused_structure,
    # `AshA2A.Semantic.AdmissionPipeline`'s Identity stage: the engine
    # validated twice against fresh stores and the two canonical digests
    # disagreed, or no replay block was reported at all. A judgement that
    # does not replay identically has no stable identity to be about.
    replay_disagreement: :refused_identity,
    replay_missing: :refused_identity,
    # `AshA2A.Semantic.LawDocument`: a law document whose *shape* is wrong.
    # RDF.ex refused to parse the Turtle, or the ShExJ was not JSON / not an
    # object / declared no shapes. All structural, none of them a statement
    # about the subject graph.
    turtle_not_parseable: :refused_structure,
    shex_schema_not_json: :refused_structure,
    shex_schema_not_an_object: :refused_structure,
    shex_schema_has_no_shapes_key: :refused_structure,
    shex_shape_map_not_json: :refused_structure,
    shex_shape_map_not_a_list: :refused_structure,

    # --- REFUSED_SHACL ----------------------------------------------------
    # No native producer exists in `lib/` yet: SHACL validation is
    # GraphLaw's job (`validate_all/5`) and is not wired into this layer.
    # The class is defined so the wiring has a landing site, and so the
    # taxonomy is complete rather than partial.

    # --- REFUSED_RULE -----------------------------------------------------
    real_named_entity_not_admissible: :refused_rule,

    # --- REFUSED_FALSIFIER ------------------------------------------------
    # No native producer yet -- falsifier execution is not implemented in
    # this layer. Declared, not claimed.

    # --- REFUSED_PROVENANCE -----------------------------------------------
    ungrounded_assertion: :refused_provenance,
    # v26.9.25/26 frozen released capability closure
    # (lib/ash_a2a/capability_release.ex): strict release mode gates execution
    # on the frozen closure as required grounding evidence; when the closure
    # itself is absent, the execution cannot be grounded -- provenance is
    # absent where it is required, not a judgement about the capability.
    capability_release_closure_missing: :refused_provenance,

    # --- REFUSED_PROFILE --------------------------------------------------
    profile_invalid: :refused_profile,

    # --- REFUSED_PLAN -----------------------------------------------------
    no_hddl_operators: :refused_plan,
    no_canonical_capabilities: :refused_plan,
    semantic_replan_failed: :refused_plan,
    semantic_compilation_failed: :refused_plan,
    semantic_synthesis_failed: :refused_plan,
    invalid_semantic_plan_shape: :refused_plan,
    unexpected_planner_result: :refused_plan,
    hddl_solve_error: :refused_plan,
    unsupported_planner: :refused_plan,

    # --- REFUSED_CAPABILITY -----------------------------------------------
    capability_not_found: :refused_capability,
    action_not_found: :refused_capability,
    skill_not_found: :refused_capability,
    ambiguous_skill: :refused_capability,
    noncanonical_capability: :refused_capability,
    planner_capability_projection_missing: :refused_capability,
    # GALL-029/030 process-intervention capability checks
    # (lib/ash_a2a/gall/process_intervention.ex).
    capability_mismatch: :refused_capability,
    receipt_capability_mismatch: :refused_capability,
    requested_capability_id: :refused_capability,
    gall_029_admission_required: :refused_capability,
    # `AshA2A.Semantic.WorkEnvelope` (ash_a2a#27): the same capability named
    # both required and forbidden by one work descriptor.
    refused_capability_contradiction: :refused_capability,
    # v26.9.25/26 frozen released capability closure
    # (lib/ash_a2a/command_bus.ex `enforce_release_closure/2`): in strict
    # release mode a capability outside the frozen released closure stays
    # powerless -- same class as `gall_029_admission_required` above.
    capability_release_refused: :refused_capability,

    # --- REFUSED_AUTHORITY ------------------------------------------------
    authority_required: :refused_authority,
    # AshA2A.Email.KernelEntry: authenticated email sender without a live standing grant.
    email_no_live_grant: :refused_authority,
    # AshA2A.Email.TokenLedger: reply token already spent (replay of consumed authority).
    already_consumed: :refused_authority,
    temperament_cannot_encode_authority: :refused_authority,
    phenotype_authority_smuggling: :refused_authority,
    population_authority_smuggling: :refused_authority,
    authority_mismatch: :refused_authority,
    # `AshA2A.Authority.Decision.verdict/1`: a declared consequence that
    # contradicts (or lacks) the DSL attestation stays in the authority branch
    # (test/support/hosts/authority_decision_conformance.json: REFUSED_AUTHORITY).
    consequence_unattested: :refused_authority,
    authority_grant_not_admissible: :refused_authority,
    semantic_authority_ceiling_violated: :refused_authority,
    semantic_package_authority_ceiling_violated: :refused_authority,
    planner_authority_ceiling_violated: :refused_authority,
    authority_requirement_unknown: :refused_authority,
    # GALL-029/030 independent-observer verification requirements
    # (lib/ash_a2a/gall/process_intervention.ex).
    independent_observer_required: :refused_authority,
    independent_observer_not_verified: :refused_authority,

    # --- REFUSED_CONSEQUENCE ----------------------------------------------
    consequence_unclassified: :refused_consequence,
    kill_switch_tripped: :refused_consequence,
    not_cancelable: :refused_consequence,
    consequence_class_unknown: :refused_consequence,
    # GALL-003 command-receipt consequence binding
    # (lib/ash_a2a/gall/command_receipt.ex).
    non_consequence_receipt: :refused_consequence,
    consequence_terminal_state_unbound: :refused_consequence,
    # v26.9.25/26 durable execution snapshots
    # (lib/ash_a2a/execution_snapshot.ex): completion is the consequence-
    # bearing transition of the snapshot lifecycle; barring it from a
    # non-running state, or repeating it for an execution that already
    # carries a terminal consequence, is the same class as `kill_switch_tripped`.
    completion_not_allowed: :refused_consequence,
    duplicate_consequence: :refused_consequence,

    # --- REFUSED_RECEIPT --------------------------------------------------
    receipt_anchor_unavailable: :refused_receipt,
    receipt_commit_failed: :refused_receipt,
    receipt_commit_pending: :refused_receipt,
    receipt_not_completed: :refused_receipt,
    continuation_receipt_not_found: :refused_receipt,
    # GALL-003/GALL-029 receipt-identity binding checks
    # (lib/ash_a2a/gall/command_receipt.ex, process_intervention.ex).
    invalid_gall_command_receipt: :refused_receipt,
    receipt_command_mismatch: :refused_receipt,
    # v26.9.25/26 durable execution snapshots
    # (lib/ash_a2a/execution_snapshot.ex): a supplied consequence-receipt
    # digest that does not match the receipt bound to the execution is a
    # receipt-identity mismatch, like `receipt_command_mismatch`.
    receipt_binding_mismatch: :refused_receipt,

    # --- REFUSED_BOUNDS ---------------------------------------------------
    max_children: :refused_bounds,
    invalid_condition_axis_range: :refused_bounds,
    condition_out_of_range: :refused_bounds,
    standing_bounds_exceeded: :refused_bounds,

    # --- REFUSED_META_RIGOR -----------------------------------------------
    # "You are claiming a standing you have not evidenced."
    ontology_requires_admitted_semantics: :refused_meta_rigor,
    planning_ir_requires_admitted_semantics: :refused_meta_rigor,
    standing_self_declared: :refused_meta_rigor,
    standing_history_declared: :refused_meta_rigor,
    standing_predecessor_skipped: :refused_meta_rigor,
    standing_inferred: :refused_meta_rigor,
    standing_terminal: :refused_meta_rigor,
    standing_evidence_missing: :refused_meta_rigor,
    standing_evidence_invalid: :refused_meta_rigor,
    standing_terminal_evidence_invalid: :refused_meta_rigor,
    # The `AshA2A.Semantic.Standing` evidence-ledger codes: an envelope
    # presenting a standing its own sealed history does not evidence.
    standing_ledger_absent: :refused_meta_rigor,
    standing_ledger_malformed: :refused_meta_rigor,
    # GALL-030 bounded process intervention: a finding whose evidence
    # itself carries secret-bearing content must not be propagated further
    # (lib/ash_a2a/gall/process_intervention.ex).
    secret_bearing_finding: :refused_meta_rigor,
    standing_ledger_discontinuous: :refused_meta_rigor,
    standing_ledger_inconsistent: :refused_meta_rigor,
    standing_ledger_unsealed: :refused_meta_rigor,
    standing_evidence_too_deep: :refused_meta_rigor,
    # `AshA2A.Semantic.AdmissionStanding.advance/2` refusing a skipped,
    # repeated or regressing ladder step in the S13 admission pipeline.
    standing_transition_invalid: :refused_meta_rigor,

    # --- BLOCKED_UNKNOWN --------------------------------------------------
    not_found: :blocked_unknown,
    continuation_package_not_found: :blocked_unknown,
    unclassified_error: :blocked_unknown,
    # The GraphLaw engine did not answer the question that was asked: the
    # dialect entry is absent, or the report shape is not one this runtime
    # understands. That is `UNKNOWN`, not a refusal of the subject -- and,
    # per `AshA2A.Semantic.AdmissionPipeline`, still fail-closed.
    graphlaw_dialect_missing: :blocked_unknown,
    graphlaw_report_malformed: :blocked_unknown,
    graphlaw_unexpected_result: :blocked_unknown,

    # --- BLOCKED_RESOURCE -------------------------------------------------
    hddl_cli_not_built: :blocked_resource,
    not_compiled: :blocked_resource,
    missing_opt: :blocked_resource,
    enoent: :blocked_resource,
    eexist: :blocked_resource,
    no_kill_binary: :blocked_resource,
    invalid_pid: :refused_structure,
    semantic_worker_exit: :blocked_resource,
    receipt_store_unavailable: :blocked_resource,
    actuation_store_unavailable: :blocked_resource,
    peer_b_unavailable: :blocked_resource,
    parse_witness_missing: :blocked_resource,
    dispatch_crashed: :blocked_resource,
    # `AshA2A.GraphLaw.Wasm` transport: the real engine could not be reached
    # or did not run. A missing artifact, a missing host script, no `node`, a
    # non-zero host exit, or non-JSON output are all resource conditions --
    # the subject was never judged, so none of them may be read as a verdict
    # about it.
    graphlaw_wasm_not_found: :blocked_resource,
    graphlaw_host_script_not_found: :blocked_resource,
    node_executable_not_found: :blocked_resource,
    graphlaw_host_exit: :blocked_resource,
    graphlaw_host_error: :blocked_resource,
    graphlaw_host_non_json: :blocked_resource,
    graphlaw_host_unexpected: :blocked_resource,
    graphlaw_non_json_result: :blocked_resource,
    graphlaw_result_arity: :blocked_resource,
    graphlaw_request_not_encodable: :blocked_resource,
    graphlaw_engine_error: :blocked_resource,

    # --- UNSUPPORTED_PROFILE ----------------------------------------------
    unknown_profile: :unsupported_profile,
    # --- RFC-SA2A-001/002 merge-round codes (v26.9.16) --------------------
    # Classified by the transition each refuses; engine/host/tooling
    # unavailability is BLOCKED_RESOURCE, never a semantic refusal.
    # BLOCKED_RESOURCE
    artifact_not_found: :blocked_resource,
    bad_name: :blocked_resource,
    conformance_vectors_missing: :blocked_resource,
    conformance_vectors_missing_digest: :blocked_resource,
    construct_manufacturer_failed: :blocked_resource,
    engine_input_missing: :blocked_resource,
    fixture_not_found: :blocked_resource,
    graphlaw_abi_failure: :blocked_resource,
    graphlaw_arity_mismatch: :blocked_resource,
    graphlaw_bad_response: :blocked_resource,
    graphlaw_call_error: :blocked_resource,
    graphlaw_call_failed: :blocked_resource,
    graphlaw_call_raised: :blocked_resource,
    graphlaw_driver_error: :blocked_resource,
    graphlaw_driver_exit: :blocked_resource,
    graphlaw_driver_not_found: :blocked_resource,
    graphlaw_error: :blocked_resource,
    graphlaw_host_bad_descriptor: :blocked_resource,
    graphlaw_host_bad_response: :blocked_resource,
    graphlaw_host_executable_not_found: :blocked_resource,
    graphlaw_host_exited: :blocked_resource,
    graphlaw_host_failed: :blocked_resource,
    graphlaw_host_not_available: :blocked_resource,
    graphlaw_host_not_built: :blocked_resource,
    graphlaw_host_port_closed: :blocked_resource,
    graphlaw_host_timeout: :blocked_resource,
    graphlaw_instantiation_failed: :blocked_resource,
    graphlaw_manifest_unreadable: :blocked_resource,
    graphlaw_node_not_found: :blocked_resource,
    graphlaw_non_binary_payload: :blocked_resource,
    graphlaw_non_json: :blocked_resource,
    graphlaw_non_json_stdout: :blocked_resource,
    graphlaw_not_started: :blocked_resource,
    graphlaw_result_arity_mismatch: :blocked_resource,
    graphlaw_session_result_count_mismatch: :blocked_resource,
    graphlaw_shim_not_found: :blocked_resource,
    graphlaw_timeout: :blocked_resource,
    graphlaw_unavailable: :blocked_resource,
    graphlaw_unexpected_host_payload: :blocked_resource,
    graphlaw_unexpected_in_beam_result: :blocked_resource,
    graphlaw_unexpected_payload: :blocked_resource,
    graphlaw_unexpected_result_arity: :blocked_resource,
    graphlaw_unknown_function: :blocked_resource,
    graphlaw_unsupported_function: :blocked_resource,
    # Corpus fence: export name has no passing conformance vector (FNOX-SJ-GLAW-3).
    graphlaw_out_of_corpus: :refused_capability,
    graphlaw_wasm_missing: :blocked_resource,
    graphlaw_wasm_not_available: :blocked_resource,
    graphlaw_wasm_not_vendored: :blocked_resource,
    graphlaw_wasm_unreadable: :blocked_resource,
    host_failed: :blocked_resource,
    host_non_json_stdout: :blocked_resource,
    malformed_result: :blocked_resource,
    manifest_non_json: :blocked_resource,
    manifest_not_found: :blocked_resource,
    node_not_available: :blocked_resource,
    non_json_engine_result: :blocked_resource,
    non_json_manifest: :blocked_resource,
    non_json_output: :blocked_resource,
    non_json_vectors: :blocked_resource,
    ontology_manifest_unreadable: :blocked_resource,
    cargo_build_failed: :blocked_resource,
    cargo_not_found: :blocked_resource,
    graphlaw_repo_not_found: :blocked_resource,
    praxis_not_found: :blocked_resource,
    sa2a_corpus_dir_missing: :blocked_resource,
    sa2a_corpus_empty: :blocked_resource,
    sa2a_corpus_file_missing: :blocked_resource,
    sa2a_corpus_manifest_unreadable: :blocked_resource,
    sa2a_corpus_not_found: :blocked_resource,
    sa2a_graphlaw_driver_error: :blocked_resource,
    sa2a_graphlaw_non_json_stdout: :blocked_resource,
    sa2a_graphlaw_nonzero_exit: :blocked_resource,
    sa2a_graphlaw_unavailable: :blocked_resource,
    timeout: :blocked_resource,
    unexpected_engine_output: :blocked_resource,
    wasm_output_missing: :blocked_resource,
    wasm_pack_failed: :blocked_resource,
    wasm_pack_not_found: :blocked_resource,
    wasmex_instantiate_failed: :blocked_resource,
    wasmex_unavailable: :blocked_resource,
    # BLOCKED_UNKNOWN
    no_resolver: :blocked_unknown,
    resolver_failed: :blocked_unknown,
    sa2a_not_computed: :blocked_unknown,
    sa2a_upstream_not_computed: :blocked_unknown,
    # REFUSED_AUTHORITY
    authority_not_allocatable: :refused_authority,
    composition_authority_ceiling_raised: :refused_authority,
    envelope_incomplete: :refused_authority,
    llm_authority_ceiling_violated: :refused_authority,
    model_issued_budget_refused: :refused_authority,
    projection_authority_ceiling_violated: :refused_authority,
    self_grant_refused: :refused_authority,
    # REFUSED_BOUNDS
    allocation_exhausted: :refused_bounds,
    bound_reached: :refused_bounds,
    bounds_authority_ceiling_violated: :refused_bounds,
    bounds_authority_not_delegable: :refused_bounds,
    bounds_capability_invalid: :refused_bounds,
    bounds_capability_not_delegated: :refused_bounds,
    bounds_ceiling_invalid: :refused_bounds,
    bounds_ceiling_missing: :refused_bounds,
    bounds_delegation_not_narrowing: :refused_bounds,
    bounds_depth_exceeded: :refused_bounds,
    bounds_depth_exhausted: :refused_bounds,
    bounds_fan_out_exceeded: :refused_bounds,
    bounds_parallelism_exceeded: :refused_bounds,
    evidence_bounds_amount_invalid: :refused_bounds,
    evidence_bounds_authority_ceiling_violated: :refused_bounds,
    evidence_bounds_ceiling_invalid: :refused_bounds,
    evidence_bounds_ceiling_missing: :refused_bounds,
    evidence_fan_out_exceeded: :refused_bounds,
    bounds_resource_amount_invalid: :refused_bounds,
    bounds_resource_exhausted: :refused_bounds,
    bounds_resource_invalid: :refused_bounds,
    bounds_resource_unknown: :refused_bounds,
    budget_exhausted: :refused_bounds,
    dimension_not_budgeted: :refused_bounds,
    empty_budget: :refused_bounds,
    invalid_allocation_amount: :refused_bounds,
    invalid_budget_issuer: :refused_bounds,
    invalid_budget_limits: :refused_bounds,
    invalid_budget_minimums: :refused_bounds,
    plan_package_bound_contents_invalid: :refused_bounds,
    plan_package_invalid_bound: :refused_bounds,
    plan_package_production_bounds_missing: :refused_bounds,
    plan_package_resource_envelope_incomplete: :refused_bounds,
    reissue_below_consumed: :refused_bounds,
    unbounded_production_operation: :refused_bounds,
    unknown_dimension: :refused_bounds,
    # REFUSED_CAPABILITY
    composition_preconditions_unmet: :refused_capability,
    composition_self_composition: :refused_capability,
    # REFUSED_CONSEQUENCE
    admitted_artifact_mutation_refused: :refused_consequence,
    llm_effect_refused: :refused_consequence,
    refused_sparql_update_on_canonical: :refused_consequence,
    unknown_llm_effect: :refused_consequence,
    unknown_not_executable: :refused_consequence,
    # REFUSED_FALSIFIER
    refused_falsifier: :refused_falsifier,
    unknown_falsifier: :refused_falsifier,
    # REFUSED_IDENTITY
    artifact_rejected: :refused_identity,
    calver_invalid: :refused_identity,
    canonical_digest_turtle_ntriples_disagree: :refused_identity,
    compatibility_cross_identity: :refused_identity,
    compatibility_declaration_invalid: :refused_identity,
    compatibility_undeclared: :refused_identity,
    construct_package_unverifiable: :refused_identity,
    construct_projection_package_mismatch: :refused_identity,
    construct_projection_unverifiable: :refused_identity,
    graphlaw_host_id_mismatch: :refused_identity,
    graphlaw_session_replay_diverged: :refused_identity,
    graphlaw_unexpected_digest: :refused_identity,
    sa2a_corpus_digest_mismatch: :refused_identity,
    sa2a_identical_runtimes: :refused_identity,
    semantic_digest_mismatch: :refused_identity,
    wasm_digest_mismatch: :refused_identity,
    # REFUSED_META_RIGOR
    compile_back_requires_candidate: :refused_meta_rigor,
    compile_back_requires_resolution: :refused_meta_rigor,
    machinery_requires_deterministic_function: :refused_meta_rigor,
    sa2a_corpus_unmanifested_file: :refused_meta_rigor,
    unknown_machinery_kind: :refused_meta_rigor,
    # REFUSED_NAMESPACE
    concept_label_missing: :refused_namespace,
    iri_empty: :refused_namespace,
    iri_invalid_characters: :refused_namespace,
    iri_not_a_string: :refused_namespace,
    private_term_incomplete: :refused_namespace,
    runtime_semantic_individualism_refused: :refused_namespace,
    semantic_identity_absent: :refused_namespace,
    semantic_identity_unmapped: :refused_namespace,
    semantic_label_collision_unmapped: :refused_namespace,
    # REFUSED_PLAN
    plan_package_manual_edit_not_canonical: :refused_plan,
    plan_package_projection_unverifiable: :refused_plan,
    plan_package_semantic_goal_missing: :refused_plan,
    projection_manual_edit_not_canonical: :refused_plan,
    projection_ontology_mismatch: :refused_plan,
    projection_requires_admitted_graph: :refused_plan,
    projection_requires_admitted_planning_ir: :refused_plan,
    projection_source_drift: :refused_plan,
    selection_candidate_unverifiable: :refused_plan,
    selection_no_candidates: :refused_plan,
    selection_scorer_invalid: :refused_plan,
    # REFUSED_PROFILE
    selection_candidate_profile_violation: :refused_profile,
    # REFUSED_PROVENANCE
    illegal_standing_transition: :refused_provenance,
    llm_standing_claim_refused: :refused_provenance,
    non_adjacent_evidence_promotion: :refused_provenance,
    # REFUSED_RECEIPT
    actuation_conflict: :refused_receipt,
    actuation_in_flight: :refused_receipt,
    insufficient_replay_identity: :refused_receipt,
    receipt_digest_mismatch: :refused_receipt,
    unclaimed_actuation: :refused_receipt,
    # Blob / JSON / stream / OCEL sink / delivery codes.
    accumulator_unavailable: :blocked_resource,
    deliver_timeout: :blocked_resource,
    ocel_jsonl_path_unset: :blocked_resource,
    stream_idle_timeout: :blocked_resource,
    input_required_unsupported: :unsupported_profile,
    invalid_loupe_frame: :refused_structure,
    missing_digest: :refused_structure,
    # REFUSED_STRUCTURE
    canonical_digest_expected_triples: :refused_structure,
    canonical_digest_unknown_format: :refused_structure,
    construct_manufacturer_invalid_result: :refused_structure,
    construct_subject_invalid: :refused_structure,
    invalid_resolver: :refused_structure,
    llm_output_not_a_map: :refused_structure,
    manifest_unknown_schema: :refused_structure,
    ocel_missing_events_or_objects: :refused_structure,
    ocel_not_an_object: :refused_structure,
    ontology_manifest_malformed: :refused_structure,
    ontology_unparseable: :refused_structure,
    profile_payload_invalid: :refused_structure,
    sa2a_corpus_manifest_invalid: :refused_structure,
    sa2a_corpus_vector_invalid: :refused_structure,
    serialize_bnode_in_predicate: :refused_structure,
    serialize_expected_triples: :refused_structure,
    serialize_invalid_bnode_label: :refused_structure,
    serialize_invalid_datatype: :refused_structure,
    engine_bad_input: :refused_structure,
    canonical_integer_out_of_range: :refused_structure,
    canonical_invalid_utf8: :refused_structure,
    decompress_failed: :refused_structure,
    invalid_clock: :refused_structure,
    invalid_duration: :refused_structure,
    invalid_n: :refused_structure,
    invalid_observation: :refused_structure,
    invalid_intent: :refused_structure,
    invalid_order_id: :refused_structure,
    invalid_scope: :refused_structure,
    invalid_source: :refused_structure,
    unknown_call: :refused_structure,
    strain: :refused_structure,
    canonical_size_exceeded: :refused_bounds,
    insufficient_dispersion: :refused_bounds,
    attestation: :refused_receipt,
    non_canonical_signature: :refused_receipt,
    authority: :refused_authority,
    expired: :refused_authority,
    not_holder: :refused_authority,
    unpinned: :refused_authority,
    gpm_floor: :refused_falsifier,
    mechanical_prior: :refused_falsifier,
    actuation_release_failed: :blocked_resource,
    escalation_failed: :blocked_resource,
    ledger_full: :blocked_resource,
    queue_full: :blocked_resource,
    not_checkpointed: :blocked_resource,
    unavailable: :blocked_resource,
    serialize_invalid_iri: :refused_structure,
    serialize_invalid_language_tag: :refused_structure,
    serialize_literal_out_of_object_position: :refused_structure,
    serialize_malformed_triple: :refused_structure,
    serialize_round_trip_mismatch: :refused_structure,
    serialize_unknown_format: :refused_structure,
    serialize_unparseable_ntriples: :refused_structure,
    serialize_unparseable_turtle: :refused_structure,
    serialize_unsupported_term: :refused_structure,
    unknown_resolver_kind: :refused_structure,
    # SEMANTIC-WORK / GALL-CLOSURE / SPG-CONFORMANCE guards (merged v26.9.28)
    missing_checkpoint: :refused_identity,
    missing_command: :refused_identity,
    missing_idempotency: :refused_identity,
    missing_subject: :refused_identity,
    procedure_identity: :refused_identity,
    procedure_identity_drift: :refused_identity,
    subject_identity_drift: :refused_identity,
    subject: :refused_identity,
    procedure: :refused_identity,
    missing_audit_consumer: :refused_structure,
    missing_primary_consumer: :refused_structure,
    missing_simulation_consumer: :refused_structure,
    missing_closure: :refused_structure,
    missing_refusal: :refused_structure,
    refused_invalid_envelope: :refused_structure,
    duplicate_case_id: :refused_structure,
    stimulus_checks_required: :refused_structure,
    stimulus_check: :refused_structure,
    assertion: :refused_structure,
    boundary: :refused_structure,
    replay: :refused_structure,
    admit_has_failing_check: :refused_structure,
    refusal_has_no_failing_check: :refused_structure,
    admit_preservation_contract: :refused_structure,
    stimulus_refusal_code_mismatch: :refused_structure,
    authority_exceeded: :refused_authority,
    missing_command_bus: :refused_authority,
    missing_standing: :refused_authority,
    invalid_do_count: :refused_consequence,
    bad_int: :refused_structure,
    bad_path: :refused_structure,
    bad_pid: :refused_structure,
    bad_ref: :refused_structure,
    bad_sha: :refused_structure,
    forbidden_character: :refused_structure,
    option_injection: :refused_structure,
    untyped_argument: :refused_structure,
    callback_not_permitted: :refused_authority,
    safe_exec_arg_refused: :refused_structure,
    safe_exec_executable_not_allowed: :refused_capability,
    safe_exec_unavailable: :blocked_resource,
    safe_exec_timeout: :blocked_resource,
    safe_exec_output_too_large: :blocked_resource,
    hddl_timeout: :blocked_resource,
    hddl_output_too_large: :blocked_resource,
    hddl_input_write_failed: :blocked_resource,
    hddl_cli_not_executable: :blocked_resource,
    actuation_already_committed: :refused_consequence,
    receipt_conflict: :refused_receipt,
    stale_claimant: :refused_authority,
    claims_corrupt: :blocked_resource,
    dlp_body_not_json: :refused_structure,
    frame_too_large: :refused_bounds,
    dlp_body_too_complex: :refused_bounds,
    dlp_body_timeout: :blocked_resource,
    missing_producer_repository: :refused_identity,
    missing_producer_sha: :refused_identity,
    missing_idempotency_key: :refused_structure,
    graphlaw_request_unwritable: :blocked_resource,
    claim_outcome_unrecorded: :refused_consequence,
    pipeline_refused: :refused_consequence,
    invalid_ferroplan_request: :refused_structure,
    reply_sender_raised: :blocked_resource,
    fresh_reader_timeout: :blocked_resource,
    receipts_full: :refused_bounds,
    cache_full: :refused_bounds,
    pin_store_full: :refused_bounds,
    authority_broker_unavailable: :blocked_resource,
    broker_unavailable: :blocked_resource,
    broker_invalid_return: :refused_structure,
    pin_store_unavailable: :blocked_resource,
    store_raised: :blocked_resource,
    store_exit: :blocked_resource,
    revoked_set_full: :refused_bounds,
    unexpected_result: :refused_structure,
    stream_too_large: :refused_bounds,
    token_refresh_raised: :blocked_resource,
    policy_population_not_encodable: :refused_structure,
    envelope_not_encodable: :refused_structure,
    token_refresh_failed: :blocked_resource,
    token_refresh_invalid: :refused_structure,
    ledger_key_missing: :refused_structure,
    escalate_without_challenge: :refused_structure,
    effect_claim_attrs_incomplete: :refused_consequence,
    card_not_encodable: :refused_structure,
    wasm_unreadable: :blocked_resource,
    sa2a_corpus_unreadable: :blocked_resource,
    sa2a_vector_metadata_invalid: :refused_structure,
    missing_plan_iri: :refused_structure,
    unexpected_command_bus_result: :refused_consequence,
    invalid_effect: :refused_structure,
    spiffe_path_invalid: :refused_identity,
    too_many_certificates: :refused_bounds,
    llm_profile_unavailable: :blocked_resource,
    observation_not_encodable: :refused_structure,
    llm_timeout: :blocked_resource,
    llm_raised: :blocked_resource,
    semantic_plan_too_large: :refused_bounds,
    agent_crashed: :blocked_resource,
    invalid_agent_reply: :refused_structure,
    cancel_crashed: :blocked_resource,
    journal_head_mismatch: :refused_receipt,
    prepared_record_unreplayable: :refused_receipt,
    dlp_streaming_refused: :refused_structure,
    invalid_digest: :refused_structure,
    push_config_limit_exceeded: :refused_bounds,
    claims_full: :refused_bounds,
    effect_claim_state_mismatch: :refused_consequence,
    claim_result_corrupt: :refused_receipt,
    invalid_generation: :refused_structure,
    invalid_result: :refused_structure,
    ttl_not_positive: :refused_structure,
    pool_unavailable: :blocked_resource,
    result_unrecorded: :refused_receipt,
    missing_actuation_id: :refused_structure,
    missing_command_id: :refused_structure,
    outcome_unrecorded: :refused_consequence,
    reply_send_failed: :blocked_resource,
    result_record_unavailable: :blocked_resource,
    graphlaw_job_write_failed: :blocked_resource,
    graphlaw_request_write_failed: :blocked_resource,
    svid_san_missing: :refused_identity,
    svid_san_mismatch: :refused_identity,
    missing_postcondition: :refused_consequence,
    false_admission: :refused_consequence,
    missing_compatibility: :refused_profile,
    missing_version: :refused_profile,
    missing_evidence: :refused_provenance,
    missing_finding: :refused_provenance,
    missing_observation: :refused_provenance,
    missing_ocel_event: :refused_provenance,
    missing_source_sha: :refused_provenance,
    authority_projection_missing: :refused_provenance,
    missing_falsifier: :refused_falsifier,
    missing_policy: :refused_rule,
    missing_seed: :refused_rule,
    nondeterministic_replay: :refused_rule,
    missing_receipt: :refused_receipt,
    missing_replay: :refused_receipt,
    receipt_projection_missing: :refused_receipt,
    missing_recovery: :refused_plan,
    missing_lease: :refused_bounds,
    missing_scope: :refused_bounds,
    scope_escape: :refused_bounds,
    # UNSUPPORTED_PROFILE
    plan_package_unknown_profile: :unsupported_profile,
    profile_not_activated: :unsupported_profile,
    semantic_profile_unknown: :unsupported_profile,
    unsupported_profile: :unsupported_profile,
    # `AshA2A.A2ATransport.Plug`'s typed no-op branch for a bare
    # `AshA2A.Protocol.Agent` (the agent does not support the operation).
    unsupported: :unsupported_profile,
    # v26.10.3 fix-forward (wave 2): cluster drain, SPIFFE identity, CMEK/KMS,
    # DLP, AuthZEN, passport-merkle and eval-scorer codes.
    # REFUSED_AUTHORITY
    refused_non_monotonic_grant: :refused_authority,
    unwrap_auth_failed: :refused_authority,
    # REFUSED_IDENTITY
    identity_path_invalid: :refused_identity,
    invalid_subject: :refused_identity,
    # REFUSED_CONSEQUENCE
    already_draining: :refused_consequence,
    cordoned: :refused_consequence,
    # REFUSED_BOUNDS
    dlp_body_too_large: :refused_bounds,
    # REFUSED_STRUCTURE
    bundle_raised: :refused_structure,
    empty: :refused_structure,
    envelope_not_a_map: :refused_structure,
    invalid_action: :refused_structure,
    invalid_request: :refused_structure,
    invalid_svid_frame: :refused_structure,
    kek_version_id: :refused_structure,
    malformed_wrapped_dek: :refused_structure,
    no_data_part: :refused_structure,
    not_a_list: :refused_structure,
    # BLOCKED_RESOURCE
    drain_manager_unavailable: :blocked_resource,
    pool_not_started: :blocked_resource,
    kms_unavailable: :blocked_resource,
    no_last_known_good: :blocked_resource,
    no_svid: :blocked_resource,
    no_trust_bundle: :blocked_resource,
    trust_bundle_expired: :blocked_resource,
    # v26.10.4 fix-forward (wave 3): OCEL2 evidence, SIEM telemetry, finops
    # budget and enterprise-pipeline stage-refusal labels.
    # REFUSED_STRUCTURE
    bad_field: :refused_structure,
    bad_json: :refused_structure,
    config_not_keyword: :refused_structure,
    endpoint_missing: :refused_structure,
    unknown_object_type: :refused_structure,
    # REFUSED_BOUNDS
    budget: :refused_bounds,
    residency: :refused_bounds,
    # BLOCKED_UNKNOWN
    # (`:outbound` is a pipeline STAGE label in `AshA2A.Enterprise.Pipeline`
    # stage_refusal/3, not a specific failure class; the honest explicit
    # classification is "no specific class exists".)
    outbound: :blocked_unknown,
    # UNSUPPORTED_PROFILE
    unknown_platform: :unsupported_profile,
    # v26.10.3 fix-forward: codes introduced by the protocol/agent, plug,
    # sse, client, card-cache, evidence, domain and grpc-framing modules
    # (wire/lifecycle codes on the A2A task, stream and framing surfaces),
    # classified per the S42 class docs above.
    # REFUSED_AUTHORITY
    unauthorized: :refused_authority,
    verify_raised: :refused_authority,
    # REFUSED_CAPABILITY
    no_such_run: :refused_capability,
    scheme_not_found: :refused_capability,
    task_not_found: :refused_capability,
    # REFUSED_CONSEQUENCE
    message_on_task: :refused_consequence,
    not_cancellable: :refused_consequence,
    terminal: :refused_consequence,
    # REFUSED_STRUCTURE
    bad_compressed_flag: :refused_structure,
    incomplete: :refused_structure,
    invalid_base64: :refused_structure,
    invalid_card_body: :refused_structure,
    # REFUSED_RECEIPT
    duplicate_receipts: :refused_receipt,
    # BLOCKED_RESOURCE
    ash_affidavit_unavailable: :blocked_resource,
    closed: :blocked_resource,
    get_task_unavailable: :blocked_resource,
    no_signal_waiter: :blocked_resource,
    opentelemetry_not_loaded: :blocked_resource,
    owner_fetch_unavailable: :blocked_resource,
    # REFUSED_AUTHORITY
    authority_gate_disabled: :refused_authority,
    forbidden: :refused_authority,
    graphlaw_wasm_unpinned_refused: :refused_authority,
    # REFUSED_IDENTITY
    context_mismatch: :refused_identity,
    coordinator_mismatch: :refused_identity,
    generation_mismatch: :refused_identity,
    unknown_session: :refused_identity,
    # REFUSED_STRUCTURE
    bad_gen: :refused_structure,
    invalid_artifact_update: :refused_structure,
    message_required: :refused_structure,
    version_conflict: :refused_structure,
    # Protocol.Agent subscribe opts (agent.ex), concurrent-writer CAS loss
    # (agent/state.ex `{:error, :stale}`, same shape as `version_conflict`),
    # and HTTP/JSON content-type refusal (transport/http_json.ex; sibling of
    # `payload_profile`/`unsupported_input`).
    invalid_subscribe_opts: :refused_structure,
    stale: :refused_structure,
    unsupported_media_type: :refused_structure,
    # REFUSED_BOUNDS: declared ceilings (max subscribers, handover max_pages,
    # client artifact-update cap) exceeded -- same class as `max_children`.
    too_many_artifact_updates: :refused_bounds,
    too_many_pages: :refused_bounds,
    too_many_subscribers: :refused_bounds,
    # DKIM (AshA2A.Email.DKIM), agent-card JWS (Protocol.AgentCardSignature),
    # agent-card truthfulness (Protocol.AgentCard), C2 transport, journals/ledger.
    # Signature/key standing: absent, uncovered, stale, revoked or too weak.
    alg_key_mismatch: :refused_authority,
    body_length_limit: :refused_authority,
    from_misaligned: :refused_authority,
    from_not_signed: :refused_authority,
    future_timestamp: :refused_authority,
    key_not_for_signing: :refused_authority,
    key_revoked: :refused_authority,
    missing_private_key: :refused_authority,
    no_signature: :refused_authority,
    no_signatures: :refused_authority,
    weak_key: :refused_authority,
    # Identity: digest mismatch / key id does not resolve to exactly one key.
    ambiguous_kid: :refused_identity,
    body_hash_mismatch: :refused_identity,
    # Wire shape.
    bad_protected_header: :refused_structure,
    c2_tls_config_invalid: :refused_structure,
    duplicate_tag: :refused_structure,
    malformed_message: :refused_structure,
    malformed_request: :refused_structure,
    malformed_signature: :refused_structure,
    malformed_signature_entry: :refused_structure,
    missing_alg: :refused_structure,
    missing_kid: :refused_structure,
    multiple_from: :refused_structure,
    non_canonicalizable_card: :refused_structure,
    # The agent card (declared profile) advertises what the runtime does not serve.
    capability_not_enabled: :refused_profile,
    security_requirement_undeclared: :refused_profile,
    security_scheme_not_configured: :refused_profile,
    unknown_binding: :refused_profile,
    unmounted_binding: :refused_profile,
    skill_not_public: :refused_capability,
    # Local resource unavailable; the subject was never judged.
    connect_failed: :blocked_resource,
    journal_failed: :blocked_resource,
    key_unavailable: :blocked_resource,
    ledger_unavailable: :blocked_resource,
    # `:global.trans` lock could not be acquired (cluster handover / event journal).
    lock_unavailable: :blocked_resource,
    not_stored: :blocked_resource,
    # UNSUPPORTED_PROFILE
    crit_unsupported: :unsupported_profile,
    unsupported_canonicalization: :unsupported_profile,
    unsupported_key: :unsupported_profile,
    unsupported_version: :unsupported_profile,
    compression_unsupported: :unsupported_profile,
    mtls: :unsupported_profile,
    no_supported_interface: :unsupported_profile,
    push_notifications_not_supported: :unsupported_profile,
    streaming_not_supported: :unsupported_profile,
    unsupported_operation: :unsupported_profile,
    user_artifacts_not_supported: :unsupported_profile
  }

  @doc "All 18 S42 classes, in RFC order."
  @spec classes() :: [class()]
  def classes, do: @classes

  @doc "The fifteen `REFUSED_*` classes."
  @spec refused_classes() :: [class()]
  def refused_classes, do: @refused_classes

  @doc "The two `BLOCKED_*` classes."
  @spec blocked_classes() :: [class()]
  def blocked_classes, do: @blocked_classes

  @doc "The `UNSUPPORTED_*` classes."
  @spec unsupported_classes() :: [class()]
  def unsupported_classes, do: @unsupported_classes

  @doc "True when `value` is a real S42 class."
  @spec class?(term()) :: boolean()
  def class?(value), do: value in @classes

  @doc """
  The full native-code -> S42-class mapping.

  Exposed so a drift test can assert that every refusal code actually
  present in `lib/` is explicitly classified rather than silently falling
  through to `:blocked_unknown`.

  The table above is merged over codes contributed by provider modules: any
  compiled `:ash_a2a` module exporting `__sa2a_refusal_codes__/0` (every
  `AshA2A.Chicago.Court` does, via its `refusal_codes/0` callback). New
  subsystems classify their own codes without editing this table; entries
  naming a non-taxonomy class are ignored, and this table wins on conflict.
  """
  @spec mapping() :: %{atom() => class()}
  def mapping, do: Map.merge(provided_mapping(), @mapping)

  # Codes that share the `code:` shape but name an ADMITTED outcome, not a
  # refusal (e.g. `AshA2A.Authority.Decision`'s `{:admitted, %{code:
  # :authority_admitted}}`). Giving them a refusal class would be false; they
  # are listed so the drift test can tell them apart from unclassified codes.
  # `:x` is the SafeError.redact/1 doctest's placeholder code, not a refusal.
  @non_refusal_codes [:authority_admitted, :x, :normal, :shutdown]

  @doc "Outcome codes that are not refusals and therefore carry no S42 class."
  @spec non_refusal_codes() :: [atom()]
  def non_refusal_codes, do: @non_refusal_codes

  @doc """
  Total classification of a native refusal code into its S42 class.

  Unmapped codes classify as `:blocked_unknown` -- an honest "no
  classification exists" rather than a raise.

      iex> AshA2A.Semantic.Refusal.classify(:authority_required)
      :refused_authority

      iex> AshA2A.Semantic.Refusal.classify(:hddl_cli_not_built)
      :blocked_resource

      iex> AshA2A.Semantic.Refusal.classify(:no_such_code_anywhere)
      :blocked_unknown
  """
  @spec classify(atom()) :: class()
  def classify(code) when is_atom(code) do
    case Map.fetch(@mapping, code) do
      {:ok, class} -> class
      :error -> Map.get(provided_mapping(), code, :blocked_unknown)
    end
  end

  # Provider codes, cached per compiled module set (a recompile that adds or
  # removes modules changes the key and refreshes the cache).
  defp provided_mapping do
    modules = AshA2A.BeamFile.modules_exporting(:ash_a2a, :__sa2a_refusal_codes__, 0)
    key = {__MODULE__, :provided_mapping, :erlang.phash2(modules)}

    case :persistent_term.get(key, nil) do
      nil ->
        provided =
          modules
          |> Enum.flat_map(&Map.to_list(&1.__sa2a_refusal_codes__()))
          |> Enum.filter(fn {code, class} -> is_atom(code) and class in @classes end)
          |> Map.new()

        :persistent_term.put(key, provided)
        provided

      provided ->
        provided
    end
  end

  @doc """
  Builds a refusal with an explicit class.

  Raises `ArgumentError` on an unknown class or a non-atom code/stage --
  those are programmer errors in the refusing code itself, not runtime
  refusals of a subject, and must not be silently absorbed.
  """
  @spec new(class(), atom(), atom(), term()) :: t()
  def new(class, code, stage, detail \\ nil)

  def new(class, code, stage, detail)
      when class in @classes and is_atom(code) and is_atom(stage) do
    %__MODULE__{class: class, code: code, stage: stage, detail: detail}
  end

  def new(class, code, stage, _detail) do
    raise ArgumentError,
          "invalid AshA2A.Semantic.Refusal #{inspect({class, code, stage})}; " <>
            "class must be one of #{inspect(@classes)} and code/stage must be atoms"
  end

  @doc """
  Lifts an existing `ash_a2a` refusal into the S42 taxonomy without
  renaming it.

  Accepts every refusal shape already in use in this codebase:

    * `%AshA2A.Semantic.Refusal{}` -- returned as-is (stage filled in if it
      was `nil`).
    * `%{code: code}` (optionally with `:detail`) -- the `AshA2A.CommandBus`
      / `AshA2A.Planning` / `AshA2A.Semantic.Admission` shape.
    * `{:error, inner}` -- unwrapped and re-dispatched.
    * `{:refused_semantic_subject, field}` -- the `AshA2A.SemanticSubject`
      shape.
    * a bare atom -- the `{:error, :not_found}` family.
    * anything else -- `:blocked_unknown` / `:unclassified_error`, carrying
      the original term as `:detail`.

  Example:

      iex> alias AshA2A.Semantic.Refusal
      iex> r = Refusal.from_error(%{code: :authority_required, detail: "x"}, :authorize)
      iex> {r.class, r.code, r.stage, r.detail, r.lawful?}
      {:refused_authority, :authority_required, :authorize, "x", true}
  """
  @spec from_error(term(), atom()) :: t()
  def from_error(error, stage \\ :unspecified)

  def from_error(%__MODULE__{stage: nil} = refusal, stage), do: %{refusal | stage: stage}
  def from_error(%__MODULE__{} = refusal, _stage), do: refusal

  def from_error({:error, inner}, stage), do: from_error(inner, stage)

  def from_error({:refused_semantic_subject, field}, stage) when is_atom(field) do
    new(:refused_identity, :refused_semantic_subject, stage, field)
  end

  def from_error(%{code: code} = map, stage) when is_atom(code) do
    new(classify(code), code, stage, Map.get(map, :detail))
  end

  def from_error(code, stage) when is_atom(code) and not is_nil(code) do
    new(classify(code), code, stage, nil)
  end

  def from_error(other, stage) do
    new(:blocked_unknown, :unclassified_error, stage, other)
  end

  @doc """
  The terminal standing state this refusal lands the envelope in.

  `REFUSED_*` -> `:refused`, `BLOCKED_RESOURCE` -> `:blocked`,
  `BLOCKED_UNKNOWN` -> `:unknown`, `UNSUPPORTED_PROFILE` -> `:unsupported`.

      iex> AshA2A.Semantic.Refusal.terminal_standing(
      ...>   AshA2A.Semantic.Refusal.new(:blocked_resource, :enoent, :parse)
      ...> )
      :blocked
  """
  @spec terminal_standing(t()) :: :refused | :blocked | :unknown | :unsupported
  def terminal_standing(%__MODULE__{class: class}) when class in @refused_classes, do: :refused
  def terminal_standing(%__MODULE__{class: :blocked_resource}), do: :blocked
  def terminal_standing(%__MODULE__{class: :blocked_unknown}), do: :unknown
  def terminal_standing(%__MODULE__{class: :unsupported_profile}), do: :unsupported

  @doc """
  Attaches an opaque committed receipt to a refusal, computed over the
  subject that was refused.

  Existing constructors (`new/4`, `from_error/2`) are unchanged and leave
  `:receipt` as `nil` -- this is additive, no breaking change. The
  derivation is the strata-valve parity shape (see the `:receipt` field
  doc): SHA-256 over `class label <> 0x00 <> term_to_binary({code, stage,
  subject})`.

      iex> r = AshA2A.Semantic.Refusal.commit(
      ...>   AshA2A.Semantic.Refusal.new(:refused_authority, :authority_required, :authorize),
      ...>   {:task, "t-1"}
      ...> )
      iex> byte_size(r.receipt)
      32
  """
  @spec commit(t(), term()) :: t()
  def commit(%__MODULE__{} = refusal, subject) do
    %{refusal | receipt: receipt(refusal.class, refusal.code, refusal.stage, subject)}
  end

  @doc """
  The raw receipt derivation for a refused subject (32 bytes).

  Kept public so cross-implementation parity courts can pin byte-equality
  against the strata-valve derivation without building a struct.
  """
  @spec receipt(class(), atom(), atom(), term()) :: binary()
  def receipt(class, code, stage, subject)
      when is_atom(class) and is_atom(code) and is_atom(stage) do
    :crypto.hash(
      :sha256,
      Atom.to_string(class) <>
        <<0>> <> :erlang.term_to_binary({code, stage, subject}, [:deterministic])
    )
  end

  @doc "JSON-shaped serialization of a refusal (string keys, string values)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = refusal) do
    %{
      "class" => Atom.to_string(refusal.class),
      "code" => Atom.to_string(refusal.code),
      "stage" => Atom.to_string(refusal.stage),
      "detail" => detail_string(refusal.detail),
      "receipt" => receipt_string(refusal.receipt),
      "lawful" => refusal.lawful?
    }
  end

  defp receipt_string(nil), do: nil
  defp receipt_string(receipt) when is_binary(receipt), do: Base.encode16(receipt)

  defp detail_string(nil), do: nil
  defp detail_string(detail) when is_binary(detail), do: detail
  defp detail_string(detail) when is_atom(detail), do: Atom.to_string(detail)
  defp detail_string(detail), do: inspect(detail, limit: :infinity, printable_limit: :infinity)
end
