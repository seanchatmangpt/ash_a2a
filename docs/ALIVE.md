# ALIVE

Standing: UNVERIFIED

Machine-checkable criteria for declaring ash_a2a ALIVE at an exact SHA. Every row starts
`UNVERIFIED`; a row flips only with a receipt carrying `sha == HEAD`, the command, and its
un-piped exit code.

| # | Criterion | Standing | Check command |
|---|---|---|---|
| 1 | Kill court unskipped and passing (`receipts/lanes/z18-kill-court.md`) | UNVERIFIED | `mix test --include serial --include serial_solo --include slow <kill-court test file named in the receipt>` |
| 2 | 4 pplan durability courts pass, standing not BLOCKED | UNVERIFIED | `mix test --include serial_solo $(grep -rl pplan test)` |
| 3 | Strict crown mandatory corpus has 0 gaps (14 today) | UNVERIFIED | `mix ash_a2a.chicago.corpus --strict` (confirm task name with `mix help \| grep chicago`) |
| 4 | Mutation catalog all killed | UNVERIFIED | `mix ash_a2a.chicago.mutate` |
| 5 | Nothing silently excluded in a full run | UNVERIFIED | `mix test.all` and read the exclusion reasons printed by `test/test_helper.exs` |
| 6 | Attest test runs, not skipped | UNVERIFIED | `ASH_A2A_REQUIRE_ATTEST=1 mix test.all` |
| 7 | Conformance report runs `test/courts/*_test.exs`, executes >0 tests, exits 0 (fails closed on vacuity) | UNVERIFIED | `mix ash_a2a.v1_conformance_report` |

## test.all scope

`mix test.all` includes standard, serial, serial_shard, serial_solo, slow, graphlaw,
graphlaw_engine and sibling_repos tiers. Tags whose machine prerequisites are missing are
excluded by `test/test_helper.exs` with a printed reason; that printed list is the exclusion
record for criterion 5.

## Current red baseline

Standing: UNVERIFIED. Historical, deleted suite: an earlier full run (source
`/tmp/a2a_testall4.log`, session-ephemeral, not in the repo) was RED with 75 failures over
7587 tests. Commit `bc852d8d` deleted that suite, so those counts and the clusters below
describe tests that no longer exist and cannot be reproduced at the current tree.

Current suite fact (read from disk): `test/courts/` holds 18 court files, `01_*` through
`18_*`; the coordinator reports 492 tests (not re-run by this lane). No criterion above is
claimed green; criteria 1-4 and 6 cite checks that may name files the commit deleted and
must be re-derived against the courts before any row flips.

### Historical failure clusters (deleted suite; 75 failures, numbered as in the old log)

| Cluster | Failures | Module |
|---|---|---|
| Adversarial input hardening | 31-47 (17) | `AshA2A.Chicago.Hardening.AdversarialInputTest` |
| HTTP+JSON client interop | 48-67 (20) | `AshA2A.ClientHTTPJSONInteropTest` |
| Invalid timestamp filter callers | 68-75 (8) | `AshA2A.FX5InvalidFilterCallersTest` |
| C2 approve wire crosscheck | 9-12 (4) | `AshA2A.C2.ApproveWireCrosscheckTest` |
| Domain transports | 29-30 (2) | `AshA2A.DomainTransportsTest` |
| Closure court | 27-28 (2) | `AshA2A.C1Closure.ClosureCourtTest` |
| OCEL forwarders | 20, 23 (2) | `AshA2A.Telemetry.OcelForwarderTest`, `OcelForwarderCommandBusTest` |
| Application boot | 18, 25-26 (3) | `AshA2A.ApplicationBoot10Test`, `AshA2A.ApplicationTest` |
| Handover pages | 15-16 (2) | `AshA2A.HandoverPages10Test` |
| Context continuity | 3-4 (2) | `AshA2A.V1ContextContinuityTest` |
| Singletons | 1, 2, 5, 6, 7, 8, 13, 14, 17, 19, 21, 22, 24 (13) | DslMappingCard, F10Blob, Release.ExactSubject, Rfc004AuthorityEffectKill, RestLivePaths, GRPCGenerationGaps, EnvelopeNegotiationTransport, AuthorityGrantRenew, TaskStoreEkv, PPlanOcelEvidenceCourt, GRPCClientTransport, RootManifestMetaAdmission, Errc23DlpEts |

Not yet triaged: the 6 invalid (setup/module-level failures) and 73 skipped counts have no
per-test attribution in this draft; criterion 5 needs them read from the exclusion record.

The log's first lines show a compile warning, `RDF.Turtle.read_file/1 is undefined`, in the
`ash_pplan` dependency build; cause UNVERIFIED.

## See Also

`receipts/lanes/z18-kill-court.md` · `docs/reference/a2a-v1-conformance.md`
