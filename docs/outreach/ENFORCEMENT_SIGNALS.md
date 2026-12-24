# AshA2A Enforcement Signals

- **Repo:** `ash_a2a` (`/Users/sac/ash_a2a`)
- **HEAD:** `161154992527c8ac7831e78fe1fb198751c077fc`
- **Standing:** `PARTIAL_ALIVE`
- **Structured payload:** [signals.json](signals.json)

> Scope note: This document summarizes real enforcement mechanisms inspected on disk at the HEAD above. No compile, test, commit, or push was executed while authoring these outreach assets. Standing is `PARTIAL_ALIVE` (not `ALIVE`) because the working tree is dirty and multiple release/live criteria remain open — see [Known Limits](#known-limits).

## Signal Summary

| ID | Kind | Enforcement Surface | Primary Evidence Path |
| --- | --- | --- | --- |
| `SIG-001` | `guard_refusal_band` | Genesis MCP/A2A ingress refusals (`0xE840`, `0xE843`, `0xE844`, `0xE847`) | [ingress.ex](../../lib/genesis/ingress.ex) |
| `SIG-002` | `compile_time_verifier` | Compile-time POWL 2.0 step binding & clean-room membrane (`0xE898`, `0xE864`) | [verify_powl2_action_binding.ex](../../lib/ash_a2a/verifiers/verify_powl2_action_binding.ex) |
| `SIG-003` | `strict_boot_profile` | Fail-closed security profile boot gate & `legacy_compat` quarantine | [boot.ex](../../lib/ash_a2a/security_profile/boot.ex) |
| `SIG-004` | `conformance_runner` | Fail-closed 18-court runner preventing vacuous green runs | [ash_a2a.v1_conformance_report.ex](../../lib/mix/tasks/ash_a2a.v1_conformance_report.ex) |
| `SIG-005` | `task_store_seam` | Single `TaskStore` persistence seam (`:terminal_immutable`, `:stale_generation`) | [task_store.ex](../../lib/ash_a2a/protocol/task_store.ex) |
| `SIG-006` | `zero_disk_config_integrity` | Zero-disk SHA-512 Merkle config loader (RFC-CONFIGSEC-0001) | [merkle_loader.ex](../../lib/ash_a2a/config_sec/merkle_loader.ex) |

## Detailed Signals

### SIG-001 — Genesis MCP/A2A Ingress Refusals (`0xE840` / `0xE843` / `0xE844` / `0xE847`)

- **Evidence:** [lib/genesis/ingress.ex](../../lib/genesis/ingress.ex), [lib/genesis/mcp_pin.ex](../../lib/genesis/mcp_pin.ex), [lib/genesis/mcp_affordance.ex](../../lib/genesis/mcp_affordance.ex), [lib/genesis/a2a_delegation.ex](../../lib/genesis/a2a_delegation.ex), [test/genesis_conformance_test.exs](../../test/genesis_conformance_test.exs)
- **Buyer segment:** `CISO`
- **Buyer context:** AI platform security leads and Elixir/Ash teams exposing MCP tools or delegating across A2A agents.
- **Trigger:** A tool publisher mutates a descriptor after discovery, an agent delegation graph forms a cycle or exceeds depth limits, or a caller presents an altered affordance on a non-terminal or terminal task.
- **Defensible claim:** Pure Elixir ingress checks enforce declared-vs-executed SHA-512 pin equality (`0xE840`, including strict RFC 6920 `ni:///sha-512;` form via `McpPin.validate_ni/1`), delegation DAG acyclicity (`0xE843`), delegation depth bounds defaulting to 8 edges (`0xE844`), and affordance/post-terminal immutability (`0xE847`), returning exact typed `{:error, :"0xE8xx"}` tuples.
- **CTA:** Walk through `lib/genesis/ingress.ex` and `test/genesis_conformance_test.exs` to map your tool-pinning and delegation limits onto typed refusals.

### SIG-002 — Compile-Time POWL 2.0 Action Binding & Clean-Room Membrane (`0xE898` / `0xE864`)

- **Evidence:** [lib/ash_a2a/verifiers/verify_powl2_action_binding.ex](../../lib/ash_a2a/verifiers/verify_powl2_action_binding.ex), [lib/ash_a2a/v27_membrane.ex](../../lib/ash_a2a/v27_membrane.ex), [specs/rfc/PPLAN-SAGA-RFC-0001.md](../../specs/rfc/PPLAN-SAGA-RFC-0001.md)
- **Buyer segment:** `Compliance`
- **Buyer context:** Regulated engineering teams building multi-step agentic workflows on Ash who want misconfigured mutating skills rejected at compile time.
- **Trigger:** A resource exposes a non-`:observe` skill without a `powl2_step`, leaves `:legacy_compat?` enabled, selects legacy wire profiles (`:a2a_v0_3_0`, `:mcp_2025_11_25`), or enables `ash_ai_prompt_loop?`.
- **Defensible claim:** When `enforce_powl2_binding?: true` is set under `saga_membrane`, `Spark.Dsl.Verifier` fails compilation with `DslError` citing `0xE864` (`:legacy_compat?`) or `0xE898` (legacy wire profiles, `ash_ai_prompt_loop?`, unbound mutating skills). At runtime, `AshA2A.V27Membrane` enforces the bijective 8-state A2A v1.0 ↔ 5-state MCP 2026-07-28 projection and refuses conflicting `ni:///sha-512;` idempotency keys (`0xE896`), `G_VAULT` private-triple leaks (`0xE549`), and invalid 4-char GLEIF ELF codes (`0xE885`).
- **CTA:** Review `VerifyPowl2ActionBinding` and `AshA2A.V27Membrane` with your Ash resource owners to decide which mutating skills require build-time step bindings.

### SIG-003 — Fail-Closed Security Profile Boot Gate & `legacy_compat` Quarantine

- **Evidence:** [lib/ash_a2a/security_profile/boot.ex](../../lib/ash_a2a/security_profile/boot.ex), [lib/ash_a2a/security_profile.ex](../../lib/ash_a2a/security_profile.ex), [lib/ash_a2a/sa2a/conformance/profiles.ex](../../lib/ash_a2a/sa2a/conformance/profiles.ex), [test/courts/01_strict_boot_court_test.exs](../../test/courts/01_strict_boot_court_test.exs)
- **Buyer segment:** `CISO`
- **Buyer context:** Staff SREs and AppSec engineers operating Elixir agent services who need missing security config to halt boot rather than log a warning.
- **Trigger:** A deployment omits or weakens the >=32-byte outbox HMAC key, leaves the receipt store in memory, sets volatile tmp paths for claim/outbox stores, drops the authority broker or kill switch class, or configures `:transport_verified_grants_capability`.
- **Defensible claim:** `AshA2A.SecurityProfile` resolves `:security_profile` via `Application.compile_env/3` (preventing runtime env overrides), and `Boot.run!/0` raises `AshA2A.Authority.SecurityPreflight.Error` on strict violations under both `:strict` and `:legacy_compat` (with `:dev_bypass` compiled out of `:prod`). `AshA2A.SA2A.Conformance.Profiles` forces `NOT CONFORMANT` for both `:legacy_compat` and `:dev_bypass`.
- **CTA:** Compare your production config against `lib/ash_a2a/security_profile/boot.ex` and `test/courts/01_strict_boot_court_test.exs` to remove silent fallback flags.

### SIG-004 — Fail-Closed Court Runner Preventing Vacuous Green CI

- **Evidence:** [lib/mix/tasks/ash_a2a.v1_conformance_report.ex](../../lib/mix/tasks/ash_a2a.v1_conformance_report.ex)
- **Buyer segment:** `Compliance`
- **Buyer context:** Engineering leaders and auditors who need machine-readable proof that conformance checks actually executed.
- **Trigger:** A refactor deletes court files, a filter matches zero files, or a test runner exits 0 after running 0 tests.
- **Defensible claim:** `mix ash_a2a.v1_conformance_report` globs all 18 files under `test/courts/*_test.exs` with an empty exclusion list, runs each in a separate OS subprocess (`mix test <file> --include serial`), emits JSON verdicts with per-court exit codes and executed test counts, and raises `REFUSED[v1_conformance_vacuous]` on 0 files/0 tests or `REFUSED[v1_conformance_failed]` on any failure. It does not run or certify the official A2A TCK.
- **CTA:** Run `mix ash_a2a.v1_conformance_report` locally to establish an un-skipped JSON baseline before scoping integration work.

### SIG-005 — Single `TaskStore` Persistence Seam with Terminal Immutability & Strict Generations

- **Evidence:** [lib/ash_a2a/protocol/task_store.ex](../../lib/ash_a2a/protocol/task_store.ex), [test/courts/06_task_store_statemachine_court_test.exs](../../test/courts/06_task_store_statemachine_court_test.exs)
- **Buyer segment:** `Platform`
- **Buyer context:** Distributed-systems engineers building long-running async agents who encounter out-of-order writes or post-terminal mutations.
- **Trigger:** A late retry tries to transition a `:completed`, `:failed`, `:canceled`, or `:rejected` task back to `:working`, or overwrites a newer generation with a lower integer generation.
- **Defensible claim:** `AshA2A.Protocol.TaskStore` specifies the shared write contract across ETS, EKV, and Ash backends (`terminal_immutable?/2` and strict integer-generation monotonicity), returning `{:error, :terminal_immutable}` or `{:error, :stale_generation}` with stored state untouched. Court 06 exercises the ETS and EKV backends against that sequence.
- **CTA:** Check your current agent state store against `AshA2A.Protocol.TaskStore` and Court 06 to confirm stale and post-terminal writes are refused cleanly.

### SIG-006 — Zero-Disk SHA-512 Merkle Config Loader (RFC-CONFIGSEC-0001)

- **Evidence:** [lib/ash_a2a/config_sec/merkle_loader.ex](../../lib/ash_a2a/config_sec/merkle_loader.ex)
- **Buyer segment:** `CISO`
- **Buyer context:** Platform security architects replacing mutable `.env` overrides and unverified runtime TOML files for agent limiters.
- **Trigger:** Ambient env variables, unsealed sidecar paths, or drifted manifest bytes are supplied at boot.
- **Defensible claim:** `AshA2A.ConfigSec.MerkleLoader.load_verified/2` refuses non-empty `:ambient_env` maps or `:sidecar_paths` with `{:error, :configsec_ambient_bypass_refused}`, verifies each manifest via `ggen check seal --manifest <path>` (`{:error, :"0xE811"}` on drift), computes canonical RFC 6920 `ni:///sha-512;` leaf digests and a pairwise SHA-512 Merkle root (`SHA-512-CHAIN-PHASE0` software mode), and returns `disk_octets_written: 0`.
- **CTA:** Inspect `MerkleLoader.load_verified/2` to evaluate whether sealing policy manifests into a SHA-512 Merkle root fits your release pipeline.

## Known Limits

- **Dirty HEAD not re-verified here:** `161154992527c8ac7831e78fe1fb198751c077fc` has uncommitted edits (`lib/ash_a2a/vtas/grammar.ex`, `mix.lock`, `test/courts/03_langsec_wire_quarantine_court_test.exs`, `test/genesis_conformance_test.exs`) plus untracked files. No build or test command was run for this outreach snapshot.
- **Partial standing & missed wall-clock target:** [ASH_A2A_20_AGENT_VERIFICATION_RECEIPT.toml](../../ASH_A2A_20_AGENT_VERIFICATION_RECEIPT.toml) recorded 18 courts / 517 tests passing at parent `bc852d8d` in 6.4–6.7s (missing the 5000ms target). All 7 rows in [docs/ALIVE.md](../ALIVE.md) remain unverified against current HEAD.
- **No official A2A TCK certification:** [docs/reference/conformance-claim.md](../reference/conformance-claim.md) records a historical point-in-time run of 7 FAIL / 92 PASS (26 `not_tested`, 4 `skipped`) at stale pin `263b9cfa` (2026-10-06). `mix ash_a2a.v1_conformance_report` does not execute the official TCK.
- **A2A 1.1 draft provenance:** `SendLiveMessage`, task generations/timeline, `ifGenerationMatch`, and `userArtifacts` implement an opt-in draft extension over vendored protos with no recorded upstream commit SHA and unverified upstream byte equality ([README.md](../../README.md), [a2a-v1-1-conformance.md](../reference/a2a-v1-1-conformance.md)).
- **Unsigned `Authority` bearer struct (`DIV-A2A-06`):** [docs/divergences.md](../divergences.md) documents that `AshA2A.Authority` is an unsigned in-process bearer struct in `Authority.Broker.verify/2`, and the former forgery court was deleted in `bc852d8d`.
- **Remaining `legacy_compat` footprint:** 13 files under `lib/` (15 across `lib/` and `test/`) still reference `legacy_compat`, and `DIV-A2A-05` in [docs/divergences.md](../divergences.md) notes the Loupe embedder runs with `:legacy_compat`.
- **Delegated auth & boot-check scope:** [SECURITY.md](../../SECURITY.md) notes token validation (`verify/3`) is fully delegated to the host app (no built-in JWKS, introspection, or signature checking; mTLS is declared-but-unsupported at the plug layer), boot checks verify config presence/shape rather than credential validity, and no court yet asserts `Application.start/2` itself refuses to boot under a violating strict config.
- **Stale `sobelow` scan:** [docs/reference/conformance-claim.md](../reference/conformance-claim.md) records 11 high-confidence findings from `mix sobelow --exit high` at subject `059ff0e3` (2026-10-05) requiring re-scan or disposition.
- **MerkleLoader custody & binary path:** `AshA2A.ConfigSec.MerkleLoader` uses `SHA-512-CHAIN-PHASE0` software roots (no hardware HSM custody yet) and defaults `:ggen_bin` to `/Users/sac/.local/bin/ggen`.
- **TaskStore court coverage & open call sites:** [test/courts/06_task_store_statemachine_court_test.exs](../../test/courts/06_task_store_statemachine_court_test.exs) covers ETS and EKV only (not the Ash backend). The checkpoint receipt also notes `cluster/handover.ex` and `agent/state.ex` `put_task` stale-error handling as open items from an earlier checkpoint.

## Outbound Brief

AshA2A is an Elixir/Ash extension (standing: `PARTIAL_ALIVE`) for exposing Ash actions over A2A v1.0.x (plus an opt-in 1.1 draft extension) with explicit fail-closed refusal boundaries instead of silent fallbacks. Concrete engineering surfaces available for review right now: Genesis MCP/A2A ingress refusals (`0xE840` pin drift, `0xE843`/`0xE844` delegation cycles/depth, `0xE847` affordance divergence), compile-time Spark verifier checks for POWL 2.0 step binding (`0xE898`) and `legacy_compat` excision (`0xE864`), a compile-env-locked `SecurityProfile` boot gate, a fail-closed 18-court JSON conformance runner, a `TaskStore` contract enforcing terminal immutability and strict generations, and a zero-disk SHA-512 Merkle config loader (software root). Lead outbound conversations with specific refusal codes and live Elixir files—not compliance buzzwords—and proactively disclose open limits (dirty HEAD not re-run in this pass, no official TCK certification, unsigned `Authority` bearer struct gap `DIV-A2A-06`, delegated `verify/3` auth, and draft 1.1 proto provenance).
