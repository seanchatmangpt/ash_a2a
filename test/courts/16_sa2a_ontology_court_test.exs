# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.SA2AOntologyCourtTest do
  @moduledoc """
  Court 16: AshA2A.SA2A (conformance checks, corpus, vectors, state machine,
  result projection) plus public-ontology hygiene over `priv/sa2a/**/*.ttl`.

  Harvested invariants (not copied) from the retired black-box suites. Every
  vector drives a real public entry point over real files or real values and
  asserts a concrete refusal token plus unchanged state. Skipped tokens, with
  reasons, are listed at the bottom of this file.
  """

  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile
  alias AshA2A.GraphLaw.ConformanceVectors
  alias AshA2A.SA2A.Conformance
  alias AshA2A.SA2A.Conformance.{Claim, Profiles}
  alias AshA2A.SA2A.Conformance.Checks.{C0, C1}
  alias AshA2A.SA2A.{Corpus, Graphlaw, ResultProjection, StateMachine, Vector}

  @h String.duplicate("a", 64)
  @h2 String.duplicate("b", 64)

  # -- helpers ---------------------------------------------------------------

  defp sha(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)
  defp sha512_hex(bin), do: :crypto.hash(:sha512, bin) |> Base.encode16(case: :lower)

  defp scratch(prefix) do
    dir = Path.join(System.tmp_dir!(), "c16_#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp durable_scratch do
    dir = Path.join([File.cwd!(), "_build", "c16_claims_#{System.unique_integer([:positive])}"])
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  # Writes files plus a MANIFEST.json whose sha256 entries are real, except
  # where `override` replaces/adds an entry.
  defp build_corpus(files, override \\ %{}) do
    dir = scratch("corpus")

    Enum.each(files, fn {rel, content} ->
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end)

    entries = Map.new(files, fn {rel, content} -> {rel, %{"sha256" => sha(content)}} end)
    manifest = %{"files" => Map.merge(entries, override)}
    File.write!(Path.join(dir, "MANIFEST.json"), JSON.encode!(manifest))
    dir
  end

  defp dialect(name),
    do: %{"dialect" => name, "status" => "ADMITTED", "triples_out" => 0}

  defp validation do
    %{
      "graph_hash" => @h,
      "dialects" => Enum.map(~w(SHACL SHEX DATALOG OWL_RL N3_DENIAL), &dialect/1),
      "replay" => %{"status" => "ADMITTED", "first_hash" => @h, "second_hash" => @h}
    }
  end

  defp set_dialect(v, name, status, detail) do
    Map.update!(v, "dialects", fn ds ->
      Enum.map(ds, fn d ->
        if d["dialect"] == name, do: Map.merge(d, %{"status" => status, "detail" => detail}), else: d
      end)
    end)
  end

  defp drop_dialect(v, name),
    do: Map.update!(v, "dialects", fn ds -> Enum.reject(ds, &(&1["dialect"] == name)) end)

  defp put_replay(v, replay), do: Map.update!(v, "replay", &Map.merge(&1, replay))

  # -- public-namespace scanner (hygiene) -------------------------------------

  @public_hosts ~w(www.w3.org purl.org a2a-protocol.org)
  @known_private_hosts ["seanchatman.github.io"]
  @decl ~r{^\s*(?:@prefix|@base|PREFIX|BASE)\b[^<\n]*<https?://([^/>#:]+)}im

  defp declared_hosts(text) do
    @decl |> Regex.scan(text) |> Enum.map(fn [_, host] -> host end) |> Enum.uniq()
  end

  defp private_hosts(text), do: declared_hosts(text) -- @public_hosts

  defp ttl_files do
    root = Path.expand("../../priv/sa2a", __DIR__)
    root |> Path.join("**/*.ttl") |> Path.wildcard() |> Enum.sort() |> Enum.map(&{&1, root})
  end

  # -- 1. S41 state machine ---------------------------------------------------

  describe "StateMachine.evaluate (RFC S41 prefix)" do
    test "clean engine output walks all eight states to ADMITTED" do
      result = StateMachine.evaluate(@h, {:ok, validation()}, {:ok, %{"status" => "ADMITTED"}})

      assert result.admission == :admitted
      assert result.reached == :admitted
      assert result.typed_reason == nil
      assert length(result.trace) == length(StateMachine.states())
      assert hd(result.trace) == "RECEIVED"
    end

    test "valid Turtle base is parsed by the S12 primitive; UNSUPPORTED dialects are not refusals" do
      v =
        validation()
        |> set_dialect("SHACL", "UNSUPPORTED", nil)
        |> set_dialect("SHEX", "PROFILE_NOT_ADMITTED", nil)

      result =
        StateMachine.evaluate(@h, {:ok, v}, {:ok, %{"status" => "ADMITTED"}},
          base: "<urn:a> <urn:b> <urn:c> .\n"
        )

      assert result.admission == :admitted
      assert Enum.at(result.trace, 1) =~ "hex64;s12_turtle"
    end

    test "every refusal hop carries its typed reason and stops at the previous state" do
      ok_h = {:ok, %{"status" => "ADMITTED"}}

      cases = [
        {"hash not hex", ["zz", {:ok, validation()}, ok_h, []], "PARSED:GRAPH_HASH_NOT_HEX:zz",
         :received},
        {"base not turtle", [@h, {:ok, validation()}, ok_h, [base: "<<<>>> garbage ."]],
         "PARSED:NOT_RDF11_TURTLE", :received},
        {"identity mismatch", [@h, {:ok, %{validation() | "graph_hash" => @h2}}, ok_h, []],
         "IDENTIFIED:IDENTITY_MISMATCH:", :parsed},
        {"validation unavailable", [@h, {:error, :boom}, ok_h, []],
         "IDENTIFIED:VALIDATION_UNAVAILABLE:", :parsed},
        {"shacl violation",
         [@h, {:ok, set_dialect(validation(), "SHACL", "VIOLATION", "shape-x")}, ok_h, []],
         "STRUCTURALLY_VALID:SHACL:VIOLATION:shape-x", :identified},
        {"shex absent", [@h, {:ok, drop_dialect(validation(), "SHEX")}, ok_h, []],
         "SEMANTICALLY_VALID:DIALECT_ABSENT:SHEX", :structurally_valid},
        {"datalog refused",
         [@h, {:ok, set_dialect(validation(), "DATALOG", "REFUSED", "d")}, ok_h, []],
         "CLOSED:DATALOG:REFUSED:d", :semantically_valid},
        {"owl_rl failed",
         [@h, {:ok, set_dialect(validation(), "OWL_RL", "FAILED", "o")}, ok_h, []],
         "CLOSED:OWL_RL:FAILED:o", :semantically_valid},
        {"n3 denial fired",
         [@h, {:ok, set_dialect(validation(), "N3_DENIAL", "DENIED", "n")}, ok_h, []],
         "FALSIFIER_CLEAN:N3_DENIAL:DENIED:n", :closed},
        {"replay refused",
         [@h, {:ok, put_replay(validation(), %{"status" => "REFUSED"})}, ok_h, []],
         "FALSIFIER_CLEAN:REPLAY:REFUSED", :closed},
        {"replay hash divergence",
         [@h, {:ok, put_replay(validation(), %{"second_hash" => @h2})}, ok_h, []],
         "FALSIFIER_CLEAN:REPLAY_HASH_DIVERGENCE:", :closed},
        {"hooks refused", [@h, {:ok, validation()}, {:ok, %{"status" => "REFUSED"}}, []],
         "ADMITTED:HOOKS:REFUSED", :falsifier_clean},
        {"hooks unavailable", [@h, {:ok, validation()}, {:error, :boom}, []],
         "ADMITTED:HOOKS_UNAVAILABLE:", :falsifier_clean}
      ]

      for {label, [hash, v, hooks, opts], prefix, reached} <- cases do
        result = StateMachine.evaluate(hash, v, hooks, opts)

        assert result.admission == :refused, label
        assert String.starts_with?(result.typed_reason, prefix), label
        assert result.reached == reached, label
        assert hd(result.trace) == "RECEIVED", label
        assert List.last(result.trace) =~ "=REFUSED(", label
      end
    end
  end

  # -- 2. Result projection ---------------------------------------------------

  describe "ResultProjection" do
    test "canonical_json is key-order invariant and value sensitive" do
      assert ResultProjection.canonical_json(%{"b" => 1, "a" => [true, nil]}) ==
               ~s({"a":[true,null],"b":1})

      assert ResultProjection.canonical_json(%{"x" => 1, "y" => 2}) ==
               ResultProjection.canonical_json(%{"y" => 2, "x" => 1})

      refute ResultProjection.canonical_json(%{"x" => 1}) ==
               ResultProjection.canonical_json(%{"x" => 2})
    end

    test "hook_result_turtle is deterministic, parses as Turtle, and distinguishes results" do
      hooks = %{"status" => "ADMITTED", "verdicts" => [%{"k" => "v"}], "schedule" => ["h1"]}
      a = ResultProjection.hook_result_turtle("v1", hooks)

      assert a == ResultProjection.hook_result_turtle("v1", hooks)
      assert {:ok, _} = AshA2A.Semantic.CanonicalGraph.parse(a)

      refute a == ResultProjection.hook_result_turtle("v1", %{hooks | "status" => "REFUSED"})
      refute a == ResultProjection.hook_result_turtle("v2", hooks)
    end

    test "validation_summary ignores hash_algorithms insertion order and escape_literal quotes" do
      one = Map.put(validation(), "hash_algorithms", %{"zeta" => "1", "alpha" => "2"})
      two = Map.put(validation(), "hash_algorithms", %{"alpha" => "2", "zeta" => "1"})

      assert ResultProjection.validation_summary(one) == ResultProjection.validation_summary(two)
      assert ResultProjection.validation_summary(one) =~ "hash_algorithms=alpha=2,zeta=1"
      assert ResultProjection.escape_literal("a\"b\n") == "a\\\"b\\n"
    end
  end

  # -- 3. Corpus integrity ----------------------------------------------------

  describe "Corpus.load refusals" do
    test "sa2a_corpus_dir_missing" do
      missing = Path.join(System.tmp_dir!(), "c16_nope_#{System.unique_integer([:positive])}")
      assert {:error, %{code: :sa2a_corpus_dir_missing, detail: ^missing}} = Corpus.load(dir: missing)
      refute File.exists?(missing)
      assert Corpus.dir(dir: "x") == "x"
    end

    test "manifest unreadable and manifest invalid are typed" do
      empty = scratch("nomanifest")
      assert {:error, %{code: :sa2a_corpus_manifest_unreadable}} = Corpus.load(dir: empty)

      garbled = scratch("garbled")
      File.write!(Path.join(garbled, "MANIFEST.json"), "not json")
      assert {:error, %{code: :sa2a_corpus_manifest_invalid}} = Corpus.load(dir: garbled)

      no_files = scratch("nofiles")
      File.write!(Path.join(no_files, "MANIFEST.json"), ~s({"x":1}))

      assert {:error, %{code: :sa2a_corpus_manifest_invalid, detail: %{reason: :missing_files_map}}} =
               Corpus.load(dir: no_files)
    end

    test "sa2a_corpus_file_missing" do
      dir = build_corpus(%{"a.txt" => "one"}, %{"ghost.txt" => %{"sha256" => "00"}})

      assert {:error, %{code: :sa2a_corpus_file_missing, detail: %{file: "ghost.txt"}}} =
               Corpus.load(dir: dir)

      assert File.read!(Path.join(dir, "a.txt")) == "one"
    end

    test "RED WITNESS: a single drifted byte is a digest mismatch, never a quiet load" do
      dir = build_corpus(%{"a.txt" => "one"}, %{"a.txt" => %{"sha256" => sha("two")}})

      assert {:error, %{code: :sa2a_corpus_digest_mismatch, detail: detail}} = Corpus.load(dir: dir)
      assert detail.file == "a.txt"
      assert detail.algorithm == :sha256
      assert detail.expected == sha("two")
      assert detail.actual == sha("one")
      # state unchanged: refusal never rewrites the corpus
      assert File.read!(Path.join(dir, "a.txt")) == "one"
    end

    test "sa2a_corpus_unmanifested_file" do
      dir = build_corpus(%{"a.txt" => "one"})
      File.write!(Path.join(dir, "stray.ttl"), "x")

      assert {:error, %{code: :sa2a_corpus_unmanifested_file, detail: ["stray.ttl"]}} =
               Corpus.load(dir: dir)

      assert File.exists?(Path.join(dir, "stray.ttl"))
    end

    test "sa2a_corpus_vector_invalid for an empty sidecar and for an unknown refusal code" do
      dir = build_corpus(%{"x.expected.json" => "{}"})

      assert {:error, %{code: :sa2a_corpus_vector_invalid, detail: %{file: "x.expected.json"}}} =
               Corpus.load(dir: dir)

      sidecar =
        JSON.encode!(%{
          "vector" => "v",
          "file" => "g.ttl",
          "conformance" => "HOLDS",
          "expected" => %{"sa2a_admission" => "REFUSED", "refusal" => %{"code" => "bogus_code"}}
        })

      dir2 = build_corpus(%{"v.expected.json" => sidecar, "g.ttl" => "<urn:a> <urn:b> <urn:c> ."})

      assert {:error,
              %{
                code: :sa2a_corpus_vector_invalid,
                detail: %{file: "v.expected.json", unknown_refusal_code: "bogus_code"}
              }} = Corpus.load(dir: dir2)
    end

    test "the shipped corpus loads, every manifested file exists, and vectors are typed" do
      assert {:ok, corpus} = Corpus.load()

      for {rel, _entry} <- corpus.files do
        assert File.regular?(Path.join(corpus.dir, rel)), rel
      end

      # vector name => {expected_admission, conformance, refusal code | nil},
      # read from priv/sa2a_conformance/**/*.expected.json
      expected = %{
        "base" => {:admitted, :holds, nil},
        "base_bnode_relabelled" => {:admitted, :failing_on_pinned_engine, nil},
        "falsifier_positive" => {:refused, :holds, :sa2a_denial_fired},
        "malformed" => {:refused, :host_gate_required, :sa2a_malformed_graph},
        "one_triple_changed" => {:admitted, :holds, nil},
        "shacl_violation" => {:refused, :holds, :sa2a_shacl_violation},
        "shacl_violation_and_warning" => {:refused, :holds, :sa2a_shacl_violation},
        "shacl_warning_only" => {:admitted, :holds, nil},
        "shex_structure" => {:refused, :holds, :sa2a_shex_nonconformant},
        "unadmitted_predicate" => {:refused, :holds, :sa2a_unadmitted_predicate}
      }

      vectors = Corpus.vectors(corpus)
      assert length(vectors) == 10
      assert vectors |> Enum.map(& &1.name) |> Enum.sort() == expected |> Map.keys() |> Enum.sort()

      for v <- vectors do
        refusal_code = if v.expected_refusal, do: v.expected_refusal.code, else: nil
        assert {v.expected_admission, v.conformance, refusal_code} == Map.fetch!(expected, v.name), v.name
      end
    end
  end

  # -- 4. Per-vector corpus (SA2A.Vector) -------------------------------------

  describe "Vector.load_all" do
    test "sa2a_corpus_not_found, sa2a_corpus_empty, sa2a_vector_metadata_invalid" do
      missing = Path.join(System.tmp_dir!(), "c16_nov_#{System.unique_integer([:positive])}")
      assert {:error, %{code: :sa2a_corpus_not_found, path: ^missing}} = Vector.load_all(corpus_dir: missing)

      empty = scratch("vec_empty")
      assert {:error, %{code: :sa2a_corpus_empty}} = Vector.load_all(corpus_dir: empty)

      bad = scratch("vec_bad")
      File.mkdir_p!(Path.join(bad, "v1"))
      File.write!(Path.join([bad, "v1", "base.ttl"]), "<urn:a> <urn:b> <urn:c> .")
      File.write!(Path.join([bad, "v1", "vector.json"]), "[1]")
      assert {:error, %{code: :sa2a_vector_metadata_invalid}} = Vector.load_all(corpus_dir: bad)
    end

    test "digest is a function of content, ids sort, metadata id wins, root manifest is ordered" do
      one = scratch("vec_one")
      two = scratch("vec_two")

      for {root, base} <- [{one, "<urn:a> <urn:b> <urn:c> ."}, {two, "<urn:a> <urn:b> <urn:d> ."}] do
        File.mkdir_p!(Path.join(root, "v1"))
        File.write!(Path.join([root, "v1", "base.ttl"]), base)
      end

      File.mkdir_p!(Path.join(one, "a0"))
      File.write!(Path.join([one, "a0", "base.ttl"]), "<urn:x> <urn:y> <urn:z> .")
      File.write!(Path.join([one, "a0", "vector.json"]), JSON.encode!(%{"id" => "custom"}))

      assert {:ok, vectors_one} = Vector.load_all(corpus_dir: one)
      assert {:ok, [v1_two]} = Vector.load_all(corpus_dir: two)
      assert {:ok, vectors_again} = Vector.load_all(corpus_dir: one)

      assert Enum.map(vectors_one, & &1.id) == ["custom", "v1"]
      v1_one = Enum.find(vectors_one, &(&1.id == "v1"))
      assert v1_one.digest =~ ~r/\A[0-9a-f]{64}\z/
      assert v1_one.digest == Enum.find(vectors_again, &(&1.id == "v1")).digest
      refute v1_one.digest == v1_two.digest

      expected = Enum.map_join(vectors_one, "", &"#{&1.id}=#{&1.digest}\n")
      assert Vector.root_manifest(Enum.reverse(vectors_one)) == expected
    end
  end

  # -- 5. SA2A.Graphlaw / GraphLaw boundary -----------------------------------

  describe "graphlaw boundary refusals" do
    test "sa2a_graphlaw_unavailable names the missing prerequisite and runs nothing" do
      missing_wasm = Path.join(System.tmp_dir!(), "c16_missing_#{System.unique_integer([:positive])}.wasm")

      assert {:unavailable, reason} = Graphlaw.available?(wasm_path: missing_wasm)
      # The missing prerequisite is determined by the host: no node binary wins,
      # else the committed driver (present in this repo), else the absent wasm.
      expected_reason =
        cond do
          System.find_executable("node") == nil -> :node_not_installed
          not File.exists?(Graphlaw.driver_path()) -> :driver_missing
          true -> :wasm_not_built
        end

      assert reason == expected_reason

      assert {:error, %{code: :sa2a_graphlaw_unavailable, detail: ^reason}} =
               Graphlaw.measure(scratch("gl"), wasm_path: missing_wasm)
    end

    test "graphlaw_wasm_missing from the single resolver" do
      missing = Path.join(System.tmp_dir!(), "c16_missing_#{System.unique_integer([:positive])}.wasm")

      assert {:error, %{code: :graphlaw_wasm_missing, path: ^missing}} =
               AshA2A.GraphLaw.resolve_wasm_path(wasm_path: missing)

      refute File.exists?(missing)
    end

    test "conformance_vectors_missing is typed, not raised" do
      missing = Path.join(System.tmp_dir!(), "c16_vecs_#{System.unique_integer([:positive])}.json")

      assert {:error, %{code: :conformance_vectors_missing, path: ^missing, reason: :enoent}} =
               ConformanceVectors.load(vectors_path: missing)

      garbled = Path.join(scratch("vecjson"), "v.json")
      File.write!(garbled, "[1]")
      assert {:error, %{code: :non_json_vectors}} = ConformanceVectors.load(vectors_path: garbled)
    end
  end

  # -- 6. Conformance court refusals -----------------------------------------

  describe "Conformance court" do
    test "sa2a_identical_runtimes: one module run against itself is refused before any vector" do
      mod = AshA2A.GraphLaw.WasmexSession

      assert {:error, %{code: :sa2a_identical_runtimes, same_module: true} = reason} =
               Conformance.run(runtime_a: mod, runtime_b: mod)

      assert reason.runtime_a == inspect(mod)
      assert reason.runtime_b == inspect(mod)
    end

    test "sa2a_replay_prior_malformed" do
      assert {:error, %{code: :sa2a_replay_prior_malformed}} = Conformance.replay(%{})

      assert {:error, %{code: :sa2a_replay_prior_malformed}} =
               Conformance.replay(%{"runtime_a" => %{"host" => "x"}, "runtime_b" => %{}})
    end

    test "sa2a_replay_subject_mismatch: a different runtime pair is not a determinism check" do
      prior = %{
        "runtime_a" => %{"runtime_module" => "Not.A.Runtime"},
        "runtime_b" => %{"runtime_module" => "AshA2A.GraphLaw.RuntimeB"}
      }

      assert {:error, %{code: :sa2a_replay_subject_mismatch, prior: named}} = Conformance.replay(prior)
      assert named == ["Not.A.Runtime", "AshA2A.GraphLaw.RuntimeB"]
    end

    test "refusal-code registry and assertion vocabulary are closed" do
      assert Conformance.__sa2a_refusal_codes__() |> Map.keys() |> Enum.sort() ==
               Enum.sort([
                 :sa2a_identical_runtimes,
                 :sa2a_runtime_identity_unobservable,
                 :sa2a_replay_subject_mismatch,
                 :sa2a_replay_prior_malformed,
                 :sa2a_degenerate_result
               ])

      assert Conformance.assertion_names() ==
               [
                 :same_wasm,
                 :same_input_identity,
                 :same_admission,
                 :same_output_semantics,
                 :same_evidence_identity
               ]

      assert Conformance.profile() == "SA2A-STRICT-v26.9.20"
    end

    test "evidence_package carries vector identity, trace and refusal" do
      vector = %Vector{
        id: "v1",
        dir: "d",
        base: "",
        profile: "",
        shacl: "",
        shex: "",
        shape_map: "",
        event: "",
        metadata: %{},
        digest: @h
      }

      state = StateMachine.evaluate("zz", {:error, :x}, {:error, :x})

      pkg =
        Conformance.evidence_package(vector, "9.9", %{
          input_graph_hash: @h,
          state: state,
          validation_digest: @h2,
          output_graph_hash: @h
        })

      assert pkg =~ "SA2A-STRICT-v26.9.20\nvector=v1\nvector_digest=#{@h}\ngraphlaw_version=9.9\n"
      assert pkg =~ "admission=REFUSED"
      assert pkg =~ "refusal_reason=PARSED:GRAPH_HASH_NOT_HEX:zz"
    end
  end

  # -- 7. Profiles / claim / checks ------------------------------------------

  describe "profiles and claim" do
    test "parse is total over profile names" do
      assert Profiles.parse(" C3 ") == {:ok, :c3}
      assert Profiles.parse("c0") == {:ok, :c0}
      assert Profiles.parse("c9") == :error
      assert Profiles.parse("") == :error
    end

    test "claim statement and refusal are computed strings" do
      assert Claim.statement(:c1, %{version: "v1", tier: "I1", scope: "same-host-os-user"}, "abc") ==
               "SA2A v1 conforms to profile C1 at independence tier I1, hosting scope same-host-os-user, on subject SHA abc"

      assert Claim.refusal(:c2, ["a", "b"]) == "NOT CONFORMANT to C2: a; b"
    end

    test "an unknown tier and scope can never earn a claim" do
      report = Profiles.evaluate(:c0, tier: "I9", scope: "mars")

      refute report.conformant?
      assert report.claim =~ "NOT CONFORMANT to C0"
      failing = Enum.map(report.failing, & &1.id)
      assert "claim.tier_supported" in failing
      assert "claim.scope_supported" in failing

      json = Profiles.to_json_map(report)
      assert json["conformant"] == false
      assert json["profile"] == "c0"
    end

    test "a deployment-evidence tier is unverified, not passed" do
      report = Profiles.evaluate(:c0, tier: "I2", scope: "physical-host")
      refute report.conformant?
      unverified = Enum.map(report.unverified, & &1.id)
      assert "claim.tier_supported" in unverified
      assert "claim.scope_supported" in unverified
    end

    test "C0 probes pass over the real kernel" do
      assert {:pass, _} = C0.refusal_totality()
      assert {:pass, _} = C0.standing_derived()
      assert {:pass, _} = C0.canonical_digest()
    end
  end

  describe "C1 probes refuse absent or weak collaborators" do
    test "claim store: absent, in-memory and durable" do
      assert {:fail, absent} = C1.durable_claim_store(%{claim_store: nil})
      assert absent =~ "no claim store configured"

      assert {:fail, memory} = C1.durable_claim_store(%{claim_store: AshA2A.C2.MemoryClaimStore})
      assert memory =~ "in-memory"

      assert {:pass, durable} = C1.durable_claim_store(%{claim_store: DurableFile})
      assert durable =~ "durable?() == true"
    end

    test "keyed journal: unset, tmp, and unkeyed are refused" do
      assert {:fail, unset} = C1.keyed_journal(%{journal_dir: nil, journal_key_provider: nil})
      assert unset =~ "journal dir is not configured"

      assert {:fail, tmp} =
               C1.keyed_journal(%{journal_dir: System.tmp_dir!(), journal_key_provider: nil})

      assert tmp =~ "tmp directory"

      durable = Path.join([File.cwd!(), "_build"])
      assert {:fail, unkeyed} = C1.keyed_journal(%{journal_dir: durable, journal_key_provider: nil})
      assert unkeyed =~ "unkeyed"
    end

    test "security profile and closure court that do not exist are failures" do
      assert C1.resolve_security_profile(%{security_profile_module: C16.NoSuchProfile}) == :unknown
      assert {:fail, _} = C1.security_profile_strict(%{security_profile_module: C16.NoSuchProfile})
      assert {:fail, absent} = C1.closure_report(%{closure_module: C16.NoSuchClosure})
      assert absent =~ "absent"
    end
  end

  # -- 8. Durable claim store (real files, real HMAC) -------------------------

  describe "DurableFile claim store refusals" do
    @key String.duplicate("k", 32)

    test "claim_store_dir_not_durable and claim_key_unavailable at open" do
      assert {:error, :claim_store_dir_not_durable} = DurableFile.open(System.tmp_dir!(), key: @key)
      assert {:error, :claim_key_unavailable} = DurableFile.open(durable_scratch(), key: "short")
      assert {:error, :claim_key_unavailable} = DurableFile.open(durable_scratch(), key: String.duplicate("k", 16))
      assert {:error, :claim_key_unavailable} = DurableFile.open(durable_scratch(), key: String.duplicate("k", 31))
      assert {:ok, %{key: @key}} = DurableFile.open(durable_scratch(), key: @key)
    end

    test "already_claimed, not_claimed, already_complete leave the record unchanged" do
      {:ok, h} = DurableFile.open(durable_scratch(), key: @key)

      assert {:error, :not_claimed} = DurableFile.complete("d1", :r, h)
      assert :not_found = DurableFile.fetch("d1", h)

      assert :ok = DurableFile.claim("d1", 1, h)
      assert {:error, :already_claimed} = DurableFile.claim("d1", 1, h)
      assert {:ok, %{state: :claimed, generation: 1}} = DurableFile.fetch("d1", h)

      assert :ok = DurableFile.complete("d1", :first, h)
      assert {:error, {:already_complete, :first}} = DurableFile.complete("d1", :second, h)
      assert {:ok, %{state: :complete, result: :first}} = DurableFile.fetch("d1", h)
    end

    test "stale_generation is fenced and writes nothing" do
      {:ok, h} = DurableFile.open(durable_scratch(), key: @key)

      assert :ok = DurableFile.claim("d1", 5, h)
      assert {:error, :stale_generation} = DurableFile.claim("d2", 3, h)
      assert :not_found = DurableFile.fetch("d2", h)
      assert :ok = DurableFile.claim("d2", 5, h)
    end

    test "claim_log_corrupt when a record file is deleted; re-claim stays refused" do
      dir = durable_scratch()
      {:ok, h} = DurableFile.open(dir, key: @key)
      assert :ok = DurableFile.claim("d1", 1, h)

      record = Path.join([dir, "claims", sha512_hex("d1")])
      assert File.regular?(record)
      File.rm!(record)

      assert {:error, :claim_log_corrupt} = DurableFile.claim("d1", 1, h)
      refute File.exists?(record)
    end

    test "records written under another key are never trusted" do
      dir = durable_scratch()
      {:ok, h} = DurableFile.open(dir, key: @key)
      assert :ok = DurableFile.claim("d1", 1, h)

      {:ok, other} = DurableFile.open(dir, key: String.duplicate("z", 32))

      # audit/2 reads every record before the head; the record MAC under the
      # other key fails first, so the code is exactly :claim_record_corrupt.
      assert {:error, :claim_record_corrupt} = DurableFile.claim("d1", 1, other)

      # the original key still reads the untouched record
      assert {:ok, %{state: :claimed}} = DurableFile.fetch("d1", h)
    end
  end

  # -- 9. Public-ontology hygiene ---------------------------------------------

  describe "public ontology hygiene (priv/sa2a/**/*.ttl)" do
    test "RED WITNESS: a new private namespace is detected by the scanner" do
      clean = "@prefix rdf: <http://www.w3.org/1999/02/22-rdf-syntax-ns#> .\n"
      assert private_hosts(clean) == []

      dirty = clean <> "@prefix ex: <https://internal.example-corp.test/ns#> .\nPREFIX p: <http://other.test/x/>\n"
      assert private_hosts(dirty) == ["internal.example-corp.test", "other.test"]
    end

    test "the set of private HTTP(S) namespaces equals the known set; any new one fails" do
      files = ttl_files()
      assert files != []

      by_host =
        Enum.reduce(files, %{}, fn {path, root}, acc ->
          rel = Path.relative_to(path, root)

          path
          |> File.read!()
          |> private_hosts()
          |> Enum.reduce(acc, fn host, acc2 -> Map.update(acc2, host, [rel], &[rel | &1]) end)
        end)

      assert by_host |> Map.keys() |> Enum.sort() == @known_private_hosts

      # the github.io namespace is confined to the runtime-substitution vocabulary
      assert Enum.sort(by_host["seanchatman.github.io"]) == ["runtime_substitution.ttl"]
    end

    test "every ttl under priv/sa2a declares only parseable absolute namespaces" do
      for {path, root} <- ttl_files() do
        for host <- path |> File.read!() |> declared_hosts() do
          assert host =~ ~r/\A[a-z0-9.-]+\z/, "#{Path.relative_to(path, root)}: #{host}"
        end
      end
    end
  end

  # -- 10. Sovereign control-plane corpus hygiene (priv/ontology/sovereign) ----

  describe "sovereign control-plane TTL hygiene (v27.1.0 corpus)" do
    @sovereign_root Path.expand("../../priv/ontology/sovereign", __DIR__)
    @sovereign_files ~w(cron_2027_exec_turnover.ttl hor_oracle_cards.ttl sovereign_cron_workspace.ttl t6_ui_shapes.ttl)

    # Public-prefix allowlist: court 16's @public_hosts (W3C, purl, a2a) extended
    # with the standards bodies the v27.1.0 sovereign corpus pins (FIBO/EDMC,
    # GLEIF, QUDT, SPDX, OMG, OpenOwnership).
    @sovereign_public_hosts @public_hosts ++ ~w(
      spec.edmcouncil.org
      www.gleif.org
      qudt.org
      spdx.org
      www.omg.org
      omg.org
      www.openownership.org
      openownership.org
    )

    @corpus_footer "landed 2026-12-15 v27.1.0 corpus wave"
    @banned_tokens ~w(xsd:float xsd:double dcat:)

    defp sovereign_ttl_files do
      @sovereign_root |> Path.join("*.ttl") |> Path.wildcard() |> Enum.sort()
    end

    defp sovereign_http_iris(text) do
      ~r/<(https?:\/\/[^>\s]+)>/
      |> Regex.scan(text)
      |> Enum.map(fn [_, iri] -> iri end)
      |> Enum.uniq()
    end

    # THE namespace-purity check shared by the positive leg and the red
    # witness (anti-vacuity): every http(s) IRI in the text must resolve to a
    # host in the pinned public-prefix set; anything else is smuggled.
    defp sovereign_private_hosts(text) do
      for iri <- sovereign_http_iris(text),
          host = URI.parse(iri).host,
          host not in @sovereign_public_hosts,
          uniq: true
      do
        host
      end
    end

    defp declared_prefix_iris(text) do
      ~r/@prefix\s+\S+\s+<([^>]+)>/
      |> Regex.scan(text)
      |> Enum.map(fn [_, iri] -> iri end)
      |> Enum.uniq()
    end

    test "every sovereign corpus TTL exists, is nonempty, and ends with the corpus landing footer" do
      files = sovereign_ttl_files()
      assert Enum.map(files, &Path.basename/1) == Enum.sort(@sovereign_files)

      for path <- files do
        text = File.read!(path)
        assert text != "", path
        assert text =~ @corpus_footer, path
      end
    end

    test "sovereign corpus TTLs carry zero floating-point literals and zero DCAT terms" do
      for path <- sovereign_ttl_files() do
        text = File.read!(path)

        for token <- @banned_tokens do
          refute text =~ token, "#{Path.basename(path)} carries banned token #{token}"
        end
      end
    end

    test "sovereign corpus TTLs reference no private HTTP(S) namespace outside the pinned public prefix set" do
      for path <- sovereign_ttl_files() do
        private = path |> File.read!() |> sovereign_private_hosts()

        assert private == [],
               "#{Path.basename(path)} carries private namespaces: #{inspect(private)}"
      end
    end

    test "RED WITNESS: a sovereign TTL with an injected private IRI fails the namespace purity check" do
      clean = File.read!(Path.join(@sovereign_root, "hor_oracle_cards.ttl"))

      # anti-vacuity: the SAME helper the positive leg uses must first pass the
      # untouched file
      assert sovereign_private_hosts(clean) == []

      smuggled =
        String.replace(
          clean,
          "http://qudt.org/schema/qudt/",
          "https://attacker.invalid/schema#Smuggled"
        )

      assert smuggled != clean
      assert sovereign_private_hosts(smuggled) == ["attacker.invalid"]
    end

    test "sovereign corpus TTL key subjects use only urn/ni identifiers or pinned public namespaces" do
      for path <- sovereign_ttl_files() do
        text = File.read!(path)

        # No inline `<http...>` subject/object IRIs outside the declared
        # @prefix block: every full http(s) IRI in the file IS a declared
        # prefix namespace (subjects ride prefixed names or urn:/ni: IRIs).
        declared = declared_prefix_iris(text)
        assert declared != [], path

        http_iris = sovereign_http_iris(text)
        assert http_iris -- declared == [], "#{path}: un-declared full http IRIs"

        # any bracketed IRI scheme in the file must be http/https/urn/ni/did
        # (did: = W3C DID Core, a pinned public scheme in the corpus profile)
        schemes =
          ~r/<([a-z][a-z0-9+.-]*):/
          |> Regex.scan(text)
          |> Enum.map(fn [_, scheme] -> scheme end)
          |> Enum.uniq()

        assert schemes -- ~w(http https urn ni did) == [],
               "#{path}: unexpected IRI schemes #{inspect(schemes)}"
      end
    end
  end

  # Skipped refusal tokens and why:
  #   claim_key_missing           - DurableFile.open falls back to application env
  #                                 keys; asserting absence would need Application
  #                                 env mutation, which this court forbids.
  #   graphlaw_arity_mismatch,
  #   graphlaw_unsupported_function,
  #   graphlaw_host_executable_not_found,
  #   graphlaw_host_not_built,
  #   sa2a_graphlaw_driver_error  - need a live wasm host or node driver run; the
  #                                 host/driver is environment-dependent.
  #   subject_dirty, subject_mismatch,
  #   subject_revision_mismatch,
  #   unknown_standing, no_admitted_receipt,
  #   unsupported_court, unused,
  #   timeout                     - belong to the standing-ref mix task and the
  #                                 offline receipt replay (other subsystems).
end

defmodule AshA2A.SA2ADiataxisClosureTest do
  @moduledoc """
  Machine Diátaxis closure for ash_a2a against the engineering-standards
  CapabilityShape: every exported capability binds learnedBy / executedBy /
  specifiedBy / constrainedBy / verifiedBy / repairedBy / evidencedBy, and
  every `sa2a:path` names an existing repo artifact.
  """

  use ExUnit.Case, async: true

  @ttl Path.expand("../../semantic/sa2a-diataxis.ttl", __DIR__)
  @capabilities ~w(
    urn:sa2a:capability:discover
    urn:sa2a:capability:select
    urn:sa2a:capability:construct
    urn:sa2a:capability:do
    urn:sa2a:capability:receipt
    urn:sa2a:capability:replay
  )
  # Seven edges required by engineering-standards CapabilityShape.
  @edges ~w(learnedBy executedBy specifiedBy constrainedBy verifiedBy repairedBy evidencedBy)

  test "every exported capability is typed and binds the seven Diátaxis edges" do
    text = File.read!(@ttl)

    for cap <- @capabilities do
      assert Regex.match?(~r/<#{Regex.escape(cap)}>\s+a\s+sa2a:Capability\b/, text),
             "#{cap} is not typed sa2a:Capability"

      for edge <- @edges do
        pattern =
          ~r/<#{Regex.escape(cap)}>\s+a\s+sa2a:Capability\s*[\s\S]*?sa2a:#{edge}\s+<urn:sa2a:[^>]+>/

        assert Regex.match?(pattern, text),
               "#{cap} missing sa2a:#{edge}"
      end
    end
  end

  test "every sa2a:path names an existing workspace file" do
    text = File.read!(@ttl)
    root = Path.expand("../..", __DIR__)

    paths =
      Regex.scan(~r/sa2a:path\s+"([^"]+)"/, text)
      |> Enum.map(fn [_, path] -> path end)
      |> Enum.uniq()

    assert paths != []

    missing =
      Enum.reject(paths, fn rel ->
        File.exists?(Path.join(root, rel))
      end)

    assert missing == [], "sa2a:path targets missing: #{inspect(missing)}"
  end

  test "closure query asks for the seven CapabilityShape edge classes" do
    rq = File.read!(Path.expand("../../semantic/sa2a-diataxis-closure.rq", __DIR__))

    for edge <- @edges do
      assert String.contains?(rq, "sa2a:#{edge}"),
             "closure query no longer checks sa2a:#{edge}"
    end

    for fragment <- [
          "COUNT(?tutorial)",
          "COUNT(?method)",
          "COUNT(?contract)",
          "COUNT(?law)",
          "COUNT(?gate)",
          "COUNT(?repair)",
          "COUNT(?receipt)"
        ] do
      assert String.contains?(rq, fragment),
             "closure HAVING no longer tracks #{fragment}"
    end
  end

  test "repository profile declares runtime role and standards authority" do
    text = File.read!(@ttl)

    assert text =~ ~r/<urn:sa2a:repo:ash_a2a>\s+a\s+sa2a:RepositoryProfile/
    assert text =~ ~s[sa2a:role "runtime"]
    assert text =~ "engineering-standards/tree/main/semantic/sa2a-diataxis"
  end

  describe "COURT-02: RFC-BCR-0001 Core + Amendment A2 EHT Capacity Membrane (W-C2)" do
    alias AshA2A.Sovereign.{BcrEhtMembrane, ReceiptSeal}

    @bcr_hmac_key "c16-bcr-phase0-test-key-32-bytes!"

    defp pinned_bcr_ctx do
      %{
        pinned_vocab_ni: ReceiptSeal.ni_sha512("bcr-public-tbox-pin-v1"),
        current_epoch_seq: 0,
        prev_receipt_ni: nil
      }
    end

    defp valid_bcr_tx(ctx, overrides \\ %{}) do
      Map.merge(
        %{
          predicate_iris: ["http://www.w3.org/ns/prov#wasDerivedFrom", "urn:oid:2.999.bcr.transition"],
          loaded_vocab_ni: ctx.pinned_vocab_ni,
          proposed_epoch_seq: ctx.current_epoch_seq + 1,
          digest_alg: "SHA-512",
          sig_alg: "ML-DSA-87",
          earl_outcome: :passed,
          earl_admission: %{
            earl_outcome: :passed,
            proof_digest: "sha512:" <> (:crypto.hash(:sha512, "bcr-earl-admission-v1") |> Base.encode16(case: :lower))
          },
          sovereign_delta_source: "urn:oid:2.999.1.1",
          live_r2rml_verified: true,
          legacy_attachment_indicator: false,
          detachment_attestation_valid: true,
          outbound_dossier_requested: true,
          pull_or_warm_intro_verified: true,
          equal_business_stature_points: 4,
          declared_license: "urn:oid:2.999.lic.P28SIL_V3",
          custody_balance_minor_units: 0,
          pricing_model: :flat_capability_lease,
          powl_acyclic: true,
          has_settlement_timeout_rollback: true,
          metering_denominator: 10_000,
          shadow_contains_non_public_pii: false,
          dossier_contains_compartment_internal: false,
          artifact_tag: "sovereign-capability-lease",
          settlement_raw_artifact_anchored: true,
          settled_amount_minor_units: 500_000,
          agreed_fee_minor_units: 500_000
        },
        overrides
      )
    end

    defp valid_eht_assay(overrides \\ %{}) do
      stations = [
        %{id: :s1, station_oid: "urn:oid:2.999.eht.station.StatutoryRegistry", authority_root: "urn:oid:2.999.auth.DE_SOS"},
        %{id: :s2, station_oid: "urn:oid:2.999.eht.station.RegulatoryDisclosure", authority_root: "urn:oid:2.999.auth.SEC_EDGAR"},
        %{id: :s3, station_oid: "urn:oid:2.999.eht.station.JudicialDocket", authority_root: "urn:oid:2.999.auth.PACER"},
        %{id: :s4, station_oid: "urn:oid:2.999.eht.station.GovernanceNetwork", authority_root: "urn:oid:2.999.auth.GLEIF"}
      ]

      baselines = %{
        {:s1, :s2} => %{phi: 120, v: 60},
        {:s2, :s3} => %{phi: 80, v: 45},
        {:s3, :s1} => %{phi: -195, v: 55},
        {:s1, :s4} => %{phi: 50, v: 40},
        {:s2, :s4} => %{phi: -70, v: 50},
        {:s3, :s4} => %{phi: -150, v: 50}
      }

      Map.merge(
        %{
          stations: stations,
          baselines: baselines,
          triangles: [{:s1, :s2, :s3}, {:s1, :s2, :s4}],
          quadrangles: [{:s1, :s2, :s3, :s4}],
          b_total_min_per_week: 3000,
          u_gap_min_per_week: 120,
          delta_e_cutover_min_per_week: 360,
          base_entity_mass_min_per_week: 900,
          epoch_seq: 1
        },
        overrides
      )
    end

    test "admits valid core BCR transition and seals non-sovereign 4-station EHT escape-velocity assay" do
      ctx = pinned_bcr_ctx()
      assert {:ok, bcr_receipt} = BcrEhtMembrane.admit_bcr_transition(valid_bcr_tx(ctx), ctx, key: @bcr_hmac_key)
      assert bcr_receipt["domain_separator"] == "RFC-BCR-0001|RECEIPT|v1|"
      assert bcr_receipt["receipt_profile"] == "SHA-512-CHAIN-PHASE0"
      assert bcr_receipt["sovereign_authority"] == true
      assert :ok = ReceiptSeal.verify_receipt(bcr_receipt, sovereign_only: true, key: @bcr_hmac_key)

      assert {:ok, assay_res} = BcrEhtMembrane.evaluate_eht_capacity(valid_eht_assay(), key: @bcr_hmac_key)
      assert assay_res.classification == :escape_velocity_eligible
      assert assay_res.sovereign_authority == false
      assert assay_res.receipt["domain_separator"] == "RFC-BCR-0001-A2|SHADOW-CAPACITY|v1|"
      assert assay_res.receipt["sovereign_authority"] == false
      assert :ok = ReceiptSeal.verify_receipt(assay_res.receipt, sovereign_only: false, key: @bcr_hmac_key)

      # Verify zero B-9 / A1 V-TAS codes registered in W-C2
      for sym <- ["BCR-E006", "BCR-E007", "BCR-E008", "BCR-E010", "BCR-E012", "BCR-E022", "BCR-E023", "BCR-E024", "BCR-E025"] do
        assert {:ok, {_atom, _class}} = ReceiptSeal.classify_code(sym)
      end

      for deferred <- ["BCR-E016", "BCR-E017", "BCR-E018", "BCR-E019", "BCR-E020", "BCR-E021"] do
        assert {:error, :unknown_symbolic_code} = ReceiptSeal.classify_code(deferred)
      end
    end

    test "EHT closure invariants are strictly 0-delta under 10x station amplitude gain and +1777 phase shift" do
      base = valid_eht_assay()
      {:ok, res_base} = BcrEhtMembrane.evaluate_eht_capacity(base, key: @bcr_hmac_key)

      # Perturb station :s2 amplitude by 10x and phase by +1777 ticks on every incident baseline
      perturbed_baselines =
        Map.new(base.baselines, fn {{a, b}, %{phi: phi, v: v}} ->
          v2 = if a == :s2 or b == :s2, do: v * 10, else: v

          phi2 =
            cond do
              a == :s2 -> phi + 1777
              b == :s2 -> phi - 1777
              true -> phi
            end

          {{a, b}, %{phi: phi2, v: v2}}
        end)

      {:ok, res_pert} = BcrEhtMembrane.evaluate_eht_capacity(%{base | baselines: perturbed_baselines}, key: @bcr_hmac_key)

      assert res_pert.closure_phases == res_base.closure_phases
      assert res_pert.closure_amplitudes == res_base.closure_amplitudes
      assert Enum.at(res_pert.closure_amplitudes, 0) == Enum.at(res_base.closure_amplitudes, 0)
      assert res_pert.eta_min_bps == res_base.eta_min_bps
      assert res_pert.eta_max_bps == res_base.eta_max_bps
    end

    test "RED WITNESS RW-BCR-06/07/08/10/12: core BCR bulkheads reject shadow write, 3/4 stature, cold outbound, custody, and floats" do
      ctx = pinned_bcr_ctx()

      # RW-BCR-06: G_shadow -> O*_E contamination
      assert {:error, :bcr_e006} =
               BcrEhtMembrane.admit_bcr_transition(valid_bcr_tx(ctx, %{sovereign_delta_source: "urn:oid:2.999.2.1"}), ctx)

      # RW-BCR-07: 3/4 Equal Business Stature parks as ATTACHED_PARKED
      assert {:error, :bcr_e007, %{disposition: :attached_parked, stature_points: 3}} =
               BcrEhtMembrane.admit_bcr_transition(
                 valid_bcr_tx(ctx, %{outbound_dossier_requested: false, equal_business_stature_points: 3}),
                 ctx
               )

      # RW-BCR-08: cold outbound without verified pull/warm-intro
      assert {:error, :bcr_e008} =
               BcrEhtMembrane.admit_bcr_transition(valid_bcr_tx(ctx, %{pull_or_warm_intro_verified: false}), ctx)

      # RW-BCR-10: non-zero custody or non-flat lease
      assert {:error, :bcr_e010} =
               BcrEhtMembrane.admit_bcr_transition(valid_bcr_tx(ctx, %{custody_balance_minor_units: 1}), ctx)

      # RW-BCR-12: IEEE-754 float rejected
      assert {:error, :bcr_e012} =
               BcrEhtMembrane.admit_bcr_transition(valid_bcr_tx(ctx, %{agreed_fee_minor_units: 5000.0}), ctx)
    end

    test "RED WITNESS RW-BCR-22/23/24/25: EHT rejects HORIZON_TRAPPED, <4/shared authority, gap dishonesty/B_total>3600, and shadow promotion" do
      # RW-BCR-22: HORIZON_TRAPPED when free bandwidth < delta_e without independent turnaround
      assert {:error, :bcr_e022, %{classification: :horizon_trapped}} =
               BcrEhtMembrane.evaluate_eht_capacity(
                 valid_eht_assay(%{base_entity_mass_min_per_week: 2800, b_total_min_per_week: 3000})
               )

      # RW-BCR-23: duplicate authority_root across stations (insufficient independent authorities)
      dup_stations = [
        %{id: :s1, station_oid: "urn:oid:2.999.eht.station.StatutoryRegistry", authority_root: "urn:oid:2.999.auth.SAME"},
        %{id: :s2, station_oid: "urn:oid:2.999.eht.station.RegulatoryDisclosure", authority_root: "urn:oid:2.999.auth.SAME"},
        %{id: :s3, station_oid: "urn:oid:2.999.eht.station.JudicialDocket", authority_root: "urn:oid:2.999.auth.PACER"},
        %{id: :s4, station_oid: "urn:oid:2.999.eht.station.GovernanceNetwork", authority_root: "urn:oid:2.999.auth.GLEIF"}
      ]

      assert {:error, :bcr_e023, _} = BcrEhtMembrane.evaluate_eht_capacity(valid_eht_assay(%{stations: dup_stations}))

      # RW-BCR-24: B_total > 3600 or U_gap == 0 when baselines are missing
      assert {:error, :bcr_e024, _} = BcrEhtMembrane.evaluate_eht_capacity(valid_eht_assay(%{b_total_min_per_week: 3601}))

      missing_bl = Map.delete(valid_eht_assay().baselines, {:s3, :s4})
      assert {:error, :bcr_e024, _} =
               BcrEhtMembrane.evaluate_eht_capacity(valid_eht_assay(%{baselines: missing_bl, u_gap_min_per_week: 0}))

      # RW-BCR-25: SHADOW-CAPACITY receipt refused from sovereign admission & sovereign_only verify
      {:ok, %{receipt: shadow_receipt}} = BcrEhtMembrane.evaluate_eht_capacity(valid_eht_assay(), key: @bcr_hmac_key)
      assert {:error, :bcr_e025} =
               BcrEhtMembrane.admit_sovereign_from_shadow(shadow_receipt, %{
                 equal_business_stature_points: 4,
                 pull_or_warm_intro_verified: true
               })

      assert {:error, :bcr_e025} =
               BcrEhtMembrane.admit_sovereign_from_shadow(%{}, %{
                 equal_business_stature_points: 4,
                 pull_or_warm_intro_verified: true
               })

      assert {:error, :non_sovereign_domain_separator} =
               ReceiptSeal.verify_receipt(shadow_receipt, sovereign_only: true, key: @bcr_hmac_key)
    end
  end
end
