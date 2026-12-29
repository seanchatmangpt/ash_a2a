# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.RefusalCodes do
  @moduledoc false
  @rows %{
    # Genesis ingress (slots 5/6): the EXISTING typed refusal vocabulary atoms
    # registered for kernel classification (additive rows only; each atom is
    # minted by its owning Genesis module -- lib/genesis/mcp_pin.ex,
    # mcp_affordance.ex, a2a_delegation.ex -- never emitted raw anywhere else).
    # (=>-form rows precede keyword rows per Elixir map-literal grammar.)
    :"0xE560" => :blocked_policy,
    :"0xE561" => :blocked_policy,
    :"0xE562" => :blocked_policy,
    :"0xE563" => :blocked_policy,
    :"0xE564" => :blocked_policy,
    :"0xE565" => :blocked_evidence,
    :"0xE840" => :blocked_integrity,
    :"0xE841" => :blocked_policy,
    :"0xE842" => :blocked_state,
    :"0xE843" => :blocked_integrity,
    :"0xE844" => :blocked_policy,
    :"0xE845" => :blocked_integrity,
    :"0xE846" => :blocked_authority,
    :"0xE847" => :blocked_integrity,
    :"0xE848" => :blocked_integrity,
    :"0xE849" => :blocked_integrity,
    :"0xE84A" => :blocked_authority,
    :"0xE84B" => :blocked_policy,
    :"0xE201" => :blocked_state,
    # RFC-SJIRA-26.12.11 §4 / L9 (refusal_registry.toml)
    :"0xE811" => :blocked_integrity,
    :"0xE820" => :blocked_integrity,
    # CHRONON-FIBO-RFC-0001 & PPLAN-SAGA-RFC-0001 (0xE546-0xE547, 0xE880-0xE898)
    :"0xE546" => :blocked_state,
    :"0xE547" => :blocked_integrity,
    :"0xE880" => :blocked_invalid,
    :"0xE881" => :blocked_policy,
    :"0xE882" => :blocked_integrity,
    :"0xE883" => :blocked_policy,
    :"0xE884" => :blocked_authority,
    :"0xE885" => :blocked_policy,
    :"0xE886" => :blocked_invalid,
    :"0xE887" => :blocked_invalid,
    :"0xE888" => :blocked_invalid,
    :"0xE889" => :blocked_invalid,
    :"0xE88A" => :blocked_integrity,
    :"0xE88B" => :blocked_invalid,
    :"0xE88C" => :blocked_invalid,
    :"0xE88D" => :blocked_state,
    :"0xE88E" => :blocked_architecture,
    :"0xE88F" => :blocked_policy,
    :"0xE890" => :blocked_architecture,
    :"0xE891" => :blocked_architecture,
    :"0xE892" => :blocked_policy,
    :"0xE893" => :blocked_policy,
    :"0xE894" => :blocked_integrity,
    :"0xE895" => :blocked_policy,
    :"0xE896" => :blocked_state,
    :"0xE897" => :blocked_integrity,
    :"0xE898" => :blocked_architecture,
    # PccfV2 envelope bound on the ingress cross-compartment proof path (0xE549
    # semantics as atoms in the existing :pccf_len_* family; the hex code
    # 0xE549 itself stays unregistered and is never emitted).
    pccf_len_not_768: :blocked_invalid,
    pccf_len_vault_spill: :blocked_integrity,
    canonical_unencodable: :blocked_invalid,
    canonical_depth_exceeded: :blocked_invalid,
    canonical_float_forbidden: :blocked_invalid,
    canonical_type_forbidden: :blocked_invalid,
    canonical_key_type_forbidden: :blocked_invalid,
    canonical_key_collision: :blocked_invalid,
    canonical_schema_tag_required: :blocked_invalid,
    canonical_digest_mismatch: :blocked_invalid,
    effect_instance_missing_field: :blocked_invalid,
    prepared_effect_digest_mismatch: :blocked_integrity,
    prepared_record_identity_mismatch: :blocked_integrity,
    effect_claim_missing: :blocked_state,
    effect_in_flight: :blocked_state,
    consequence_unclassified: :blocked_policy,
    authority_unknown_decision: :blocked_authority,
    replay_effect_divergence: :blocked_integrity,
    kernel_bypass: :blocked_architecture,
    standing_unknown_outcome: :blocked_state,
    standing_evidence_missing: :blocked_evidence,
    effector_contract_violation: :blocked_architecture,
    bcr_e016: :blocked_policy,
    bcr_e017: :blocked_integrity,
    bcr_e018: :blocked_invalid,
    fm_clip: :blocked_policy,
    am_clip: :blocked_policy,
    station_floor: :blocked_policy,
    collation_floor: :blocked_policy,
    zero_custom: :blocked_policy,
    horizon_trap: :blocked_policy,
    custody_breach: :blocked_evidence,
    pccf_len_not_binary: :blocked_invalid,
    # W-C2 RFC-HOR-0001 Human-Oracle Membrane refusal vocabulary (additive, zero B-9 deferred band)
    hor_e001: :blocked_invalid,
    hor_e002: :blocked_authority,
    hor_e003: :blocked_policy,
    hor_e004: :blocked_state,
    hor_e005: :blocked_state,
    # W-C2 RFC-BCR-0001 Core + Amendment A2 EHT Capacity Membrane (A1 V-TAS deferred to W-C3/B-9)
    bcr_e001: :blocked_invalid,
    bcr_e002: :blocked_integrity,
    bcr_e003: :blocked_state,
    bcr_e004: :blocked_policy,
    bcr_e005: :blocked_evidence,
    bcr_e006: :blocked_integrity,
    bcr_e007: :blocked_policy,
    bcr_e008: :blocked_policy,
    bcr_e009: :blocked_policy,
    bcr_e010: :blocked_policy,
    bcr_e011: :blocked_architecture,
    bcr_e012: :blocked_invalid,
    bcr_e013: :blocked_integrity,
    bcr_e014: :blocked_policy,
    bcr_e015: :blocked_evidence,
    bcr_e022: :blocked_state,
    bcr_e023: :blocked_evidence,
    bcr_e024: :blocked_invalid,
    bcr_e025: :blocked_integrity,
    # W-C2 lane L2-HOR-PIPELINE HumanOracle dossier boundary atoms (additive;
    # keyword-form rows after the =>-form rows per map-literal grammar)
    dossier_size_not_768: :blocked_invalid,
    dossier_vault_spill: :blocked_integrity,
    # WAVE_R2 R2-C2 RFC-CONFIGSEC-0001 zero-disk Merkle loader refusal
    configsec_ambient_bypass_refused: :blocked_policy
  }
  def rows, do: @rows
  def codes, do: Map.keys(@rows)
  def known?(c), do: Map.has_key?(@rows, c)
  def classify(c), do: Map.fetch(@rows, c)
end
