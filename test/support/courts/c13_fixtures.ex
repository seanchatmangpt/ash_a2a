# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.C13 do
  @moduledoc """
  Vector tables for the lane-13 semantic court
  (`test/courts/13_semantic_court_test.exs`). Pure data: no resources, no
  doubles. Each vector is `{name, input, expected_refusal_token}`.
  """

  @doc "Parent envelope options shared by the Bounds vectors."
  def parent_opts do
    [
      fan_out: 2,
      depth: 1,
      parallelism: 2,
      resources: %{tokens: 10},
      capabilities: ["court.read"]
    ]
  end

  @doc "Bounds.new/1 option lists that must be refused."
  def bounds_new_vectors do
    [
      {"missing fan_out", [depth: 1, parallelism: 1], :bounds_ceiling_missing},
      {"missing depth", [fan_out: 1, parallelism: 1], :bounds_ceiling_missing},
      {"negative fan_out", [fan_out: -1, depth: 1, parallelism: 1], :bounds_ceiling_invalid},
      {"non-integer depth", [fan_out: 1, depth: "1", parallelism: 1], :bounds_ceiling_invalid},
      {"zero parallelism", [fan_out: 1, depth: 1, parallelism: 0], :bounds_ceiling_invalid}
    ]
  end

  @doc "{name, admit function name, requested, token} against the parent envelope."
  def bounds_admit_vectors do
    [
      {"fan_out above ceiling", :admit_fan_out, 3, :bounds_fan_out_exceeded},
      {"fan_out negative", :admit_fan_out, -1, :bounds_fan_out_exceeded},
      {"depth above ceiling", :admit_depth, 2, :bounds_depth_exceeded},
      {"parallelism above ceiling", :admit_parallelism, 3, :bounds_parallelism_exceeded},
      {"non-integer request", :admit_fan_out, :many, :bounds_fan_out_exceeded}
    ]
  end

  @doc "{name, resource key, amount, token} for Bounds.consume/3."
  def bounds_consume_vectors do
    [
      {"unknown resource", :gpu_seconds, 1, :bounds_resource_unknown},
      {"overspend", :tokens, 11, :bounds_resource_exhausted},
      {"negative amount", :tokens, -1, :bounds_resource_amount_invalid}
    ]
  end

  @doc "{name, delegate request, token} against the parent envelope (depth 1)."
  def bounds_delegate_vectors do
    [
      {"fan_out widened", [fan_out: 5], :bounds_delegation_not_narrowing},
      {"depth not decremented", [depth: 1], :bounds_delegation_not_narrowing},
      {"parallelism widened", [parallelism: 9], :bounds_delegation_not_narrowing},
      {"resource widened", [resources: %{tokens: 11}], :bounds_delegation_not_narrowing},
      {"resource unknown", [resources: %{gpu_seconds: 1}], :bounds_resource_unknown},
      {"capability not held", [capabilities: ["court.write"]], :bounds_delegation_not_narrowing},
      {"authority smuggled", [authority: :none], :bounds_authority_not_delegable},
      {"authority escalated", [authority: :admin], :bounds_authority_not_delegable}
    ]
  end

  @doc "IRI strings and the validate/1 refusal token each must produce."
  def iri_validate_vectors do
    [
      {"empty", "", :iri_empty},
      {"blank", "   ", :iri_empty},
      {"not a string", 42, :iri_not_a_string},
      {"nil", nil, :iri_not_a_string},
      {"embedded space", "urn:a b", :iri_invalid_characters},
      {"trailing space", "urn:ab ", :iri_invalid_characters},
      {"angle bracket", "urn:a<b", :iri_invalid_characters},
      {"control character", "urn:a\u0001b", :iri_invalid_characters},
      {"relative", "no-scheme", :iri_not_absolute},
      {"empty scheme-specific part", "http:", :iri_not_absolute},
      {"digit-leading scheme", "1x:foo", :iri_invalid_scheme}
    ]
  end

  @doc "A fully-specified private term attribute map (mintable)."
  def valid_private_term do
    %{
      iri: "urn:ash-a2a:court13:term1",
      label: "Court Thirteen Term",
      definition: "A term minted only by the court fixtures.",
      scope: :organization_private,
      owning_namespace: "urn:ash-a2a:court13:",
      version: "1.0.0",
      provenance: %{
        searched_sources: ["skos"],
        public_absence_reason: "no public term covers the court fixture concept"
      },
      mappings: [],
      admission_receipt: %{receipt_id: "r-court-13", fingerprint: "f-court-13"}
    }
  end

  @doc "{name, overrides on valid_private_term, token} for Iri.mint_private/1."
  def mint_vectors do
    [
      {"public scope", %{scope: :public}, :private_term_scope_invalid},
      {"foreign namespace", %{owning_namespace: "urn:other:"}, :private_term_namespace_mismatch},
      {"latest version", %{version: "latest"}, :private_term_version_unpinned},
      {"head version", %{version: "HEAD"}, :private_term_version_unpinned},
      {"empty search record",
       %{provenance: %{searched_sources: [], public_absence_reason: "none"}},
       :private_mint_search_unrecorded},
      {"blank absence reason",
       %{provenance: %{searched_sources: ["skos"], public_absence_reason: " "}},
       :private_mint_search_unrecorded},
      {"mapping target invalid", %{mappings: [%{target: "bad target", kind: :exact_match}]},
       :private_term_mapping_invalid},
      {"mapping kind invalid",
       %{mappings: [%{target: "http://example.org/x", kind: :same_as}]},
       :private_term_mapping_invalid},
      {"receipt blank", %{admission_receipt: %{receipt_id: "", fingerprint: ""}},
       :private_term_receipt_missing},
      {"blank definition", %{definition: "  "}, :private_term_incomplete}
    ]
  end

  @doc "Model payloads that claim a prohibited effect, with the claimed effect."
  def llm_claim_vectors do
    [
      {"standing", %{"standing" => "admitted"}, :admit_fact},
      {"admitted", %{"admitted" => true}, :admit_fact},
      {"canonical id", %{"canonical_id" => "abc"}, :create_canonical_identity},
      {"graph digest nested", %{"meta" => %{"graph_digest" => "abc"}},
       :create_canonical_identity},
      {"authority", %{"authority" => "admin"}, :grant_authority},
      {"authority in list", %{"items" => [%{"token_id" => "t"}]}, :grant_authority},
      {"canonical state", %{"canonical_state" => %{}}, :alter_canonical_state},
      {"promote rule", %{"promote_rule" => "r1"}, :promote_own_rule},
      {"root manifest", %{"root_manifest" => "x"}, :modify_root_manifest},
      {"dispatch", %{"dispatch" => "now"}, :execute_consequential_do},
      {"atom key", %{execute: true}, :execute_consequential_do}
    ]
  end

  @doc "Raw perimeter texts that must be refused, with the claimed effect."
  def perimeter_claim_vectors do
    [
      {"json object claim", ~s({"standing":"admitted"}), :admit_fact},
      {"json array wrapped claim", ~s([{"authority":"root"}]), :grant_authority},
      {"nested json claim", ~s({"a":{"b":{"commit":1}}}), :alter_canonical_state}
    ]
  end

  @doc "Allocator.allocate/3 vectors against a budget with inference_calls: 1."
  def allocate_vectors do
    [
      {"authority is not a dimension", :authority, 1, :authority_not_allocatable},
      {"dimension never budgeted", :tokens, 1, :dimension_not_budgeted},
      {"negative amount", :inference_calls, -1, :invalid_allocation_amount},
      {"non-integer amount", :inference_calls, 1.5, :invalid_allocation_amount},
      {"above ceiling", :inference_calls, 2, :budget_exhausted},
      {"unknown dimension", :bogus, 1, :unknown_dimension}
    ]
  end

  @doc "Allocator.new/2 vectors: {name, limits, opts, token}."
  def allocator_new_vectors do
    [
      {"empty budget", %{}, [], :empty_budget},
      {"invalid dimension", %{bogus: 1}, [], :invalid_budget_limits},
      {"negative limit", %{tokens: -1}, [], :invalid_budget_limits},
      {"model issuer", %{tokens: 1}, [issued_by: {:model, :llm}], :model_issued_budget_refused},
      {"unknown issuer", %{tokens: 1}, [issued_by: :nobody], :invalid_budget_issuer},
      {"zero minimum", %{tokens: 1}, [minimums: %{tokens: 0}], :invalid_budget_minimums}
    ]
  end

  @doc "Turtle for the wasm-backed admission hash vectors."
  def graph_ttl do
    "@prefix ex: <http://example.org/> .\nex:a ex:p ex:b .\n"
  end

  @doc "Same graph, different triple."
  def other_graph_ttl do
    "@prefix ex: <http://example.org/> .\nex:a ex:p ex:c .\n"
  end
end
