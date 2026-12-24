# HFP2 Ring 1 Conformance Mapping (`ash_a2a`)

- **Document ID:** `HFP2_RING1_CONFORMANCE`
- **Wave / Agent:** `W4` / `H036` (`WRITER`)
- **Repository / HEAD:** `/Users/sac/ash_a2a` @ `6494b81b`
- **Standing:** `PARTIAL_ALIVE`
- **GA Eligible:** `false`
- **Refusal Registry Authority:** `/Users/sac/sjira/rules/graphlaw/refusal_registry.toml`
- **Specification Context:** `HFP2-PRD-0001` / `HFP2-ARD-0001` (Ring 1 mapping for `PRD-CTQ-02`, `PRD-CTQ-06`, `PRD-CTQ-11`)

> **Honesty & Verification Boundary**
>
> - `/Users/sac/ash_a2a/deps` is **absent** (`No such file or directory`), and `_build/test/` contains only `lib/` without fetched dependencies. No `mix` compilation, `mix test`, `mix ash_a2a.v1_conformance_report`, or sibling court runner was executed in this pass.
> - Historical baseline records in [ALIVE.md](file:///Users/sac/ash_a2a/docs/ALIVE.md) remain `UNVERIFIED` (the 18 court files under `test/courts/01_*.exs`–`18_*.exs` exist on disk, but were not executed here).
> - No `10^8`/`10^9` soak receipts, HSM custody attestations, FIPS validations, `ALIVE` standing claims, or 12-core speedup measurements exist or are claimed for this surface.
> - The authoritative prose files `HFP2-PRD-0001` and `HFP2-ARD-0001` were not present under `/Users/sac` at depth ≤ 3; CTQ alignment below is scoped strictly to the Ring 1 assignment (`V27Membrane`, `Ash.Reactor`, `0xE840..0xE847`, missing `deps/`, and pre-auth error leaks) and must be cross-checked against the canonical PRD/ARD once pinned.

---

## 1. PRD-CTQ-02 / PRD-CTQ-06 / PRD-CTQ-11 Mapping

| CTQ | Ring 1 Surface | Verified On-Disk Artifacts | Current Status | Blocking Gaps / Notes |
|---|---|---|---|---|
| **PRD-CTQ-02** | `AshA2A.V27Membrane` protocol & boundary admission | [v27_membrane.ex](file:///Users/sac/ash_a2a/lib/ash_a2a/v27_membrane.ex) | `PARTIAL_ALIVE` | Bijective 8-state A2A v1.0 ↔ 5-state MCP `2026-07-28` (`SEP-2663`) projection implemented. `admit_call/2` rejects legacy `"a2a/0.3.0"`, `"mcp/2025-11-25"`, `"notifications/progress"`, and `uses_pubsub_notifier: true` with `0xE898`; enforces POWL 2.0 `enabled_frontier` (`0xE898`), 86-char `ni:///sha-512;` key format (`0xE882`), idempotency conflict check (`0xE896`), 4-char GLEIF ELF bulkhead (`0xE885`), and `G_VAULT` flag (`0xE549` — see §3 registry status caveat). No runtime test run (`deps/` missing). |
| **PRD-CTQ-06** | `Ash.Reactor` saga / command boundary (no ambient DO) | [command_workflow.ex](file:///Users/sac/ash_a2a/lib/ash_a2a/reactor/command_workflow.ex), [execute_command.ex](file:///Users/sac/ash_a2a/lib/ash_a2a/reactor/execute_command.ex), [adapters.ex](file:///Users/sac/ash_a2a/lib/ash_a2a/architecture_verifier/adapters.ex) | `PARTIAL_ALIVE` | `AshA2A.Reactor.CommandWorkflow` uses `use Ash.Reactor` with `AshEx4pm.Reactor.OcelMiddleware` and wires `:build_command` → `:execute_command` → `:confirm_receipt`. `ExecuteCommand` delegates exclusively to `AshA2A.CommandBus.run/4` (no direct `AshA2A.Dispatcher` call, alias, or import) and emits `[:ash_a2a, :reactor, :compensate]` telemetry on `compensate/4`. `AshA2A.ArchitectureVerifier.Adapters` defines the static regression fence. **Gap:** `compensate/4` only emits telemetry (returns `:ok`); it does not execute compensating domain rollback. `deps/` is missing so `mix ash_a2a.verify_adapters` and `07_lease_handover_reactor_court_test.exs` could not run. |
| **PRD-CTQ-11** | Genesis guard band `0xE840..0xE847` & fail-closed ingress | [ingress.ex](file:///Users/sac/ash_a2a/lib/genesis/ingress.ex), [mcp_pin.ex](file:///Users/sac/ash_a2a/lib/genesis/mcp_pin.ex), [mcp_affordance.ex](file:///Users/sac/ash_a2a/lib/genesis/mcp_affordance.ex), [a2a_delegation.ex](file:///Users/sac/ash_a2a/lib/genesis/a2a_delegation.ex), [genesis_conformance_test.exs](file:///Users/sac/ash_a2a/test/genesis_conformance_test.exs) | `PARTIAL_ALIVE` | Pure ingress delegation enforces `0xE840` (pin immutability), `0xE843` (delegation acyclicity), `0xE844` (delegation depth ceiling), `0xE847` (affordance divergence / post-terminal mutation), plus `0xE801` heuristic quarantine and 768-byte `PccfV2` envelope checks (`:pccf_len_*` atoms). **Gaps:** Slot-vs-registry partition drift (see §2), pre-auth error leaks in HTTP/JSON transport (see §5), unsigned bearer `AshA2A.Authority` (`DIV-A2A-06` in [divergences.md](file:///Users/sac/ash_a2a/docs/divergences.md)), and `deps/` absent so `genesis_conformance_test.exs` was not executed. |

---

## 2. Guard Band `0xE840..0xE847` Cross-Reference

Registry authority: `/Users/sac/sjira/rules/graphlaw/refusal_registry.toml` lines 1040–1111 (RFC-L1BB-0005, ratified partition D-i 2026-12-13, owner `sjira`, status `active`).

| Code | Registry Name (Authority) | Registry Partition | `ash_a2a` Executable Surface | Drift / Conformance Note |
|---|---|---|---|---|
| `0xE840` | `MCP_0xE840` | MCP band (`0xE840–0xE844`) | `AshA2A.Genesis.McpPin` via `Ingress.check_mcp_pin/1`, `check_mcp_pin_ni/1` (`RW-MCP-01`) | Aligned |
| `0xE841` | `MCP_0xE841` | MCP band (`0xE840–0xE844`) | `CAP-MCP-STATELESS` in `test/genesis_conformance_test.exs` | Aligned (test-descriptor assertion) |
| `0xE842` | `MCP_0xE842` | MCP band (`0xE840–0xE844`) | `CAP-A2A-TASK-FSM` in `test/genesis_conformance_test.exs` | **Partition skew:** test groups `0xE842` under Slot 6 (A2A) while registry assigns it to MCP band |
| `0xE843` | `MCP_0xE843` | MCP band (`0xE840–0xE844`) | `AshA2A.Genesis.A2aDelegation` acyclicity via `Ingress.check_delegation/2` (`RW-A2A-04`) | **Partition skew:** module implements A2A delegation acyclicity under a registry MCP-band code |
| `0xE844` | `MCP_0xE844` | MCP band (`0xE840–0xE844`) | `AshA2A.Genesis.A2aDelegation` depth ceiling via `Ingress.check_delegation/2` (`RW-A2A-05`) | **Partition skew:** module implements A2A delegation max-depth under a registry MCP-band code |
| `0xE845` | `A2A_0xE845` | A2A band (`0xE845–0xE849`) | `CAP-QUARANTINE-OBS` in `test/genesis_conformance_test.exs` | Aligned |
| `0xE846` | `A2A_0xE846` | A2A band (`0xE845–0xE849`) | Not emitted in `lib/genesis/ingress.ex` | Reserved/unwired in `lib/genesis/` |
| `0xE847` | `A2A_0xE847` | A2A band (`0xE845–0xE849`) | `AshA2A.Genesis.McpAffordance` via `Ingress.check_affordance/2` (`RW-MCP-05`) | **Partition skew:** module enforces MCP affordance/post-terminal law under a registry A2A-band code |

> **No new refusal codes are minted by this document.** Existing partition skew between RFC-L1BB-0005 registry names and `ash_a2a` Slot 5/6 labels requires an explicit ruling in `sjira rules/graphlaw/refusal_registry.toml` before any code rename.

---

## 3. `AshA2A.V27Membrane` Emitted Codes vs. Registry Authority

| Code | Emitted At (`v27_membrane.ex`) | Registry Entry (`refusal_registry.toml`) | Registry Status | Notes |
|---|---|---|---|---|
| `0xE549` | Line 86 (`vault_leak?`) | `VAULT_ISOLATION_ANONYMITY_FIREWALL` (line 573, `owner = "unregistered"`) | **`reserved_no_emit`** (`alias_of = "0xE597"`) | **Drift warning:** Registry states runtime emission routes through `0xE597_ANONYMITY_ZERO_EGRESS_BREACH` / `0xE113_ERR_VAULT_CONFIDENTIALITY_LEAK` until formal ruling. `V27Membrane` emits `{:error, :"0xE549"}` directly. |
| `0xE882` | Line 95 (`not valid_ni_sha512?(idem_key)`) | `CHRONON_DIGEST_CANON_INVALID` (line 1585, `CHRONON-FIBO-RFC-0001`) | `active` | Enforces 86-char unpadded base64url `ni:///sha-512;` format |
| `0xE885` | Line 89 (invalid `gleif_elf`) | `GLEIF_ELF_BULKHEAD_VIOLATION` (line 1609, `PPLAN-SAGA-RFC-0001`) | `active` | Regex `\A[A-Z0-9]{4}\z` |
| `0xE896` | Line 98 (idempotency hash conflict) | `A2A_MCP_IDEMPOTENCY_CONFLICT` (line 1745, `PPLAN-SAGA-RFC-0001`) | `active` | Detects divergent `payload_hash` for same `idempotency_key` |
| `0xE898` | Lines 44, 51, 55, 77, 80, 83, 92 | `A2A_UNBOUND_POWL2_ACTION` (line 1761, `PPLAN-SAGA-RFC-0001`) | `active` | Overloaded in `V27Membrane` for invalid state projections, legacy protocols, `notifications/progress`, pubsub notifier flag, and missing/disabled `powl2_step` |

---

## 4. Flagged `HFP2-ARD-0001` §4 Refusal Code Collisions (DO NOT MINT)

Per single-authority governance (`/Users/sac/sjira/rules/graphlaw/refusal_registry.toml`), the following five ARD §4 codes **must not** be re-minted or re-sensed inside `ash_a2a`:

| Code | Registry State | Collision / Risk Detail |
|---|---|---|
| `0xE201` | **Unregistered** (no match in `refusal_registry.toml`) | Cannot be emitted in Ring 1 without prior registry allocation in `sjira`. |
| `0xE501` | `owner = "planlaw"`, `UNGROUNDED_FACT`, `status = "foreign_do_not_emit"` (line 283) | Foreign code owned by `planlaw:0xE501`. Registry `cacp_binding` (lines 1288–1294) already flags this collision (`PROPOSED:0xE130` `ERR_ALIGNMENT_VIOLATION`). |
| `0xE502` | `owner = "planlaw"`, `BAD_SLICE`, `status = "foreign_do_not_emit"`, `moved_to = "0xE51x"` (line 292) | Tombstoned foreign code moving to `planlaw`'s `0xE51x` band. Do not emit or reuse. |
| `0xE503` | `owner = "planlaw"`, `BAD_OPCODE`, `status = "foreign_do_not_emit"` (line 303) | Foreign code owned by `planlaw:0xE503`. Do not emit or reuse. |
| `0xE893` | `owner = "sjira"`, `CHRONON_FIBO_ACTUS_DRIFT`, `status = "active"` (line 1721) | Locked to `CHRONON-FIBO-RFC-0001` FIBO/ACTUS business-day drift. Do not reuse for A2A/MCP or Ring 1 transport errors. |

---

## 5. Honest Inventory of Known Ring 1 Defects & Gaps

### 5.1 Missing `deps/` & Unrun Courts
- `/Users/sac/ash_a2a/deps` does not exist; `_build/test/` contains only `lib/`.
- None of the following required `ash-a2a-membrane` verification runners could be executed offline:
  - `mix ash_a2a.v1_conformance_report`
  - `mix ash_a2a.verify_conformance`
  - `mix ash_a2a.verify_adapters`
  - `mix ash_a2a.pplan_courts`
  - `mix ash_a2a.receipts.verify`
  - `mix ash_a2a.c2.court`
  - `mix ash_a2a.chicago`
  - `mix test test/genesis_conformance_test.exs`
- Result: zero fresh un-piped court exit codes are recorded; `standing` remains `PARTIAL_ALIVE`, `ga_eligible = false`.

### 5.2 Pre-Auth Error Leaks & Disclosure Surfaces
Concrete paths verified in source (`lib/ash_a2a/transport/`):
1. **Extended-card configuration oracle before auth** — [http_json.ex:886-894](file:///Users/sac/ash_a2a/lib/ash_a2a/transport/http_json.ex#L886-L894): `handle_extended_card/2` checks `is_nil(opts.extended_card)` **before** `AshA2A.Protocol.Plug.Auth.get_identity(conn)`, returning `400` (`authenticated_extended_card_not_configured`) when unconfigured versus `401` (`Bearer` challenge, `"authentication required"`) when configured. Unauthenticated callers can probe whether an extended card provider is configured.
2. **Version & extension negotiation errors before dispatch/auth** — [http_json.ex:536-552](file:///Users/sac/ash_a2a/lib/ash_a2a/transport/http_json.ex#L536-L552): returns `400` with `Error.version_not_supported(rejected)` (header via `Version.safe_echo/1`) and `Error.extension_support_required("Client missing required extensions: " <> Enum.join(missing, ", "))` **prior to** `dispatch(conn, opts)`. This discloses required extension URIs before authentication.
3. **Body-size rejection before auth** — [plug.ex:459](file:///Users/sac/ash_a2a/lib/ash_a2a/transport/plug.ex#L459): emits `Error.invalid_request("Body too large")` prior to authenticated dispatch.
4. **Redacted Elixir term shapes in client-visible errors** — [http_json.ex:1147](file:///Users/sac/ash_a2a/lib/ash_a2a/transport/http_json.ex#L1147) and [http_json.ex:1440](file:///Users/sac/ash_a2a/lib/ash_a2a/transport/http_json.ex#L1440): surface `inspect(SafeError.redact(reason))` directly inside wire error strings (mitigating raw secret leakage via `SafeError.redact/1`, but still leaking internal struct/atom structure on validation errors).
5. **Contrast (fail-closed ownership checks):** Once authenticated, cross-owner task access returns `404` / `-32001 task not found` (never `403`) in both [plug.ex:16](file:///Users/sac/ash_a2a/lib/ash_a2a/transport/plug.ex#L16) and [http_json.ex:137](file:///Users/sac/ash_a2a/lib/ash_a2a/transport/http_json.ex#L137), and unexpected internal/exit reasons are routed through `SafeError.internal/2` returning only an opaque ref.

### 5.3 Additional Known Divergences & Quarantine Status
- **`legacy_compat` quarantine:** `grep -rl 'legacy_compat' lib test` matches **15 files** at `6494b81b` (compare skill baseline of 28 files prior to suite pruning in `bc852d8d`). `DIV-A2A-05` (`PARTIAL`) records embedders still running `:legacy_compat`.
- **Unsigned bearer authority (`DIV-A2A-06`, `UNVERIFIED`):** `AshA2A.Authority` is documented in [divergences.md](file:///Users/sac/ash_a2a/docs/divergences.md) as an unsigned in-process bearer struct in `Authority.Broker.verify/2`.
- **Dirty working tree context:** At inspection time, existing uncommitted edits/untracked files were present in `ash_a2a` (e.g., `lib/ash_a2a/cluster/handover.ex`, `lib/ash_a2a/fm/vsm_gate.ex`, `lib/ash_a2a/protocol/agent/state.ex`, `lib/ash_a2a/vtas/grammar.ex`, `mix.lock`, `test/genesis_conformance_test.exs`). This task touched **only** `docs/HFP2_RING1_CONFORMANCE.md`.

---

## 6. Exit Criteria to Promote Past `PARTIAL_ALIVE`

1. Restore/fetch `deps/` in an authorized build environment and run `mix ash_a2a.v1_conformance_report`, `mix ash_a2a.verify_adapters`, `mix ash_a2a.pplan_courts`, and `mix test test/genesis_conformance_test.exs` with un-piped exit codes recorded in a signed TOML receipt.
2. Reorder auth ahead of `opts.extended_card` configuration and required-extension enumeration in `http_json.ex`, and replace `inspect(SafeError.redact(reason))` wire messages with closed error codes.
3. Resolve `0xE549` (`reserved_no_emit` vs. `0xE597`/`0xE113`) and the `0xE842/0xE843/0xE844/0xE847` MCP/A2A partition skew in `sjira rules/graphlaw/refusal_registry.toml`.
4. Close `DIV-A2A-06` (signed authority verification) and eliminate `:legacy_compat` in strict-profile embedders (`DIV-A2A-05`).
5. Confirm canonical `HFP2-PRD-0001` / `HFP2-ARD-0001` citations against the five flagged ARD §4 collisions (`0xE201`, `0xE501`, `0xE502`, `0xE503`, `0xE893`).
