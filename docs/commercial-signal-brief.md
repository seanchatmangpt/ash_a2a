# Commercial Enforcement-Signal Brief — AshA2A

**Version:** `ash_a2a` `26.12.1` (MIT) · **Platform:** Elixir `~> 1.20` (README notes `~> 1.19`; `mix.exs` enforces `~> 1.20`), Ash `>= 3.38.0` · **Status:** Engineering & compliance brief

## Target Buyer

- **Primary:** Platform engineering, AppSec, and AI-governance teams building or operating multi-agent systems on Elixir/Ash Framework in regulated domains (financial services, healthcare, critical infrastructure, EU-exposed SaaS).
- **Economic Sponsor:** VP Engineering / CISO / Head of AI Risk accountable for proving that autonomous agent actions remain policy-governed, fail-closed, and auditable.
- **Concrete Trigger:** Shipping cross-agent workflows over the A2A protocol where prompt-level guardrails are unacceptable as an authorization boundary.

## Live Enforcement Signals Answered

1. **Agent Boundary & Authority Refusals:** External A2A callers cannot invoke arbitrary internals or widen delegated scope. Ash policies and authority grants govern every invocation; `AshA2A.AuthZEN.Monotonic` clamps delegation (`C_child ⊆ C_parent`) and emits typed `:refused_non_monotonic_grant` refusal receipts before downstream dispatch. `AshA2A.AuthZEN.DecisionGate.admit/3` treats policy decisions as observed evidence only—refusing `:pdp_unreachable`, `:pdp_mixup`, `:effect_digest_mismatch`, and `:principal_mismatch` fail-closed.
2. **Human-Oversight Gates (EU AI Act Art. 14 / High-Risk Action Signing):** High-consequence actions can require an out-of-band, WYSIWYS approval over canonical `PreparedEffect` bytes (`SA2A-C2-APPROVAL-v1` + RFC 8785 JCS, ES256, `<= 300 s` TTL, digest recomputation, nonce/epoch binding) via `sa2a-approver/`.
3. **Auditability, Traceability & Data Boundary Enforcement:** Opt-in enterprise gates (default-OFF, fail-closed when configured) cover SPIFFE workload X.509 SVID rotation/validation (`AshA2A.SPIFFE.*`), inline PCI-DSS PAN DLP filtering (`AshA2A.Security.DLPFilter`), SSRF-guarded push webhook delivery, OCEL telemetry forwarding, and canonical graph digests (`RDFC-1.0` + `JCS` + SHA-256).

## Verified Capabilities (Grounded in Repo)

- **Ash-Native A2A Surface:** `Spark.Dsl.Extension` compiling public `Ash.Resource` / `Ash.Domain` actions into A2A skills and `/.well-known/agent-card.json` with compile-time DSL verifiers.
- **Multi-Transport Wire Bindings:** JSON-RPC/SSE (`AshA2A.Protocol.Plug`), HTTP+JSON (`AshA2A.Transport.HTTPJSON`), and gRPC (`lf.a2a.v1.A2AService`, `AshA2A.Transport.GRPC.Server`) targeting A2A v1.0.x plus opt-in `A2A-Version: 1.1` draft extensions (generations/timeline, `ifGenerationMatch` `-32010`/`409`/`ABORTED`, `userArtifacts`, `SendLiveMessage`).
- **Fail-Closed Enterprise Supervisor (`AshA2A.Enterprise.Supervisor`):** Config-gated children for SPIFFE (`:spiffe_socket`), AuthZEN PDP pool (`:authzen_pdp_url`), KMS binding (`:kms`), FinOps budget store (`:finops`), and cluster drain (`:drain`).
- **Verification & Security Tooling:** `mix test.v1_1` conformance gate, `mix test.all` with a 75% whole-suite line-coverage floor (`mix.exs`), `credo`, `sobelow`, `dialyxir`, and `muzak.sec` mutation-testing alias over the auth/verify surface.
- **Independent Approver Core (`sa2a-approver/`):** Cross-runtime fixture courts verifying Swift-signed and Elixir-signed `ES256` approval vectors against plain `:crypto`.

## Honest Limits & Non-Claims

- **Spec Vintage:** Published upstream A2A spec is v1.0.0/v1.0.1. The 1.1 surface (including `SendLiveMessage`) tracks unmerged proposals/issues, and vendored protos record no upstream commit SHA; parity checks are not upstream byte-equality claims.
- **Hardware Approval Path Unverified:** `sa2a-approver/` software path builds and passes tests, but the Apple Secure Enclave (Touch ID / Face ID) path is unverified in CI (requires enrolled biometrics, passcode, and a signed app bundle).
- **Court-Pending Enterprise Children:** The `:affidavit` pool and `:siem` OCEL broadcaster exist as config gate keys and logged typed skips; their standalone supervisor child modules are marked court-pending in `docs/reference/enterprise.md` (direct call-in surfaces exist).
- **No Legal Certification Claim:** `ash_a2a` provides technical enforcement primitives and fail-closed gates; it is not an EU AI Act conformity assessment, SOC 2 report, or legal compliance certification.
- **Zero Commercial Metrics Claimed:** No production revenue, customer-count, latency SLA, or external penetration-test claims are made here. All verification claims are scoped to repo code and test aliases.
- **Demo Default Warning:** Quickstart examples set `require_authenticated_caller: false`; production deployments must enforce caller authentication.

## Source References

- `README.md` · `mix.exs` · `docs/reference/enterprise.md` · `docs/how-to/approver-apps.md`
- `docs/reference/v1-1-known-divergences.md` · `docs/reference/proto-provenance.md` · `docs/reference/a2a-v1-1-conformance.md`
