# Mix Tasks Reference

All tasks live in `lib/mix/tasks/` (27 files, 27 tasks, each listed below).
Run `mix help <task>` for full flags.

## Installer

| Task | Purpose |
| --- | --- |
| `mix ash_a2a.install` | Igniter task wiring the `AshA2A` extension into a project (merges into an existing `extensions:` list). Also available as `mix igniter.install ash_a2a`. |

## CI gates

These are the repo's own regression gates (run by or alongside
`.github/workflows/ci.yml` via `mix test`):

| Task | Shortdoc |
| --- | --- |
| `mix ash_a2a.verify_architecture` | Runs real, executable architecture-invariant checks (CI gate) — capability-index derivability, unknown-consequence refusal, change-requires-authority, fingerprint invariants, sole-DO fence, semantic gates. |
| `mix ash_a2a.verify_adapters` | Runs the cross-adapter 'no ambient DO' regression guard (CI gate). |
| `mix ash_a2a.verify_conformance` | Runs the real RFC-SA2A-001 conformance profile checks (CI gate). |
| `mix ash_a2a.verify_graphlaw` | Verifies the committed GraphLaw wasm law package against its manifest (CI-suitable). |
| `mix ash_a2a.gen.skill` | Generates an AshA2A skill declaration inside an Ash.Resource (Igniter; falls back to manual instructions without Igniter). |
| `mix ash_a2a.soak_test` | Runs high-scale capability cross-product soak test (ash_a2a × ash_pplan). |

## Conformance & courts

| Task | Shortdoc |
| --- | --- |
| `mix ash_a2a.sa2a_conformance` | Runs the SA2A portable semantic execution conformance court (dual real runtimes over `priv/sa2a_conformance/`). |
| `mix ash_a2a.v1_conformance_report` | Runs every A2A v1.0 conformance court plus the v1.1 court list and emits a machine-readable JSON verdict report. The v1.1 list is `v1_1_courts/0` (x1-x5, v1_1_codec, v2-v14 generation/live files, b3_v11_courts, t1_downgrade_wire; 60 court files by census, 39 glob + 21 v1.1; real subprocesses, missing file = FAIL; `--out`/`--only`; a report not a gate — always exits 0; NOT the official A2A TCK). |
| `mix ash_a2a.eval` | Runs a golden-dataset skill eval suite against a live agent and emits a scored JSON report (per-case verdicts, aggregate pass rate, latency percentiles) — every case is a real `message/send` over the real transport. One step past the v1.0 conformance runner: conformance proves the agent speaks the protocol; evaluation asks whether the agent is good at its skills (`--suite`/`--url`/`--save-baseline`; see `mix help ash_a2a.eval`). |
| `mix ash_a2a.pplan_courts` | One-command runner for the ash_pplan integration courts (tag: :pplan_court): discovers ExUnit files tagged `:pplan_court` under `test/`, runs `mix test` with that filter, and writes `receipts/pplan-courts-<date>.md` with a Standing line and per-file exits. A court that fails to compile exits nonzero; zero discovered courts is reported `UNVERIFIED`, not a pass. `--only TAG`, `--with-oracle`, `--ash-pplan-path PATH`. |
| `mix ash_a2a.chicago` | Runs the RFC-SA2A-002 Chicago conformance court. |
| `mix ash_a2a.chicago.bench` | Runs the RFC-SA2A-002 benchmarks (all 10 categories, B1-B10) in one invocation (`--only B1,B9`-style selection, iterations/warmup/out flags; results are content-addressed). Since 2026-09-18 the seven newer benchmark modules (B2, B3, B4, B6, B7, B8, B10) are wired into the run-all dispatch, no longer standalone. |
| `mix ash_a2a.chicago.mutate` | Runs the RFC-SA2A-002 §22/§97 anti-vacuity mutation catalog. |
| `mix ash_a2a.chicago.pin_court_manifest` | Rebuilds `priv/sa2a/chicago_court_manifest.json` from the compiled courts. |
| `mix ash_a2a.sa2a.pin_root_manifest` | Rebuilds `priv/sa2a/root_manifest.json` from the real conformance corpus. |
| `mix ash_a2a.c2.court` | Runs the RFC-SA2A-006 s26 C2 compromise court against the real `authority_service` and `actuator` OS processes — plays an attacker controlling the control-plane node and judges every attack from the actuator's hash-chained effect ledger. `--n` repetitions, `--only` attack selection, `--no-mutation` skips the mutation court; tagged `:c2_court` (`:serial`, `:serial_solo`). See [C2 compromise court](c2-compromise-court.md). |

