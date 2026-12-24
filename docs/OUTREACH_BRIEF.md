# AshA2A — Technical Outreach Brief

**Package:** `ash_a2a` `26.12.1` (MIT) · **Repo:** `https://github.com/seanchatmangpt/ash_a2a`
**Runtime:** Elixir (`~> 1.20` in `mix.exs`; `README.md` lists `~> 1.19`), Ash `>= 3.38.0`

## What it is

`AshA2A` is a `Spark.Dsl.Extension` that exposes public `Ash.Resource` and `Ash.Domain` actions as [A2A](https://github.com/a2aproject/A2A) agent skills, compiles an `AgentCard` (`/.well-known/agent-card.json`), and dispatches inbound requests to Ash actions under Ash policies. It ships JSON-RPC 2.0/SSE, HTTP+JSON, and gRPC (`lf.a2a.v1.A2AService`) bindings. The wire surface targets published A2A v1.0.x plus an opt-in draft 1.1 extension negotiated via `A2A-Version: 1.1` (task generations, `ifGenerationMatch`, `currentGeneration`, `lastSeenGeneration`, `userArtifacts` / `artifactUpdates`, `SendLiveMessage`).

Optional adapters (`bandit`, `ash_state_machine`, `ash_pplan`, `ash_r2rml`, `flame`, `durable_server`, `req_llm`, `simple_sat`) compile only when present.

## Verified capabilities on disk

### 1. Membrane guards (`AshA2A.Genesis.Ingress`)
- Typed refusal tuples are implemented on the Genesis ingress surface (`lib/genesis/ingress.ex`):
  - `check_mcp_pin/1` → `{:error, :"0xE840"}` (pin immutability, delegates to `AshA2A.Genesis.McpPin`)
  - `check_delegation/2` → `{:error, :"0xE843"}` (cycle) / `{:error, :"0xE844"}` (depth ceiling) in `lib/genesis/a2a_delegation.ex`
  - `check_affordance/2` → `{:error, :"0xE847"}` (divergence / post-terminal, delegates to `AshA2A.Genesis.McpAffordance`)
- `lib/genesis/` is reference/guard surface, not an open extension point.
- `:legacy_compat` is quarantined behind guard refusals and forces `NOT CONFORMANT` in `mix ash_a2a.verify_conformance`.

### 2. Conformance runners (fail-closed)
- `mix ash_a2a.v1_conformance_report` (`lib/mix/tasks/ash_a2a.v1_conformance_report.ex`):
  - Globs `test/courts/*_test.exs` (currently 18 court files on disk), runs each as a real OS subprocess (`mix test <file> --include serial`), and emits a JSON report (`generated_at`, `elixir_version`, `courts`, `totals`).
  - Fails closed (exit 1) with `REFUSED[v1_conformance_vacuous]` if zero court files, empty selection, or zero tests execute, and `REFUSED[v1_conformance_failed]` if any court fails.
  - Accepts `--tck-report PATH` to record raw counts from an external TCK `compatibility.json` without claiming certification.
- `mix ash_a2a.verify_conformance --profile c0|c1|c2|c3` computes the RFC-SA2A-007 conformance statement from executed probes (refuses on dirty tree, `:dev_bypass`, `:legacy_compat`, or missing subject SHA).
- Sibling runners declared in docs/tooling: `mix ash_a2a.pplan_courts`, `mix ash_a2a.receipts.verify`, `mix ash_a2a.c2.court`, `mix ash_a2a.chicago`.

### 3. Single TaskStore seam (`AshA2A.Protocol.TaskStore`)
- `lib/ash_a2a/protocol/task_store.ex` defines the single persistence behaviour (with built-in `lib/ash_a2a/protocol/task_store/ets.ex`).
- Shared write contract across backends:
  - **Terminal immutability:** changing the state of a stored terminal task returns `{:error, :terminal_immutable}`.
  - **Strict generation:** when both stored and incoming generations are integers, incoming must be strictly greater or return `{:error, :stale_generation}`.
  - **Idempotent rewrite:** byte-identical rewrite returns `:ok` without change.
  - **Bounded pagination:** `normalize_list_opts/1` clamps `page_size` to `1..100` (default `50`).
- Optional callbacks cover `list_all/2` and push-notification config CRUD (`set_push_config/2`, `get_push_config/3`, `list_push_configs/2`, `delete_push_config/3`).

## Honest limits & non-claims

- **A2A v1.0 conformance table standing:** `docs/reference/a2a-v1-conformance.md` currently records **0 CONFORMANT, 1 PARTIAL, 28 UNVERIFIED (no live court), 0 GAP** because commit `bc852d8d` deleted the former `test/ash_a2a_v1_*` suite and replaced it with 18 Chicago courts under `test/courts/`. Passing `mix ash_a2a.v1_conformance_report` reports court execution, not those 29 row claims.
- **No TCK certification:** recorded point-in-time run of `a2aproject/a2a-tck` (`104a7b4a`, 2026-11-17) against the 1.0.x text reported `{pass: 99, fail: 1, not_tested: 18, skipped: 6, manual: 9}` over 133 requirements (`HTTP_JSON-SVC-001` SHOULD failed due to a conflict with MUST `HTTP_JSON-ERR-001` over `application/a2a+json` vs `application/json`). Raw TCK reports are session-ephemeral, not committed.
- **A2A v1.1 is draft/RC:** targets `v1.1.0-rc`, not a final release (`docs/reference/v1-1-known-divergences.md`). Upstream `a2a-tck` has no v1.1 requirement set. `SendLiveMessage` has no JSON-RPC binding in the proto.
- **No gRPC conformance claim & no cross-implementation interop:** `AshA2A.Transport.GRPC.Server` serves `lf.a2a.v1.A2AService`, but no gRPC conformance rows are claimed and courts are self-conformance only (not tested against third-party A2A servers/clients).
- **Brief scope:** no test or conformance suite was executed when writing this brief, so all runtime counts above are cited directly from repository docs, not freshly re-derived.
- **Doc drift observed:** `README.md` states Elixir `~> 1.19` while `mix.exs` enforces `elixir: "~> 1.20"`.

## Further reading

- `README.md` · `mix.exs`
- `docs/reference/a2a-v1-conformance.md`
- `docs/reference/conformance-claim.md`
- `docs/reference/v1-1-known-divergences.md`
