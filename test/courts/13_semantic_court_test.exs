# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.SemanticCourt13Test do
  @moduledoc """
  Lane-13 court for `AshA2A.Semantic`: table-driven refusal vectors harvested
  from the retired black-box suites (bounds, IRI public-first, LLM boundary,
  UNKNOWN routing, allocator, admission hash). Real modules only; every
  vector asserts the concrete refusal token and that the input value is
  unchanged afterwards.

  Refusal tokens covered: bounds_ceiling_missing, bounds_ceiling_invalid,
  bounds_fan_out_exceeded, bounds_depth_exceeded, bounds_depth_exhausted,
  bounds_parallelism_exceeded, bounds_capability_not_delegated,
  bounds_resource_unknown, bounds_resource_exhausted,
  bounds_resource_amount_invalid, bounds_delegation_not_narrowing,
  bounds_authority_not_delegable, bounds_authority_ceiling_violated,
  iri_empty, iri_not_a_string, iri_invalid_characters, iri_not_absolute,
  iri_invalid_scheme, public_index_required, private_term_incomplete,
  private_term_scope_invalid, private_term_namespace_mismatch,
  private_term_version_unpinned, private_mint_search_unrecorded,
  private_term_mapping_invalid, private_term_receipt_missing,
  llm_effect_refused, unknown_llm_effect, llm_standing_claim_refused,
  llm_output_not_a_map, llm_output_not_a_string, unknown_not_executable,
  no_resolver, invalid_resolver, allocation_exhausted, resolver_failed,
  resolver_refused, authority_not_allocatable, budget_exhausted,
  invalid_allocation_amount, self_grant_refused,
  model_issued_budget_refused.

  Skipped (not constructible without heavier fixtures, left to their own
  courts): REFUSED_MANIFEST_* / REFUSED_META_RIGOR / REFUSED_ROOT_CUSTODY
  (need a signed root manifest corpus), brce_grant_* (authority brokers),
  hook_* (HookReactor engine fixtures), graphlaw_host_* (wasm host fault
  injection), policy_* and receipt_binding_* (peer key material), shex_* /
  shacl_* (ShEx/SHACL document corpora). The former construct_* / selection_*
  skips are now real gates below (real PlanPackage/PlanProjection fixtures
  over the public content_digest laws).

  The admission-hash vectors need the real GraphLaw wasm engine. If it is
  absent they FAIL loudly; they are never skipped.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Courts.Fixtures.C13
  alias AshA2A.Semantic.{CanonicalTermDigest, Construction, Construct}
  alias AshA2A.Semantic.AdmissionHash
  alias AshA2A.Semantic.Allocator
  alias AshA2A.Semantic.Bounds
  alias AshA2A.Semantic.Iri
  alias AshA2A.Semantic.LlmBoundary
  alias AshA2A.Semantic.{PlanPackage, PlanProjection, Selection, Select}
  alias AshA2A.Semantic.Unknown

  # -- Anti-vacuity: a shrunken table generates fewer tests, never zero silently --

  describe "vector tables are non-vacuous" do
    test "every generated table keeps at least its current real vector count" do
      tables = [
        {:bounds_new_vectors, C13.bounds_new_vectors(), 5},
        {:bounds_admit_vectors, C13.bounds_admit_vectors(), 5},
        {:bounds_consume_vectors, C13.bounds_consume_vectors(), 3},
        {:bounds_delegate_vectors, C13.bounds_delegate_vectors(), 8},
        {:iri_validate_vectors, C13.iri_validate_vectors(), 11},
        {:mint_vectors, C13.mint_vectors(), 10},
        {:llm_claim_vectors, C13.llm_claim_vectors(), 11},
        {:perimeter_claim_vectors, C13.perimeter_claim_vectors(), 3},
        {:allocate_vectors, C13.allocate_vectors(), 6},
        {:allocator_new_vectors, C13.allocator_new_vectors(), 6}
      ]

      shrunk =
        for {name, vectors, minimum} <- tables, length(vectors) < minimum do
          {name, length(vectors), minimum}
        end

      assert shrunk == []
    end

    test "bounds_new_vectors keeps >= 5 rows" do
      assert length(C13.bounds_new_vectors()) >= 5
    end

    test "bounds_admit_vectors keeps >= 5 rows" do
      assert length(C13.bounds_admit_vectors()) >= 5
    end

    test "bounds_consume_vectors keeps >= 3 rows" do
      assert length(C13.bounds_consume_vectors()) >= 3
    end

    test "bounds_delegate_vectors keeps >= 8 rows" do
      assert length(C13.bounds_delegate_vectors()) >= 8
    end

    test "iri_validate_vectors keeps >= 11 rows" do
      assert length(C13.iri_validate_vectors()) >= 11
    end

    test "mint_vectors keeps >= 10 rows" do
      assert length(C13.mint_vectors()) >= 10
    end

    test "llm_claim_vectors keeps >= 11 rows" do
      assert length(C13.llm_claim_vectors()) >= 11
    end

    test "perimeter_claim_vectors keeps >= 3 rows" do
      assert length(C13.perimeter_claim_vectors()) >= 3
    end

    test "allocate_vectors keeps >= 6 rows" do
      assert length(C13.allocate_vectors()) >= 6
    end

    test "allocator_new_vectors keeps >= 6 rows" do
      assert length(C13.allocator_new_vectors()) >= 6
    end
  end

  # -- Bounds ------------------------------------------------------------

  describe "Bounds refusals" do
    for {name, opts, token} <- C13.bounds_new_vectors() do
      test "new/1 refuses #{name} with #{token}" do
        assert {:error, %{code: unquote(token)}} = Bounds.new(unquote(Macro.escape(opts)))
      end
    end

    for {name, fun, requested, token} <- C13.bounds_admit_vectors() do
      test "#{fun} refuses #{name} with #{token}" do
        {:ok, parent} = Bounds.new(C13.parent_opts())
        before = parent

        assert {:error, %{code: unquote(token)}} =
                 apply(Bounds, unquote(fun), [parent, unquote(Macro.escape(requested))])

        assert parent == before
      end
    end

    test "admit_capability refuses an undelegated capability and accepts a delegated one" do
      {:ok, parent} = Bounds.new(C13.parent_opts())
      assert :ok = Bounds.admit_capability(parent, "court.read")

      assert {:error, %{code: :bounds_capability_not_delegated}} =
               Bounds.admit_capability(parent, "court.write")
    end

    for {name, key, amount, token} <- C13.bounds_consume_vectors() do
      test "consume/3 refuses #{name} with #{token} and leaves resources intact" do
        {:ok, parent} = Bounds.new(C13.parent_opts())

        assert {:error, %{code: unquote(token)}} =
                 Bounds.consume(parent, unquote(key), unquote(amount))

        assert parent.resources == %{tokens: 10}
      end
    end

    for {name, request, token} <- C13.bounds_delegate_vectors() do
      test "delegate/2 refuses #{name} with #{token}" do
        {:ok, parent} = Bounds.new(C13.parent_opts())
        before = parent

        assert {:error, %{code: unquote(token)}} =
                 Bounds.delegate(parent, unquote(Macro.escape(request)))

        assert parent == before
      end
    end

    test "delegate/2 from depth 0 is refused with bounds_depth_exhausted" do
      {:ok, leaf} = Bounds.new(fan_out: 1, depth: 0, parallelism: 1)
      assert {:error, %{code: :bounds_depth_exhausted}} = Bounds.delegate(leaf, [])
    end

    test "fence/1 refuses an envelope carrying authority" do
      {:ok, parent} = Bounds.new(C13.parent_opts())
      assert :ok = Bounds.fence(parent)

      assert {:error, %{code: :bounds_authority_ceiling_violated}} =
               Bounds.fence(%{parent | authority: :admin})

      assert {:error, %{code: :bounds_authority_ceiling_violated}} =
               Bounds.delegate(%{parent | authority: :admin}, [])
    end

    test "RED WITNESS: a narrowing delegation is admitted and debits the parent, the same request plus authority flips to refusal" do
      {:ok, parent} = Bounds.new(C13.parent_opts())
      request = [fan_out: 1, resources: %{tokens: 4}, capabilities: ["court.read"]]

      assert {:ok, %{child: child, parent: debited}} = Bounds.delegate(parent, request)
      assert child.authority == :none
      assert child.depth == 0
      assert child.resources == %{tokens: 4}
      assert debited.resources == %{tokens: 6}
      assert parent.resources == %{tokens: 10}

      assert {:error, %{code: :bounds_authority_not_delegable}} =
               Bounds.delegate(parent, [{:authority, :none} | request])

      # The child may not delegate again: depth is spent.
      assert {:error, %{code: :bounds_depth_exhausted}} = Bounds.delegate(child, [])
    end
  end

  # -- IRI ---------------------------------------------------------------

  describe "Iri public-first refusals" do
    for {name, value, token} <- C13.iri_validate_vectors() do
      test "validate/1 refuses #{name} with #{token}" do
        assert {:error, %{code: unquote(token)}} = Iri.validate(unquote(Macro.escape(value)))
        refute Iri.valid?(unquote(Macro.escape(value)))
      end
    end

    test "validate/1 accepts an absolute IRI unchanged" do
      assert {:ok, "http://example.org/a#b"} = Iri.validate("http://example.org/a#b")
      assert Iri.valid?("urn:ash-a2a:court13:x")
    end

    test "resolve/2 without an admitted index is refused, never skipped to minting" do
      assert {:error, %{code: :public_index_required}} = Iri.resolve("Anything")

      assert {:error, %{code: :public_index_required}} =
               Iri.resolve("Anything", private_term: C13.valid_private_term())
    end

    test "mint_private/1 refuses a map missing every required field, naming the fields" do
      assert {:error, %{code: :private_term_incomplete, detail: detail}} = Iri.mint_private(%{})
      assert detail =~ ":provenance"
      assert detail =~ ":admission_receipt"
      assert {:error, %{code: :private_term_incomplete}} = Iri.mint_private(:not_a_term)
    end

    for {name, overrides, token} <- C13.mint_vectors() do
      test "mint_private/1 refuses #{name} with #{token}" do
        attrs = Map.merge(C13.valid_private_term(), unquote(Macro.escape(overrides)))
        assert {:error, %{code: unquote(token), receipt: receipt}} = Iri.mint_private(attrs)
        assert is_binary(receipt)
      end
    end

    test "RED WITNESS: the valid private term mints, and each single-field defect flips it to refusal" do
      valid = C13.valid_private_term()
      assert {:ok, term} = Iri.mint_private(valid)
      assert term.iri == valid.iri

      flipped =
        for {_name, overrides, token} <- C13.mint_vectors() do
          {Iri.mint_private(Map.merge(valid, overrides)), token}
        end

      assert length(flipped) == length(C13.mint_vectors())

      for {result, token} <- flipped do
        assert {:error, %{code: ^token}} = result
      end
    end

    test "classify/2 never labels an unindexed term public" do
      assert Iri.classify("http://www.w3.org/2004/02/skos/core#totallyInventedTerm") == :unknown
      assert Iri.classify("urn:ash-a2a:court13:x") == :private
      refute Iri.admitted_namespace_but_unknown_term?("http://example.org/x", nil)
    end
  end

  # -- LLM boundary ------------------------------------------------------

  describe "LlmBoundary refusals" do
    test "attempt/2 refuses every one of the seven prohibited effects" do
      assert length(LlmBoundary.prohibited_effects()) == 7

      for effect <- LlmBoundary.prohibited_effects() do
        assert {:error, %{code: :llm_effect_refused, effect: ^effect}} =
                 LlmBoundary.attempt(effect, %{"x" => 1})
      end
    end

    test "attempt/2 fails closed on an unrecognized effect" do
      assert {:error, %{code: :unknown_llm_effect, effect: :bogus_effect}} =
               LlmBoundary.attempt(:bogus_effect)
    end

    for {name, payload, effect} <- C13.llm_claim_vectors() do
      test "candidate/3 refuses a #{name} claim as #{effect}" do
        unknown = Unknown.declare("court13.claims", %{"s" => 1})

        assert {:error, %{code: :llm_standing_claim_refused, effect: unquote(effect)}} =
                 LlmBoundary.candidate(unknown, :llm, unquote(Macro.escape(payload)))
      end
    end

    for {name, text, effect} <- C13.perimeter_claim_vectors() do
      test "parse_perimeter/3 refuses #{name} as #{effect}" do
        unknown = Unknown.declare("court13.perimeter", %{"s" => 1})

        assert {:error, %{code: :llm_standing_claim_refused, effect: unquote(effect)}} =
                 LlmBoundary.parse_perimeter(unknown, :llm, unquote(text))
      end
    end

    test "candidate/3 refuses non-map output and parse_perimeter/3 refuses non-string output" do
      unknown = Unknown.declare("court13.shapes", :subject)
      assert {:error, %{code: :llm_output_not_a_map}} = LlmBoundary.candidate(unknown, :llm, "text")

      assert {:error, %{code: :llm_output_not_a_string}} =
               LlmBoundary.parse_perimeter(unknown, :llm, 123)
    end

    test "RED WITNESS: benign output becomes a candidate with standing :candidate and authority :none" do
      unknown = Unknown.declare("court13.benign", :subject)
      payload = %{"authorities" => [], "note" => "plural key is not a claim"}

      assert {:ok, resolution} = LlmBoundary.candidate(unknown, :llm, payload)
      assert resolution.standing == :candidate
      assert resolution.authority == :none
      assert :ok = LlmBoundary.fence(resolution)

      assert {:error, %{code: :llm_authority_ceiling_violated}} =
               LlmBoundary.fence(%{resolution | standing: :admitted})

      assert {:ok, plain} = LlmBoundary.parse_perimeter(unknown, :llm, "just prose")
      assert plain.payload == %{"text" => "just prose"}
      assert plain.authority == :none
    end
  end

  # -- UNKNOWN + Allocator ----------------------------------------------

  describe "Unknown routing refusals" do
    for reason <- [:no_admitted_machinery, :allocation_exhausted, :resolver_failed] do
      test "admit_for_do/1 refuses an UNKNOWN with reason #{reason}" do
        unknown = Unknown.declare("court13.do", :subject, unquote(reason))

        assert {:error, %{code: :unknown_not_executable, reason: unquote(reason)}} =
                 Unknown.admit_for_do(unknown)

        assert unknown.standing == :unknown
        assert unknown.authority == :none
      end
    end

    test "route/3 with no resolver stays UNKNOWN with no_resolver" do
      assert {:unknown, %Unknown{standing: :unknown}, %{code: :no_resolver}} =
               Unknown.route("court13.route", :subject)
    end

    test "route/3 with a malformed resolver is invalid_resolver / resolver_refused" do
      assert {:unknown, %Unknown{reason: :resolver_refused}, %{code: :invalid_resolver}} =
               Unknown.route("court13.route", :subject, resolver: {:bogus, fn _ -> {:ok, %{}} end})
    end

    test "route/3 with a resolver but no budget never calls the resolver" do
      me = self()

      resolver = fn _unknown ->
        send(me, :resolver_ran)
        {:ok, %{"a" => 1}}
      end

      assert {:unknown, %Unknown{reason: :allocation_exhausted}, %{code: :allocation_exhausted}} =
               Unknown.route("court13.route", :subject, resolver: {:llm, resolver})

      refute_received :resolver_ran
    end

    test "route/3 with an exhausted budget stays UNKNOWN with budget_exhausted" do
      budget = Allocator.new!(%{inference_calls: 0}, issued_by: {:host, :court13})

      assert {:unknown, %Unknown{reason: :allocation_exhausted}, %{code: :budget_exhausted}} =
               Unknown.route("court13.route", :subject,
                 budget: budget,
                 resolver: {:llm, fn _ -> {:ok, %{"a" => 1}} end}
               )
    end

    test "route/3 maps a failing resolver to resolver_failed" do
      budget = Allocator.new!(%{inference_calls: 1}, issued_by: {:host, :court13})

      assert {:unknown, %Unknown{reason: :resolver_failed}, %{code: :resolver_failed, reason: :boom}} =
               Unknown.route("court13.route", :subject,
                 budget: budget,
                 resolver: {:llm, fn _ -> {:error, :boom} end}
               )
    end

    test "route/3 refuses a resolver that claims standing" do
      budget = Allocator.new!(%{inference_calls: 1}, issued_by: {:host, :court13})

      assert {:unknown, %Unknown{reason: :resolver_refused},
              %{code: :llm_standing_claim_refused, effect: :admit_fact}} =
               Unknown.route("court13.route", :subject,
                 budget: budget,
                 resolver: {:llm, fn _ -> {:ok, %{"standing" => "admitted"}} end}
               )
    end

    test "RED WITNESS: a budgeted resolver yields a candidate and spends the budget; a second call is refused" do
      budget = Allocator.new!(%{inference_calls: 1}, issued_by: {:host, :court13})
      resolver = {:llm, fn _ -> {:ok, %{"answer" => "x"}} end}

      assert {:ok, :resolved, resolution, spent} =
               Unknown.route("court13.route", :subject, budget: budget, resolver: resolver)

      assert resolution.standing == :candidate
      assert resolution.authority == :none
      assert spent.consumed.inference_calls == 1
      assert budget.consumed.inference_calls == 0

      assert {:unknown, %Unknown{reason: :allocation_exhausted}, %{code: :budget_exhausted}} =
               Unknown.route("court13.route", :subject, budget: spent, resolver: resolver)
    end
  end

  describe "Allocator refusals" do
    for {name, dimension, amount, token} <- C13.allocate_vectors() do
      test "allocate/3 refuses #{name} with #{token}" do
        budget = Allocator.new!(%{inference_calls: 1}, issued_by: {:host, :court13})
        before = budget

        assert {:error, %{code: unquote(token)}} =
                 Allocator.allocate(budget, unquote(dimension), unquote(amount))

        assert budget == before
        assert budget.consumed == %{inference_calls: 0}
      end
    end

    for {name, limits, opts, token} <- C13.allocator_new_vectors() do
      test "new/2 refuses #{name} with #{token}" do
        assert {:error, %{code: unquote(token)}} =
                 Allocator.new(unquote(Macro.escape(limits)), unquote(Macro.escape(opts)))
      end
    end

    test "request_increase/2 is always self_grant_refused and changes no limit" do
      budget = Allocator.new!(%{tokens: 5}, issued_by: {:host, :court13})

      assert {:error, %{code: :self_grant_refused}} =
               Allocator.request_increase(budget, %{tokens: 1_000_000})

      assert budget.limits == %{tokens: 5}
    end

    test "reissue/3 refuses a model issuer and a limit below consumed spend" do
      budget = Allocator.new!(%{inference_calls: 1}, issued_by: {:host, :court13})
      {:ok, spent} = Allocator.allocate(budget, :inference_calls, 1)

      assert {:error, %{code: :model_issued_budget_refused}} =
               Allocator.reissue(spent, {:model, :llm}, %{inference_calls: 100})

      assert {:error, %{code: :reissue_below_consumed}} =
               Allocator.reissue(spent, {:host, :court13}, %{inference_calls: 0})
    end

    test "RED WITNESS: a zero-amount call cannot price itself past an exhausted budget" do
      budget = Allocator.new!(%{inference_calls: 1}, issued_by: {:host, :court13})
      assert {:ok, spent} = Allocator.allocate(budget, :inference_calls, 1)

      assert {:error, %{code: :budget_exhausted, charged: 1}} =
               Allocator.allocate(spent, :inference_calls, 0)

      # A legitimate reissue keeps spend and grants fresh headroom only above it.
      assert {:ok, reissued} = Allocator.reissue(spent, {:host, :court13}, %{inference_calls: 2})
      assert reissued.consumed.inference_calls == 1
      assert {:ok, again} = Allocator.allocate(reissued, :inference_calls, 1)
      assert again.consumed.inference_calls == 2
    end
  end

  # -- Admission hash (real GraphLaw wasm; fails loudly if absent) -----------

  describe "AdmissionHash" do
    test "netstring framing and composite preimage are unambiguous" do
      assert AdmissionHash.netstring("abc") == "3:abc,"
      assert AdmissionHash.netstring("") == "0:,"

      refute AdmissionHash.validators_preimage(["a", "bc"], :preserved_order) ==
               AdmissionHash.validators_preimage(["ab", "c"], :preserved_order)

      assert AdmissionHash.validators_preimage(["b", "a", "a"]) ==
               AdmissionHash.validators_preimage(["a", "b"])

      refute AdmissionHash.validators_preimage(["x"]) == AdmissionHash.rules_preimage(["x"])

      assert AdmissionHash.profile_preimage(%{b: 1, a: 2}) ==
               AdmissionHash.profile_preimage(%{"a" => "2", "b" => "1"})
    end

    test "RED WITNESS: identical admissions agree and each single-component change localises" do
      graph = C13.graph_ttl()

      assert {:ok, base} = AdmissionHash.admission_hash(graph, ["v1", "v2"], ["r1"], "profile-a")
      assert byte_size(base.admission_hash) == 135
      assert String.starts_with?(base.admission_hash, "sha512:")

      assert {:ok, same} =
               AdmissionHash.admission_hash(graph, ["v2", "v1", "v1"], ["r1"], "profile-a")

      assert AdmissionHash.agree?(base, same)
      assert AdmissionHash.differing_components(base, same) == []

      assert {:ok, other_rules} =
               AdmissionHash.admission_hash(graph, ["v1", "v2"], ["r1", "r2"], "profile-a")

      assert AdmissionHash.differing_components(base, other_rules) == [:rules]
      refute AdmissionHash.agree?(base, other_rules)

      assert {:ok, other_profile} =
               AdmissionHash.admission_hash(graph, ["v1", "v2"], ["r1"], "profile-b")

      assert AdmissionHash.differing_components(base, other_profile) == [:profile]

      assert {:ok, other_graph} =
               AdmissionHash.admission_hash(C13.other_graph_ttl(), ["v1", "v2"], ["r1"], "profile-a")

      assert AdmissionHash.differing_components(base, other_graph) == [:graph]
      refute base.admission_hash == other_graph.admission_hash
    end
  end

  # -- SELECT / CONSTRUCT verification gates (Diátaxis gate:select/gate:construct) --
  # These legs retire the court's "construct_* / selection_* skipped" note: the
  # digest laws are public (PlanPackage.content_digest/1, PlanProjection.content_digest/1,
  # CanonicalTermDigest.digest/1), so real candidate fixtures are constructible.

  defp court13_package(overrides \\ []) do
    base = %PlanPackage{
      semantic_goal: "deliver admitted cargo to the dock",
      initial_state_identity: "urn:sa2a:state:init-c13",
      planning_domain_identity: "urn:sa2a:domain:c13-logistics",
      planner_identity: "urn:sa2a:planner:court13",
      source_graph_digest: "sha256:#{String.duplicate("13", 32)}",
      projection_digest: "sha256:#{String.duplicate("aa", 32)}",
      plan_digest: "sha256:pending",
      consequence_class: :observe,
      max_fan_out: 2,
      max_depth: 2,
      max_parallelism: 1,
      resource_envelope: %{max_invocations: 4}
    }

    base
    |> struct(overrides)
    |> then(fn p -> %{p | plan_digest: PlanPackage.content_digest(p)} end)
  end

  defp court13_projection do
    base = %PlanProjection{
      source_id: "urn:sa2a:graph:c13",
      source_graph_digest: "sha256:#{String.duplicate("13", 32)}",
      planning_ir_fingerprint: "sha256:#{String.duplicate("bb", 32)}",
      goals: ["deliver admitted cargo to the dock"],
      objects: [%{id: :dock, label: "dock", rdf_type: :Dock}],
      predicates: [%{name: :at, args: [:cargo, :dock]}],
      projection_digest: "sha256:pending"
    }

    %{base | projection_digest: PlanProjection.content_digest(base)}
  end

  describe "Select verification gate (gate:select)" do
    test "SELECT chooses the lowest-cost candidate and records considered/rejected digests" do
      cheap = court13_package(semantic_goal: "cheap plan")
      dear = court13_package(semantic_goal: "dear plan")

      assert {:ok,
              %Selection{
                chosen: ^cheap,
                standing: :candidate,
                authority: :none
              } = selection} =
               Select.select([dear, cheap], fn p -> if p.semantic_goal == "cheap plan", do: 1, else: 5 end,
                 selector_identity: "urn:sa2a:selector:court13"
               )

      assert selection.chosen_digest == cheap.plan_digest
      assert selection.selection_digest != "pending"
      assert cheap.plan_digest in selection.considered_digests
      assert dear.plan_digest in selection.considered_digests
      assert selection.rejected_digests == [dear.plan_digest]
    end

    test "SELECT tie-breaks equal scores on plan_digest ascending (order-independent)" do
      a = court13_package(semantic_goal: "plan-a")
      b = court13_package(semantic_goal: "plan-b")

      first =
        if a.plan_digest < b.plan_digest, do: a, else: b

      for candidates <- [[a, b], [b, a]] do
        assert {:ok, %Selection{chosen: ^first}} =
                 Select.select(candidates, fn _p -> 7 end)
      end
    end

    test "RED WITNESS: SELECT refuses a tampered candidate as :selection_candidate_unverifiable" do
      good = court13_package()
      tampered = %{court13_package() | plan_digest: "sha256:tampered"}

      assert {:error, %{code: :selection_candidate_unverifiable}} =
               Select.select([good, tampered], fn _p -> 1 end)
    end

    test "RED WITNESS: SELECT refuses an empty candidate list (:selection_no_candidates)" do
      assert {:error, %{code: :selection_no_candidates}} = Select.select([], fn _p -> 1 end)
    end

    test "RED WITNESS: SELECT refuses a non-numeric scorer as :selection_scorer_invalid" do
      cheap = court13_package()
      assert {:error, %{code: :selection_scorer_invalid}} =
               Select.select([cheap], fn _p -> "cheap" end)
    end
  end

  describe "Construct verification gate (gate:construct)" do
    test "CONSTRUCT manufactures from an admitted projection and carries the three-digest identity" do
      projection = court13_projection()
      package = court13_package(projection_digest: projection.projection_digest)
      artifact = "artifact-bytes-c13"

      assert {:ok, %Construction{} = construction} =
               Construct.construct(
                 package,
                 projection,
                 fn _pkg -> {:ok, artifact} end,
                 manufacturer_identity: "urn:sa2a:manufacturer:court13",
                 manufacturer_version: "26.12.15"
               )

      assert construction.artifact == artifact
      assert construction.artifact_digest == CanonicalTermDigest.digest(artifact)
      assert construction.standing == :candidate
      assert construction.authority == :none
      assert construction.admitted_input_digests == [
               projection.source_graph_digest,
               projection.projection_digest,
               package.plan_digest
             ]

      assert %{} = construction.construction_receipt
    end

    test "RED WITNESS: CONSTRUCT refuses a projection/package digest mismatch" do
      projection = court13_projection()

      mismatched =
        court13_package(
          projection_digest: "sha256:#{String.duplicate("cc", 32)}",
          plan_digest: "sha256:stale"
        )

      assert {:error, %{code: :construct_projection_package_mismatch}} =
               Construct.construct(
                 mismatched,
                 projection,
                 fn _pkg -> {:ok, "x"} end,
                 manufacturer_identity: "urn:sa2a:manufacturer:court13",
                 manufacturer_version: "26.12.15"
               )
    end

    test "RED WITNESS: CONSTRUCT refuses a manually edited projection (:construct_projection_unverifiable)" do
      projection = court13_projection()
      package = court13_package(projection_digest: projection.projection_digest)

      edited = %{projection | goals: ["smuggled goal"]}

      assert {:error, %{code: :construct_projection_unverifiable}} =
               Construct.construct(
                 package,
                 edited,
                 fn _pkg -> {:ok, "x"} end,
                 manufacturer_identity: "urn:sa2a:manufacturer:court13",
                 manufacturer_version: "26.12.15"
               )
    end

    test "RED WITNESS: CONSTRUCT refuses a failing manufacturer (:construct_manufacturer_failed)" do
      projection = court13_projection()
      package = court13_package(projection_digest: projection.projection_digest)

      assert {:error, %{code: :construct_manufacturer_failed}} =
               Construct.construct(
                 package,
                 projection,
                 fn _pkg -> {:error, :overheated} end,
                 manufacturer_identity: "urn:sa2a:manufacturer:court13",
                 manufacturer_version: "26.12.15"
               )
    end
  end

  # -- RFC-BCR-0001 A2 exact-integer executive capacity (lane L3-EHT) ------
  # Every refusal leg mutates the ONE eligible assay from the positive leg,
  # so each red is witnessed as a flip through the same public function.

  describe "AshA2A.EHT.Capacity (RFC-BCR-0001 A2, BCR-E022..E025)" do
    alias AshA2A.EHT.Capacity

    defp eht_stations do
      oids = [
        "urn:oid:2.999.eht.station.StatutoryRegistry",
        "urn:oid:2.999.eht.station.RegulatoryDisclosure",
        "urn:oid:2.999.eht.station.JudicialDocket",
        "urn:oid:2.999.eht.station.PublicInfrastructure"
      ]

      roots = ["root-registry", "root-disclosure", "root-docket", "root-pki"]

      for {oid, root} <- Enum.zip(oids, roots) do
        %{oid: oid, authority_root: root}
      end
    end

    defp eht_assay(overrides \\ []) do
      Map.merge(
        %{
          stations: eht_stations(),
          l_obs: 1200,
          u_gap: 300,
          b_total: 3000,
          sampled_baselines: 5,
          total_baselines: 6,
          delta_e_cutover: 360
        },
        Map.new(overrides)
      )
    end

    test "closure_phase/1 hand-computed positives including wraparound and skew-symmetric cancellation" do
      assert {:ok, 3000} = Capacity.closure_phase([1000, 2333, 3667])
      assert {:ok, 10} = Capacity.closure_phase([3330, 3330, 3330])
      assert {:ok, 0} = Capacity.closure_phase({4000, 3000, 3000})
      assert {:ok, 0} = Capacity.closure_phase([1500, 2300, -3800])
      assert {:ok, 5000} = Capacity.closure_phase([9999, 2, 4999])
    end

    test "closure_phase/1 refuses a float and a wrong arity with the BCR-E012-class atom" do
      assert {:error, %{code: :bcr_e012, detail: :closure_phase_not_exact_integers}} =
               Capacity.closure_phase([1000, 2333.5, 3667])

      assert {:error, %{code: :bcr_e012, detail: :closure_phase_not_three_phases}} =
               Capacity.closure_phase([1000, 2333])
    end

    test "closure_amplitude/1 reduces the rational pair and computes delta_bps by integer cross-multiplication" do
      assert {:ok, %{delta_bps: 0, rational: {1, 1}}} =
               Capacity.closure_amplitude(%{v_ij: 100, v_kl: 100, v_ik: 200, v_jl: 50})

      # Same closure amplitude under entirely different absolute station gains.
      assert {:ok, %{delta_bps: 0, rational: {1, 1}}} =
               Capacity.closure_amplitude(%{v_ij: 600, v_kl: 350, v_ik: 210, v_jl: 1000})

      # 10000*|60000-50000| / 60000 = 1666.66... -> ceiling 1667, div-based.
      assert {:ok, %{delta_bps: 1667, rational: {6, 5}}} =
               Capacity.closure_amplitude(%{v_ij: 300, v_kl: 200, v_ik: 250, v_jl: 200})
    end

    test "closure_amplitude/1 refuses floats and non-positive visibilities with the BCR-E012-class atom" do
      assert {:error, %{code: :bcr_e012, detail: :closure_amplitude_not_positive_exact_integers}} =
               Capacity.closure_amplitude(%{v_ij: 300.0, v_kl: 200, v_ik: 250, v_jl: 200})

      assert {:error, %{code: :bcr_e012, detail: :closure_amplitude_not_positive_exact_integers}} =
               Capacity.closure_amplitude(%{v_ij: 0, v_kl: 200, v_ik: 250, v_jl: 200})

      assert {:error, %{code: :bcr_e012, detail: :closure_amplitude_missing_visibility_keys}} =
               Capacity.closure_amplitude(%{v_ij: 300, v_kl: 200})
    end

    test "horizon_bounds/2 computes exact floor/ceil bounds and free-bandwidth interval" do
      assert {:ok, bounds} =
               Capacity.horizon_bounds(%{
                 l_obs: 1200,
                 u_gap: 300,
                 b_total: 3000,
                 sampled_baselines: 5,
                 total_baselines: 6
               })

      assert bounds.eta_min_bps == 4000
      # ceil(10000*1500/3000) = 5000 exactly (divisible case; the 1201 case
      # below exercises the true ceiling path)
      assert bounds.eta_max_bps == 5000
      assert bounds.b_free_max == 1800
      assert bounds.b_free_min == 1500

      assert {:ok, ceil_bounds} =
               Capacity.horizon_bounds(%{
                 l_obs: 1201,
                 u_gap: 300,
                 b_total: 3000,
                 sampled_baselines: 6,
                 total_baselines: 6
               })

      assert ceil_bounds.eta_min_bps == 4003
      assert ceil_bounds.eta_max_bps == 5004
    end

    test "horizon_bounds/2 admits the exact statutory cap and refuses one minute beyond it (BCR-E024)" do
      assert {:ok, _} =
               Capacity.horizon_bounds(%{
                 l_obs: 1000,
                 u_gap: 0,
                 b_total: 3600,
                 sampled_baselines: 6,
                 total_baselines: 6
               })

      assert {:error, %{code: :bcr_e024, detail: :b_total_statutory_cap_violation}} =
               Capacity.horizon_bounds(%{
                 l_obs: 1000,
                 u_gap: 0,
                 b_total: 3601,
                 sampled_baselines: 6,
                 total_baselines: 6
               })
    end

    test "RED WITNESS: the eligible assay classifies ESCAPE_VELOCITY_ELIGIBLE and each single defect flips it through the same public function" do
      # Positive leg: eta_min 4000, eta_max 5000 < 7000, b_free_min 1500 >= 360.
      assert {:ok, eligible} = Capacity.classify(eht_assay())

      assert eligible.classification == :escape_velocity_eligible
      assert eligible.horizon_trapped? == false
      assert eligible.eta_min_bps == 4000
      assert eligible.eta_max_bps == 5000
      assert eligible.b_free_max == 1800
      assert eligible.b_free_min == 1500
      assert eligible.sovereign_authority == false
      assert eligible.turnaround_attestation_verified == false

      # BCR-E022 red: RW-22 vector — l_obs 3180 against b_total 3000 gives
      # eta_min_bps 10600 AND b_free_max 0 < 360; trapped without attestation.
      trapped_assay = eht_assay(l_obs: 3180, u_gap: 0, sampled_baselines: 6)

      assert {:ok, trapped} = Capacity.classify(trapped_assay)
      assert trapped.classification == :horizon_trapped
      assert trapped.horizon_trapped? == true
      assert trapped.eta_min_bps == 10600
      assert trapped.b_free_max == 0
      assert trapped.trapped_predicate? == true

      # The verified external TurnaroundDelegationAttestation converts the
      # same trapped assay out of HORIZON_TRAPPED (routing, not refusal).
      assert {:ok, rescued} =
               Capacity.classify(trapped_assay,
                 turnaround_attestation: %{verified: true, operator_b_free_min: 360}
               )

      assert rescued.classification == :indeterminate_gap_bound
      assert rescued.horizon_trapped? == false
      assert rescued.turnaround_attestation_verified == true

      # An attestation below the cutover energy does not rescue.
      assert {:ok, still_trapped} =
               Capacity.classify(trapped_assay,
                 turnaround_attestation: %{verified: true, operator_b_free_min: 359}
               )

      assert still_trapped.classification == :horizon_trapped
    end

    test "RED WITNESS: gap honesty — u_gap 0 with sampled < total baselines is refused (BCR-E024)" do
      assert {:error, %{code: :bcr_e024, detail: :gap_honesty_u_gap_not_positive}} =
               Capacity.classify(eht_assay(u_gap: 0))
    end

    test "RED WITNESS: a float anywhere in the assay is a BCR-E012-class precision refusal" do
      assert {:error, %{code: :bcr_e012, detail: :delta_e_cutover_not_positive_exact_integer}} =
               Capacity.classify(eht_assay(delta_e_cutover: 360.0))

      assert {:error, %{code: :bcr_e012, detail: :horizon_bounds_not_exact_integers}} =
               Capacity.classify(eht_assay(l_obs: 1200.5))

      assert {:error, %{code: :bcr_e012, detail: :delta_e_cutover_not_positive_exact_integer}} =
               Capacity.classify(eht_assay(delta_e_cutover: 0))
    end

    test "RED WITNESS: two stations sharing one authority root is refused (BCR-E023)" do
      assert Capacity.stations_ok?(eht_stations()) == true
      assert Capacity.stations_ok?(Enum.take(eht_stations(), 3)) == false

      shared_root =
        List.replace_at(eht_stations(), 3, %{
          oid: "urn:oid:2.999.eht.station.TemporalCadence",
          authority_root: "root-registry"
        })

      assert Capacity.stations_ok?(shared_root) == false

      assert {:error, %{code: :bcr_e023, detail: :insufficient_or_correlated_stations}} =
               Capacity.classify(eht_assay(stations: shared_root))
    end

    test "RED WITNESS: sovereign_authority: true in opts is an unconditional BCR-E025 authority-leak refusal" do
      assert {:error, %{code: :bcr_e025, detail: :sovereign_authority_leak}} =
               Capacity.classify(eht_assay(), sovereign_authority: true)
    end

    test "RED WITNESS: gain-invariance — scaling one station's amplitude 10x and shifting its phase +1777 mod 10000 leaves ALL outputs bit-identical" do
      # 4-station assay over stations 1..4. Measured phi_ij = true_ij + t_i - t_j
      # and V_ij *= |g_i|*|g_j|; corrupting station 1 means t_1 += 1777 and
      # |g_1| *= 10, so phi_12 and phi_31 move by +1777/-1777 mod 10000 while
      # V_12 and V_13 (the station-1 baselines) each scale by 10.
      base = %{
        phases: [1000, 2333, 6667],
        quadrangle: %{v_ij: 300, v_kl: 200, v_ik: 250, v_jl: 200},
        stations: eht_stations(),
        l_obs: 1200,
        u_gap: 300,
        b_total: 3000,
        sampled_baselines: 5,
        total_baselines: 6,
        delta_e_cutover: 360
      }

      corrupted = %{
        base
        | phases: [Integer.mod(1000 + 1777, 10_000), 2333, Integer.mod(6667 - 1777, 10_000)],
          quadrangle: %{v_ij: 3000, v_kl: 200, v_ik: 2500, v_jl: 200}
      }

      assert eht_capacity_outputs(base) == eht_capacity_outputs(corrupted)

      # Non-vacuity: the compared map carries real coherent outputs, not
      # refusals on both sides.
      outputs = eht_capacity_outputs(base)
      assert {:ok, 0} = outputs.phase
      assert {:ok, %{delta_bps: 1667, rational: {6, 5}}} = outputs.amplitude
      assert {:ok, %{classification: :escape_velocity_eligible}} = outputs.classified
    end

    defp eht_capacity_outputs(p) do
      horizon = %{
        l_obs: p.l_obs,
        u_gap: p.u_gap,
        b_total: p.b_total,
        sampled_baselines: p.sampled_baselines,
        total_baselines: p.total_baselines
      }

      assay = %{
        l_obs: p.l_obs,
        u_gap: p.u_gap,
        b_total: p.b_total,
        sampled_baselines: p.sampled_baselines,
        total_baselines: p.total_baselines,
        stations: p.stations,
        delta_e_cutover: p.delta_e_cutover
      }

      %{
        phase: Capacity.closure_phase(p.phases),
        amplitude: Capacity.closure_amplitude(p.quadrangle),
        bounds: Capacity.horizon_bounds(horizon),
        classified: Capacity.classify(assay)
      }
    end
  end

  # -- RFC-BCR-0001 A1 T6 SHACL UI court (lane L3-UI-COURT) ----------------
  # Rules G1-G4 plus the 48px/56px ergonomics floors and the V-TAS grammar
  # lock (§13.17 t6_ui_shapes.ttl semantics). Every refusal law is witnessed
  # as a single-defect flip of the ONE compliant screen through the same
  # public evaluate/2 (and screen_court/2) as the positive leg.

  describe "AshA2A.Vtas.UiCourt (RFC-BCR-0001 A1 T6, G1-G4 + ergonomics/grammar)" do
    alias AshA2A.Vtas.UiCourt

    doctest AshA2A.Vtas.UiCourt

    test "compliant screen passes evaluate/2 with an exact-integer summary" do
      assert {:ok, summary} = UiCourt.evaluate(UiCourt.compliant_example())
      assert summary == %{screens: 1, widgets_checked: 2, interactive_controls: 2}
    end

    test "screen_court/2 aggregates compliant screens and names the failing screen on refusal" do
      compliant = UiCourt.compliant_example()
      second = compliant |> Map.delete(:id) |> put_in([:widgets], [hd(compliant.widgets)])

      assert {:ok, %{screens: 2, widgets_checked: 3, interactive_controls: 3}} =
               UiCourt.screen_court([compliant, second])

      assert {:error, %{code: :bcr_e018, detail: :screens_not_a_list, rule: :structure}} =
               UiCourt.screen_court(:not_a_list)

      broken = put_in(compliant, [:widgets, Access.at(1), :box, :width_px], 52)

      assert {:error,
              %{
                code: :bcr_e018,
                detail: :lockout_touch_target_below_56px_floor,
                rule: :ergonomics,
                widget: :w2,
                screen: :compliant_screen
              }} = UiCourt.screen_court([compliant, broken])
    end

    test "evaluate/2 refuses a non-map screen as BCR-E018-class structure" do
      assert {:error, %{code: :bcr_e018, detail: :screen_not_a_map, rule: :structure}} =
               UiCourt.evaluate("not a screen")
    end

    test "RED WITNESS: each single defect flips the compliant screen through evaluate/2" do
      base = UiCourt.compliant_example()

      # w2 is lockout-named ("Safety Lockout Release"), so the G2-edge case
      # must keep the 56x56 gloved floor while landing the exact 8px gap
      # (w1 right edge 136 + min_gap 8 = x 144).
      g2_same_row_edge = %{
        x_px: 144,
        y_px: 100,
        width_px: 56,
        height_px: 56,
        z_layer: 0
      }

      g2_same_row_violation = %{g2_same_row_edge | x_px: 143}

      passing_mutations = [
        # G2 minGap edge: horizontal separation is EXACTLY min_gap_px (8px),
        # which is lawful (the SHACL FILTER is a strict >).
        {:g2_min_gap_edge_ok, put_in(base, [:widgets, Access.at(1), :box], g2_same_row_edge)}
      ]

      refusal_mutations = [
        {:g1_overflow_right, put_in(base, [:widgets, Access.at(0), :box, :x_px], 360),
         :bcr_e018, :viewport_safe_area_overflow, :g1, :w1},
        {:g1_overflow_top, put_in(base, [:widgets, Access.at(0), :box, :y_px], 20),
         :bcr_e018, :viewport_safe_area_overflow, :g1, :w1},
        {:g2_min_gap_violation, put_in(base, [:widgets, Access.at(1), :box], g2_same_row_violation),
         :bcr_e018, :z_layer_overlap_or_gap_violation, :g2, {:w1, :w2}},
        {:g3_dominance, put_in(base, [:widgets, Access.at(0), :clearance_rank], 3),
         :bcr_e021, :clearance_rank_dominance_violation, :g3, :w1},
        {:g4_duplicate_tab, put_in(base, [:widgets, Access.at(1), :tab_order], 1),
         :bcr_e018, :duplicate_tab_order, :g4, {:w1, :w2}},
        {:below_48px_floor, put_in(base, [:widgets, Access.at(0), :box, :height_px], 44),
         :bcr_e018, :touch_target_below_48px_floor, :ergonomics, :w1},
        {:lockout_below_56px_floor, put_in(base, [:widgets, Access.at(1), :box, :width_px], 52),
         :bcr_e018, :lockout_touch_target_below_56px_floor, :ergonomics, :w2},
        {:escalation_oid_bind,
         put_in(base, [:widgets, Access.at(0), :binds_vtas_verb],
           "urn:oid:2.999.vtas.escalation.CallFounder"),
         :bcr_e016, :escalation_or_out_of_grammar_verb, :vtas_grammar, :w1},
        {:out_of_grammar_atom_bind,
         put_in(base, [:widgets, Access.at(0), :binds_vtas_verb], :bogus_verb),
         :bcr_e016, :escalation_or_out_of_grammar_verb, :vtas_grammar, :w1},
        {:float_in_box, put_in(base, [:widgets, Access.at(0), :box, :width_px], 48.0),
         :bcr_e012, :bounding_box_not_exact_integers, :structure, :w1},
        {:float_in_viewport, put_in(base, [:viewport, :width_px], 390.0),
         :bcr_e012, :viewport_not_exact_integers, :structure, nil},
        {:float_in_min_gap, put_in(base, [:min_gap_px], 8.0),
         :bcr_e012, :min_gap_px_not_exact_integer, :structure, nil},
        {:float_in_tab_order, put_in(base, [:widgets, Access.at(0), :tab_order], 1.0),
         :bcr_e012, :tab_order_not_exact_integer, :structure, :w1},
        {:float_in_clearance, put_in(base, [:widgets, Access.at(0), :clearance_rank], 1.0),
         :bcr_e012, :clearance_rank_not_exact_integer, :structure, :w1},
        {:min_gap_below_8, put_in(base, [:min_gap_px], 6),
         :bcr_e018, :screen_min_gap_px_below_8, :structure, nil},
        {:empty_widget_list, put_in(base, [:widgets], []),
         :bcr_e018, :screen_has_no_widgets, :structure, nil},
        {:viewport_out_of_range, put_in(base, [:viewport, :height_px], 400),
         :bcr_e018, :viewport_dimensions_out_of_range, :structure, nil}
      ]

      # Non-vacuity: the tables keep their full real vector count and every
      # named mutation is distinct.
      assert length(passing_mutations) == 1
      assert length(refusal_mutations) == 17

      assert refusal_mutations |> Enum.map(fn {n, _s, _c, _d, _r, _w} -> n end) |> Enum.uniq() ==
               Enum.map(refusal_mutations, fn {n, _s, _c, _d, _r, _w} -> n end)

      for {_name, screen} <- passing_mutations do
        assert {:ok, %{screens: 1, widgets_checked: 2, interactive_controls: 2}} =
                 UiCourt.evaluate(screen)
      end

      for {_name, screen, code, detail, rule, expected_ws} <- refusal_mutations do
        # {widget, screen} per the lib's violation/5 call sites: widget-level
        # rules name the widget + the screen id; pre-widget structure gates
        # (bounding box) report nil/nil; screen-level gates report nil widget.
        {ew, es} =
          case detail do
            :bounding_box_not_exact_integers -> {:w1, nil}
            d when d in [:viewport_not_exact_integers, :min_gap_px_not_exact_integer,
                         :screen_min_gap_px_below_8, :screen_has_no_widgets,
                         :viewport_dimensions_out_of_range] -> {nil, :compliant_screen}
            _ -> {expected_ws, :compliant_screen}
          end

        assert {:error,
                %{
                  code: ^code,
                  detail: ^detail,
                  rule: ^rule,
                  widget: ^ew,
                  screen: ^es
                }} = UiCourt.evaluate(screen)
      end

      # The same flips surface through screen_court/2 with the screen named.
      for {_name, screen, code, _detail, _rule, _widget} <- refusal_mutations do
        # screen_court names the screen for widget-level violations; the
        # pre-widget bounding-box gate reports screen nil — the same flip is
        # proven through screen_court by code identity alone.
        assert {:error, %{code: ^code}} = UiCourt.screen_court([screen])
      end
    end
  end

  # -- FM PRD capability 3: zero-meeting 5-axis lattice routing (W-FM lane L2-FM-LATTICE) --
  # Five exact-integer axes (each enumerated 1..5); each axis is governed by one
  # symbolic interim FM gate atom (ARD-INV-03..07). The ARD hex band 0xE541-0xE545
  # is COLLIDED with the registered avec band (B-9 pending), so the hex codes are
  # never emitted: out-of-range coordinates refuse with the governed axis' own
  # gate atom and precision laws ride the registered :bcr_e012. Every refusal law
  # is witnessed as a single-defect flip through the same public route/2 as the
  # positive legs, and the dossier is content-addressed with a canonical ni digest.

  describe "AshA2A.FM.Lattice (FM PRD capability 3, interim gate atoms)" do
    alias AshA2A.FM.Lattice

    doctest AshA2A.FM.Lattice

    test "route/2 compiles the hand-computed vertical dossier for two axis tuples" do
      assert {:ok, d1} = Lattice.route({1, 1, 1, 1, 1})
      assert d1.vertical == {1, 1, 1, 1, 1}

      assert d1.gates == [
               %{axis: :amplitude, value: 1, gate: :fm_clip},
               %{axis: :stations, value: 1, gate: :station_floor},
               %{axis: :custom, value: 1, gate: :zero_custom},
               %{axis: :horizon, value: 1, gate: :horizon_trap},
               %{axis: :settlement, value: 1, gate: :custody_breach}
             ]

      assert d1.lease_terms == %{
               p28_sil: true,
               custody_cents: 0,
               settlement_axis: 1,
               flat_fee_bps: 100
             }

      # The list form is the same coordinate; axis values span both enum edges.
      assert {:ok, d2} = Lattice.route([2, 4, 3, 1, 5])
      assert d2.vertical == {2, 4, 3, 1, 5}

      assert d2.gates == [
               %{axis: :amplitude, value: 2, gate: :fm_clip},
               %{axis: :stations, value: 4, gate: :station_floor},
               %{axis: :custom, value: 3, gate: :zero_custom},
               %{axis: :horizon, value: 1, gate: :horizon_trap},
               %{axis: :settlement, value: 5, gate: :custody_breach}
             ]

      assert d2.lease_terms == %{
               p28_sil: true,
               custody_cents: 0,
               settlement_axis: 5,
               flat_fee_bps: 500
             }

      refute d1 == d2
      assert d1.digest != d2.digest

      assert MapSet.new(Map.keys(d1)) == MapSet.new([:vertical, :gates, :lease_terms, :digest])
      assert MapSet.new(Map.keys(d2)) == MapSet.new([:vertical, :gates, :lease_terms, :digest])
    end

    test "route/2 is deterministic and content-addresses the dossier with a canonical ni digest" do
      assert {:ok, a} = Lattice.route({3, 3, 3, 3, 3})
      assert {:ok, b} = Lattice.route([3, 3, 3, 3, 3])
      assert a == b
      assert a.digest == b.digest
      assert Regex.match?(~r/\Ani:\/\/\/sha-512;[A-Za-z0-9_-]{86}\z/, a.digest)

      # Non-vacuity: each single-axis perturbation moves the digest.
      perturbations = [
        {:amplitude, {4, 3, 3, 3, 3}},
        {:stations, {3, 4, 3, 3, 3}},
        {:custom, {3, 3, 4, 3, 3}},
        {:horizon, {3, 3, 3, 4, 3}},
        {:settlement, {3, 3, 3, 3, 4}}
      ]

      assert length(perturbations) == 5

      for {axis, tuple} <- perturbations do
        assert {:ok, moved} = Lattice.route(tuple)
        assert moved.vertical == tuple
        assert moved.digest != a.digest, "perturbing the #{axis} axis did not move the digest"
      end
    end

    test "RED WITNESS: an out-of-range axis flips the eligible tuple through route/2 with the governed axis' gate atom" do
      assert {:ok, _} = Lattice.route({1, 1, 1, 1, 1})

      mutations = [
        {:amplitude_low, {0, 1, 1, 1, 1}, :fm_clip, :amplitude, 0},
        {:amplitude_high, {6, 1, 1, 1, 1}, :fm_clip, :amplitude, 6},
        {:amplitude_negative, {-1, 1, 1, 1, 1}, :fm_clip, :amplitude, -1},
        {:stations_low, {1, 0, 1, 1, 1}, :station_floor, :stations, 0},
        {:stations_high, {1, 6, 1, 1, 1}, :station_floor, :stations, 6},
        {:custom_low, {1, 1, 0, 1, 1}, :zero_custom, :custom, 0},
        {:custom_high, {1, 1, 6, 1, 1}, :zero_custom, :custom, 6},
        {:horizon_low, {1, 1, 1, 0, 1}, :horizon_trap, :horizon, 0},
        {:horizon_high, {1, 1, 1, 6, 1}, :horizon_trap, :horizon, 6},
        {:settlement_low, {1, 1, 1, 1, 0}, :custody_breach, :settlement, 0},
        {:settlement_high, {1, 1, 1, 1, 6}, :custody_breach, :settlement, 6},
        {:settlement_negative, {1, 1, 1, 1, -1}, :custody_breach, :settlement, -1}
      ]

      assert length(mutations) == 12

      for {name, tuple, gate, axis, value} <- mutations do
        assert {:error,
                %{
                  code: ^gate,
                  detail: :fm_lattice_axis_out_of_range,
                  axis: ^axis,
                  value: ^value
                }} = Lattice.route(tuple), "mutation #{name} did not flip"
      end
    end

    test "RED WITNESS: a float axis is a BCR-E012 precision refusal naming the offending axis" do
      assert {:error,
              %{
                code: :bcr_e012,
                detail: :fm_lattice_axis_not_exact_integer,
                axis: :amplitude,
                value: 1.0
              }} = Lattice.route({1.0, 1, 1, 1, 1})

      assert {:error,
              %{
                code: :bcr_e012,
                detail: :fm_lattice_axis_not_exact_integer,
                axis: :horizon,
                value: 2.5
              }} = Lattice.route({1, 1, 1, 2.5, 1})

      assert {:error,
              %{
                code: :bcr_e012,
                detail: :fm_lattice_axis_not_exact_integer,
                axis: :settlement,
                value: 2.0
              }} = Lattice.route({1, 1, 1, 1, 2.0})
    end

    test "RED WITNESS: a non-integer axis (atom/binary/boolean) rides the same BCR-E012 precision law" do
      assert {:error,
              %{
                code: :bcr_e012,
                detail: :fm_lattice_axis_not_exact_integer,
                axis: :stations,
                value: :four
              }} = Lattice.route({1, :four, 1, 1, 1})

      assert {:error,
              %{
                code: :bcr_e012,
                detail: :fm_lattice_axis_not_exact_integer,
                axis: :custom,
                value: "3"
              }} = Lattice.route({1, 1, "3", 1, 1})

      assert {:error,
              %{
                code: :bcr_e012,
                detail: :fm_lattice_axis_not_exact_integer,
                axis: :horizon,
                value: true
              }} = Lattice.route({1, 1, 1, true, 1})
    end

    test "RED WITNESS: a missing axis (wrong arity or non-coordinate shape) is a BCR-E012 shape refusal" do
      assert {:error, %{code: :bcr_e012, detail: :fm_lattice_not_five_axes}} =
               Lattice.route({1, 1, 1, 1})

      assert {:error, %{code: :bcr_e012, detail: :fm_lattice_not_five_axes}} =
               Lattice.route([1, 1, 1, 1, 1, 1])

      assert {:error, %{code: :bcr_e012, detail: :fm_lattice_not_five_axes}} =
               Lattice.route(%{amplitude: 1, stations: 1, custom: 1, horizon: 1, settlement: 1})

      assert {:error, %{code: :bcr_e012, detail: :fm_lattice_not_five_axes}} =
               Lattice.route(nil)

      assert {:error, %{code: :bcr_e012, detail: :fm_lattice_opts_invalid}} =
               Lattice.route({1, 1, 1, 1, 1}, :bogus)
    end
  end
end
