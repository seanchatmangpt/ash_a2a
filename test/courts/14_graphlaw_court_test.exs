# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.GraphLawCourtTest do
  @moduledoc """
  Court 14: AshA2A.GraphLaw admission, SHACL and law-package refusals.

  Real collaborators only: the vendored `graphlaw.wasm`, a real `node`
  subprocess, the in-BEAM Wasmex host, real files in a per-test tmp dir. If
  the engine, node, or the vendored artifact is absent this court FAILS
  loudly (setup assertions); it never skips.

  Refusal vectors are table-driven: each row is `{label, expected_code, fun}`
  and the court asserts the concrete typed code plus unchanged state (the
  vendored artifact bytes and the tmp dir are untouched).

  Constructible tokens covered: manifest_not_found, manifest_non_json,
  manifest_unknown_schema, digest_mismatch, graphlaw_repo_not_found,
  cargo_not_found, wasm_not_found, host_failed,
  graphlaw_wasm_not_found, graphlaw_wasm_missing, graphlaw_engine_error,
  graphlaw_non_json_result, graphlaw_dialect_missing,
  graphlaw_report_malformed, graphlaw_arity_mismatch,
  graphlaw_unsupported_function, graphlaw_host_executable_not_found,
  graphlaw_host_not_built, graphlaw_wasm_digest_mismatch,
  graphlaw_wasm_invalid.

  Skipped (need a mutated engine/host or non-wasm collaborators, not
  reachable through a public entry point of the listed modules):
  graphlaw_call_failed, graphlaw_saturated, graphlaw_import_surface_mismatch
  (needs a foreign-import wasm build), timeout (needs a wedged host),
  and the non-GraphLaw tokens (grant_standing, law_without_standing,
  hook_in_rule_document, refused_*, sa2a_replay_*, semantic_mapping_*,
  shacl_*, bench/ungrounded tokens), which belong to other subsystems.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Courts.Fixtures.GraphLaw, as: Fx
  alias AshA2A.GraphLaw
  alias AshA2A.GraphLaw.EngineLoad
  alias AshA2A.GraphLaw.Manifest
  alias AshA2A.GraphLaw.RuntimeB
  alias AshA2A.GraphLaw.Vendor
  alias AshA2A.GraphLaw.Wasm
  alias AshA2A.GraphLaw.WasmHost
  alias AshA2A.GraphLaw.WasmexSession
  alias AshA2A.GraphLaw.WasmtimeRuntime

  @moduletag :tmp_dir

  # One real in-BEAM engine session, opened once and shared read-only: the wasm
  # compile is the dominant cost, so per-test opens would dwarf the assertions.
  setup_all do
    assert :ok = Wasm.availability()
    assert {:ok, %{session: session, wasm_digest: digest}} = WasmexSession.open()
    on_exit(fn -> WasmexSession.close(session) end)
    {:ok, shared_session: session, shared_digest: digest}
  end

  setup %{tmp_dir: tmp} do
    node = System.find_executable("node")
    assert node, "court 14 requires a real `node` executable on PATH (no skip, no fake)"

    assert File.regular?(GraphLaw.wasm_path()),
           "vendored GraphLaw wasm missing at #{GraphLaw.wasm_path()}"

    assert :ok = Wasm.availability()

    real_bytes = File.read!(GraphLaw.wasm_path())
    {:ok, tmp: tmp, node: node, real_bytes: real_bytes}
  end

  defp code({:error, %{code: c}}), do: c
  defp code({:ok, _}), do: :ok_unexpected
  defp code(:ok), do: :ok_unexpected
  defp code(other), do: {:unexpected_shape, other}

  defp vectors(%{tmp: tmp, node: node}) do
    missing = Path.join(tmp, "absent/none")
    garbage = Fx.write!(tmp, "garbage.wasm", "not wasm at all")
    garbage_sha = Fx.sha256_hex("not wasm at all")
    empty_dir = Path.join(tmp, "empty")
    File.mkdir_p!(empty_dir)

    non_json = Fx.write!(tmp, "non_json.json", "this is { not json")
    json_array = Fx.write!(tmp, "array.json", "[1,2,3]")
    other_schema = Fx.write!(tmp, "other.json", ~s({"schema":"somebody.else/v9"}))
    no_schema = Fx.write!(tmp, "noschema.json", ~s({"artifact":{}}))

    tampered = Fx.write!(tmp, "tampered.bin", "abd")
    claim = Fx.manifest_for("abc")

    [
      {"manifest absent", :manifest_not_found, fn -> Manifest.read(missing) end},
      {"manifest non-json", :manifest_non_json, fn -> Manifest.read(non_json) end},
      {"manifest json array", :manifest_non_json, fn -> Manifest.read(json_array) end},
      {"manifest foreign schema", :manifest_unknown_schema, fn -> Manifest.read(other_schema) end},
      {"manifest no schema", :manifest_unknown_schema, fn -> Manifest.read(no_schema) end},
      {"digest artifact absent", :artifact_not_found,
       fn -> Manifest.verify_digests(claim, missing) end},
      {"digest one byte tampered", :digest_mismatch,
       fn -> Manifest.verify_digests(claim, tampered) end},
      {"graphlaw absent (explicit)", :graphlaw_repo_not_found,
       fn -> Vendor.locate_graphlaw(graphlaw: missing) end},
      {"graphlaw absent (env map)", :graphlaw_repo_not_found,
       fn -> Vendor.locate_graphlaw(env: %{"GRAPHLAW_ROOT" => missing}) end},
      {"cargo absent", :cargo_not_found,
       fn -> Vendor.build(tmp, cargo: "ash-a2a-court14-no-such-cargo") end},
      {"install unreadable artifact", :artifact_not_found,
       fn -> Vendor.install(missing, %{}, %{}, dest_dir: Path.join(tmp, "dest")) end},
      {"host: node absent", :node_not_available,
       fn -> WasmHost.run([], node: "ash-a2a-court14-no-such-node") end},
      {"host: wasm absent", :wasm_not_found, fn -> WasmHost.run([], wasm_path: missing) end},
      {"host: host script absent", :host_not_found,
       fn -> WasmHost.run([], host_path: missing) end},
      {"host: garbage wasm", :host_failed,
       fn ->
         WasmHost.run([%{fn: "graphlaw_version", args: []}], wasm_path: garbage, tmp_dir: tmp)
       end},
      {"probe: fixtures absent", :fixture_not_found,
       fn -> WasmHost.probe(fixtures_dir: empty_dir) end},
      {"resolve wasm path absent", :graphlaw_wasm_missing,
       fn -> GraphLaw.resolve_wasm_path(wasm_path: missing) end},
      {"fence: out of corpus", :graphlaw_out_of_corpus,
       fn -> GraphLaw.fence("court14_not_an_export") end},
      {"wasm availability absent", :graphlaw_wasm_not_found,
       fn -> Wasm.availability(wasm_path: missing) end},
      {"wasm batch absent", :graphlaw_wasm_not_found,
       fn -> Wasm.batch([{:graphlaw_version, []}], wasm_path: missing) end},
      {"engine error object", :graphlaw_engine_error,
       fn -> Wasm.decode_json(~s({"error":"boom"})) end},
      {"engine non-json", :graphlaw_non_json_result, fn -> Wasm.decode_json("not json") end},
      {"engine non-object json", :graphlaw_unexpected_result, fn -> Wasm.decode_json("[1]") end},
      {"dialect malformed report", :graphlaw_report_malformed, fn -> Wasm.dialect(%{}, "SHACL") end},
      {"dialect missing", :graphlaw_dialect_missing,
       fn -> Wasm.dialect(%{"dialects" => []}, "SHACL") end},
      {"runtime B: no executable", :graphlaw_host_executable_not_found,
       fn -> RuntimeB.available?(executable: missing) end},
      {"runtime B: script absent", :graphlaw_host_script_not_found,
       fn -> RuntimeB.available?(executable: node, host_script: missing) end},
      {"runtime B: wasm absent", :graphlaw_wasm_not_found,
       fn -> RuntimeB.available?(executable: node, wasm_path: missing) end},
      {"runtime B: arity", :graphlaw_arity_mismatch,
       fn -> RuntimeB.call(%{}, :graph_hash, []) end},
      {"wasmtime: binary not built", :graphlaw_host_not_built,
       fn -> WasmtimeRuntime.available?(binary_path: missing) end},
      {"wasmtime: wasm absent", :graphlaw_wasm_missing,
       fn -> WasmtimeRuntime.available?(binary_path: node, wasm_path: missing) end},
      {"wasmtime: digest of absent wasm", :graphlaw_wasm_missing,
       fn -> WasmtimeRuntime.wasm_digest(wasm_path: missing) end},
      {"wasmtime: unsupported fn", :graphlaw_unsupported_function,
       fn -> WasmtimeRuntime.call(%{opts: [], history: self()}, :not_an_export, []) end},
      {"wasmtime: arity", :graphlaw_arity_mismatch,
       fn -> WasmtimeRuntime.call(%{opts: [], history: self()}, :validate_all, ["x"]) end},
      {"wasmex: wasm absent", :graphlaw_wasm_not_found,
       fn -> WasmexSession.available?(wasm_path: missing) end},
      {"wasmex: arity", :graphlaw_arity_mismatch,
       fn -> WasmexSession.call(%{}, :run_hooks, ["only-one"]) end},
      {"wasmex: pin mismatch", :graphlaw_wasm_digest_mismatch,
       fn -> WasmexSession.open(expected_sha256: String.duplicate("0", 64)) end},
      {"wasmex: garbage module", :graphlaw_wasm_invalid,
       fn -> WasmexSession.open(wasm_path: garbage, expected_sha256: garbage_sha) end}
    ]
  end

  test "refusal vector table: concrete codes, artifact and tmp state unchanged", ctx do
    before_sha = Fx.sha256_hex(ctx.real_bytes)
    rows = vectors(ctx)
    assert length(rows) == 38

    results = for {label, expected, fun} <- rows, do: {label, expected, code(fun.())}
    assert length(results) == 38

    failures = for {label, expected, got} <- results, got != expected, do: {label, expected, got}
    assert failures == []

    unexpected =
      for {label, _expected, got} <- results,
          got == :ok_unexpected or match?({:unexpected_shape, _}, got),
          do: {label, got}

    assert unexpected == []

    assert Fx.sha256_hex(File.read!(GraphLaw.wasm_path())) == before_sha
    assert before_sha == EngineLoad.pinned_sha256()
    refute File.exists?(Path.join(ctx.tmp, "dest/graphlaw.wasm"))
  end

  test "RED WITNESS: a one-byte-tampered engine is refused while the real one is admitted", ctx do
    tampered_bytes = Fx.flip_last_byte(ctx.real_bytes)
    refute tampered_bytes == ctx.real_bytes
    tampered = Fx.write!(ctx.tmp, "tampered.wasm", tampered_bytes)

    # A structurally valid tamper: a trailing custom section (id 0, size 2,
    # name "x") compiles, so only the pin can refuse it.
    valid_tamper_bytes = ctx.real_bytes <> <<0, 2, 1, ?x>>
    valid_tamper = Fx.write!(ctx.tmp, "valid_tamper.wasm", valid_tamper_bytes)
    claim = Fx.manifest_for(ctx.real_bytes)
    real = Fx.write!(ctx.tmp, "real.wasm", ctx.real_bytes)

    # control: the untampered bytes verify against their own claim
    assert {:ok, %{sha256_match: true}} = Manifest.verify_digests(claim, real)

    # witness: one flipped byte is refused with the concrete token
    assert {:error, %{code: :digest_mismatch, sha256_match: false}} =
             Manifest.verify_digests(claim, tampered)

    # the in-BEAM host never yields a session for the tampered bytes
    assert {:error, %{code: :graphlaw_wasm_digest_mismatch}} =
             WasmexSession.open(
               wasm_path: valid_tamper,
               expected_sha256: EngineLoad.pinned_sha256()
             )

    # a byte-flipped engine never yields a session either (invalid or mismatch)
    assert {:error, %{code: flipped_code}} =
             WasmexSession.open(wasm_path: tampered, expected_sha256: EngineLoad.pinned_sha256())

    assert flipped_code in [:graphlaw_wasm_invalid, :graphlaw_wasm_digest_mismatch]

    # and the real artifact still opens, pinned, and answers canonical SHA-512
    assert ctx.shared_digest == EngineLoad.pinned_sha256()
    assert {:ok, Fx.base_sha512()} == WasmexSession.call(ctx.shared_session, :graph_hash, [Fx.base_ttl()])
    assert {:error, %{code: :graphlaw_unknown_function}} =
             WasmexSession.call(ctx.shared_session, :legacy_unknown_hash, ["abc"])
  end

  test "manifest: committed manifest is readable and its digests match the artifact" do
    assert {:ok, manifest} = Manifest.read()
    assert manifest["schema"] == Manifest.schema()

    assert {:ok, %{sha256_match: true, bytes_actual: bytes}} =
             Manifest.verify_digests(manifest, GraphLaw.wasm_path())

    assert bytes == manifest["artifact"]["bytes"]
    assert manifest["artifact"]["sha256"] == EngineLoad.pinned_sha256()
  end

  test "manifest: write! stamps a content digest that excludes itself and is key-order stable",
       %{tmp: tmp} do
    a = %{"schema" => Manifest.schema(), "z" => 1, "a" => %{"y" => [2, 1], "b" => nil}}
    b = %{"a" => %{"b" => nil, "y" => [2, 1]}, "z" => 1, "schema" => Manifest.schema()}

    assert Manifest.canonical_json(a) == Manifest.canonical_json(b)
    assert Manifest.content_digest(a) == Manifest.content_digest(b)

    path = Path.join(tmp, "out/MANIFEST.json")
    assert :ok = Manifest.write!(a, path)
    assert {:ok, written} = Manifest.read(path)
    assert written["content_digest"] == Manifest.content_digest(a)
    assert Manifest.content_digest(written) == written["content_digest"]
  end

  test "wasm engine (real): version, SHA-512 canonical hash, SHACL verdicts" do
    assert {:ok, version} = Wasm.version()
    assert version == "26.12.29"

    assert {:ok, base} = Wasm.graph_hash(Fx.base_ttl())
    assert base == Fx.base_sha512()
    assert {:ok, same} = Wasm.graph_hash(Fx.relabelled_reordered_ttl())
    assert {:ok, other} = Wasm.graph_hash(Fx.different_ttl())
    assert base == same
    refute base == other

    assert {:ok, ok_report} = Wasm.validate_all(Fx.conforming_ttl(), "", Fx.shapes_ttl(), "", "")
    assert {:ok, %{"status" => "ADMITTED"}} = Wasm.dialect(ok_report, "SHACL")

    assert {:ok, bad_report} = Wasm.validate_all(Fx.violating_ttl(), "", Fx.shapes_ttl(), "", "")
    assert {:ok, %{"status" => "REFUSED", "triples_out" => n}} = Wasm.dialect(bad_report, "SHACL")
    assert n >= 1

    # no shapes supplied: undetermined, never a pass
    assert {:ok, bare} = Wasm.validate_all(Fx.base_ttl(), "", "", "", "")
    assert {:ok, %{"status" => "UNSUPPORTED"}} = Wasm.dialect(bare, "SHACL")
    assert {:ok, %{"status" => "PROFILE_NOT_ADMITTED"}} = Wasm.dialect(bare, "OWL_RL")
    assert {:error, %{code: :graphlaw_dialect_missing}} = Wasm.dialect(bare, "NO_SUCH")
  end

  test "wasm engine (real): denial witness separates a parsed graph from junk" do
    witness = Fx.denial_witness()

    assert {:ok, real} = Wasm.validate_all(Fx.base_ttl() <> witness, "", "", "", "")
    assert {:ok, %{"status" => "REFUSED"}} = Wasm.dialect(real, "N3_DENIAL")

    # Canonical WASI graphlaw.wasm fails closed on malformed Turtle syntax.
    assert {:error, %{code: :graphlaw_engine_error}} =
             Wasm.validate_all("this is not turtle <<<" <> witness, "", "", "", "")

    assert {:ok, %{"status" => "ADMITTED"} = hooks} = Wasm.run_hooks(Fx.base_ttl(), Fx.event_ttl())
    assert Map.has_key?(hooks, "verdicts")
  end

  test "wasm node transport agrees with in-BEAM host and leaves no request files", %{tmp: tmp} do
    run_dir = Path.join(tmp, "node_requests")
    File.mkdir_p!(run_dir)
    calls = [{:graphlaw_version, []}, {:graph_hash, [Fx.base_ttl()]}]

    assert {:ok, via_node} = Wasm.batch(calls, transport: :node, tmp_dir: run_dir)
    assert {:ok, via_default} = Wasm.batch(calls)
    assert [ver, hash] = via_node
    assert ver == "26.12.29"
    assert hash == Fx.base_sha512()
    assert via_node == via_default
    assert File.ls!(run_dir) == []
  end

  test "wasm host probe executes the vendored artifact and judges it acceptable" do
    assert {:ok, probe} = WasmHost.probe()
    assert WasmHost.probe_acceptable?(probe)
    assert WasmHost.probe_failures(probe) == []
    assert probe.graph_hash_base == Fx.base_sha512()

    broken = %{probe | canonical_order_invariant: false, distinct_graph_distinct_hash: false}
    refute WasmHost.probe_acceptable?(broken)
    assert length(WasmHost.probe_failures(broken)) == 2
  end

  test "runtime B: real out-of-BEAM host session answers canonical SHA-512 and closes" do
    assert :ok = RuntimeB.available?()
    assert {:ok, %{session: session, wasm_digest: digest}} = RuntimeB.open()
    assert is_binary(digest) and digest != ""
    assert {:ok, Fx.base_sha512()} == RuntimeB.call(session, :graph_hash, [Fx.base_ttl()])
    assert :ok = RuntimeB.close(session)
  end

  test "RW-M6b: DigestCanon rejects non-SHA-512 digest encodings fail-closed" do
    alias AshA2A.Genesis.DigestCanon

    assert {:error, {:malformed_digest, _}} = DigestCanon.decode("sha256:" <> String.duplicate("a", 64))
    assert {:error, {:malformed_digest, _}} = DigestCanon.decode(String.duplicate("a", 64))
    assert {:error, {:malformed_digest, _}} = DigestCanon.decode("md5:d41d8cd98f00b204e9800998ecf8427e")
  end

  test "vendor: crate_version reads a real Cargo.toml and is nil when absent", %{tmp: tmp} do
    Fx.write!(Path.join(tmp, "crates/x"), "Cargo.toml", "[package]\nname = \"x\"\nversion = \"1.2.3\"\n")
    assert Vendor.crate_version(tmp, "crates/x") == "1.2.3"
    assert Vendor.crate_version(tmp, "crates/none") == nil
    assert Vendor.crate_version(nil, "crates/x") == nil
  end
end