## Tooling

| Task | Shortdoc |
| --- | --- |
| `mix ash_a2a.vendor_graphlaw` | Rebuilds, executes, and vendors the GraphLaw wasm law package into `priv/graphlaw` (needs the praxis checkout and `wasm-pack`; dev tooling only). |
| `mix ash_a2a.standing_ref` | Prints the newest SHA with a durable court receipt at a given standing (`--court sa2a --standing CONFORMANT`), so consumers pin that exact SHA as a git `ref:` instead of a version number. See `AshA2A.StandingRef`. |
| `mix ash_a2a.standing_receipt.revision` | Append a receipt-revision event to the standing-receipt hash chain (`<doc>.chain.jsonl`) and prints the new chain head (`CHAIN_HEAD:<hex>`); `--in`/`--chain`; exits 1 (REFUSED) on an unreadable doc or broken chain. |
| `mix ash_a2a.standing_receipt.verify` | Verify a standing-receipt attestation (payload digest + Ed25519 via graphlaw-attest) in stages: the payload SHA-256 must match, the signature is verified with `--trusted-key` (`BLOCKED:graphlaw-attest-absent` if the binary is absent — never faked), and when `<doc>.chain.jsonl` exists the revision chain fold is recomputed. `--in`/`--attestation`/`--trusted-key`. |
| `mix ash_a2a.doctor` | Diagnoses the A2A wiring of this application — prints findings about the compiled domains and resources and exits non-zero on any error (`--strict` makes warnings fatal, `--json`, repeatable `--domain`). See `docs/how-to/run-doctor.md`. |
| `mix ash_a2a.receipts.verify` | Verify receipt hashes, cited tests, standing and run-log consistency for Markdown receipts (default `receipts/**/*.md` and `docs/archive/jira-releases/*/RECEIPT.md`); read-only, `--root`/`--git`, exits non-zero on any error-severity finding. See `docs/how-to/verify-receipts.md`. |
| `mix ash_a2a.mcp` | Serves an AshA2A domain over MCP stdio. |
| `mix ash_a2a.self_card` | Generate ash_a2a's own A2A agent card from its shipped protocol surface (`--output PATH`, `--url URL`; writes `priv/sa2a/self-agent-card.json`). |
| `scripts/tck_assert.py` (not a mix task) | Gates an a2a-tck `compatibility.json`: fails on a failed MUST, and with `--expected-failures scripts/tck_expected_failures.json --tck-sha SHA` tolerates only the listed ids (fails if a listed id starts passing or any unlisted id fails). See [TCK suite](tck-suite.md) and the [unposted upstream issue draft](tck-upstream-issue-draft.md). |
| `mix ash_a2a.sim` | Serve the simulation server, or prove every served surface over the wire (`--prove` runs every probe against real listeners and exits non-zero on a failure; `--json` prints the matrix as JSON; `--parity` runs the A2A v1.1 parity script (`scripts/a2a_v1_1_parity/parity.py`) against the booted server, exits 1 on a failing row except known defects in `docs/reference/a2a-v1-1-parity-findings.md`, and exits 2 if the `scripts/a2a_v1_1_parity/setup.sh` Python venv is missing; `--strict` makes known defects exit 1 too; `--http-port`/`--grpc-port`/`--push-port` pick listen ports, default `0` = free port; see [run the simulation server](../how-to/run-the-simulation-server.md)). |
| `mix ash_a2a.sim.mcp` | Serve the simulation server to an MCP client over stdio or Streamable HTTP (`--http PORT` serves `http://127.0.0.1:PORT/mcp` instead of stdio; `bin/a2a-sim-mcp` is the stdio launcher `.mcp.json` registers; see [control the simulation server over MCP](../how-to/control-the-sim-over-mcp.md)). |
| `mix eds.ledger` | Print the real ERC ledger for this repo — the ERC (Executable Research Claim) receipts written from this project's own test-run evidence. |

## Benchmarks (non-task)

`bench/ash_a2a_bench.exs` is a standalone script (not a mix task):

```sh
mix run bench/ash_a2a_bench.exs
```

It measures dispatch/compile/command-bus paths (p50/p95/p99, 100 timed
iterations) with inline fixtures. The RFC-SA2A-002 suite proper is
`mix ash_a2a.chicago.bench` above.
