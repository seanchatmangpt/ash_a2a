# TCK Suite

How to run, inspect, and act on the A2A v1.0 conformance surface of this
repository: the pinned in-repo v1 conformance courts (executed by
`mix ash_a2a.v1_conformance_report`) and the external
`a2aproject/a2a-tck` compatibility suite. The normative per-requirement
statement lives in [A2A v1.0 conformance statement](a2a-v1-conformance.md);
this page is the operator instrument over it.

> v1.1 note: a2a-tck `main` is aligned to A2A 1.0.x; v1.1 requirements are not
> yet in the TCK. A 2026-11-17 run at TCK `104a7b4a` (Python 3.15, all three
> bindings) is recorded in
> [the v1.0 statement](a2a-v1-conformance.md#a2a-tck-compatibility-run);
> CI pins the same commit (`TCK_PIN_SHA` `104a7b4a`; the old `263b9cfa` pin is historical). v1.1 evidence is local courts only; see
> [A2A v1.1 conformance](a2a-v1-1-conformance.md).

## The two surfaces

| Surface | What it judges | Where |
| --- | --- | --- |
| In-repo v1 conformance courts | that the pinned court for each spec requirement passes, executed as real OS subprocesses | `test/courts/*_test.exs`, run by `lib/mix/tasks/ash_a2a.v1_conformance_report.ex` |
| Official A2A TCK (`a2aproject/a2a-tck`) | external, point-in-time wire compatibility across all three bindings | external repo, run against the in-tree SUT (`tck_sut.exs`) |

A full-PASS in-repo report is NOT TCK certification, and a TCK
compatibility percentage is a point-in-time verdict, not a standing
certification. Both framings are pinned in
[What is not claimed](a2a-v1-conformance.md#what-is-not-claimed).

## Running the in-repo conformance report

```bash
mix ash_a2a.v1_conformance_report
mix ash_a2a.v1_conformance_report --out receipts/v1-conformance.json
mix ash_a2a.v1_conformance_report --only 03_langsec
```

Mechanics (`lib/mix/tasks/ash_a2a.v1_conformance_report.ex`):

1. Derives the court list by glob of `test/courts/*_test.exs` (no
   exclusions; the old `test/ash_a2a_v1_*` suite was deleted in `bc852d8d`).
2. Verifies each entry against the real filesystem at runtime; a court
   file that no longer exists becomes an entry with `verdict: "FAIL"`
   and `exit_code: null` (a court you cannot execute is not a court
   that passed).
3. Runs each existing court as a real OS subprocess
   (`mix test <file> --include serial`), capturing exit code and the
   ExUnit summary line.
4. Emits one JSON document: `%{generated_at, elixir_version, courts,
   totals}` with `courts` = `%{file, exit_code, summary_line, tests, verdict}`
   and `totals` = `%{pass, fail, total, tests}`.

The task fails closed: after writing the JSON it exits 1 with
`REFUSED[v1_conformance_vacuous]` when the glob matched 0 files, the
selection is empty, or 0 tests executed, and with
`REFUSED[v1_conformance_failed]` when any court failed. A court that exits 0
with 0 tests is a FAIL.

Runtime expectation: minutes to tens of minutes (the serial tail drives
real Bandit loopback listeners and shared transports). Use `--only` to
iterate on a subset.

The external v1.1.0-rc protobuf/gRPC oracle (`test/support/a2a_v1_1_oracle/oracle.py`; its former
driver `test/ash_a2a_byte_server_conformance_test.exs` no longer exists on disk, UNVERIFIED whether
any live court drives it) was run by the `oracle` CI job with uv on PATH; see
[A2A v1.1 conformance statement](a2a-v1-1-conformance.md).

## Court inventory (18 courts)

The court set is the **18 files** `test/courts/01_*` .. `18_*` (count read
from disk), derived by glob at run time (`v1_courts/0` in
`lib/mix/tasks/ash_a2a.v1_conformance_report.ex`); there is no
hand-maintained list and no exclusions. The earlier 39-court inventory
described the `test/ash_a2a_v1_*` suite deleted in `bc852d8d`. The courts
are not a one-to-one map of the 29 rows in the conformance statement; see
[the statement](a2a-v1-conformance.md) for per-row standing.

There is no `test/tck/` directory; TCK
configuration lives in `tck_sut.exs`, `tck_sut_auth.exs`,
`priv/tck/test_dy4_auth_lanes.py`, and the `tck` job in
`.github/workflows/ci.yml`, which runs the official suite at the pin in
its single `TCK_PIN_SHA` variable (currently `104a7b4a`, full SHA `104a7b4ae0d83f65c075e3793e322953a830eaba`) with
`--transport jsonrpc,http_json,grpc` (the SUT serves HTTP on `TCK_SUT_PORT` `9999` and gRPC on
`TCK_SUT_GRPC_PORT`, default port+1 = `:10000`; set `TCK_SUT_GRPC_PORT` locally when a host
service such as Docker Azurite holds `:10000`),
installs the TCK with uv (`pip install uv==0.11.32`, then `uv venv --python 3.15
/tmp/tck_venv` and `uv pip install -e .`; pyproject, no `requirements.txt`;
uv downloads the Python 3.15 interpreter the TCK requires, so no extra
third-party action is added), runs `run_tck.py` from that venv, reads
`reports/compatibility.json`, and asserts with `scripts/tck_assert.py`
(fails on any failed MUST requirement; prints pass/fail/not_tested/skipped/
manual counts; fixture `test/fixtures/tck/compatibility_sample.json`; its former
court `test/tck_assert_script_test.exs` is deleted, UNVERIFIED). The CI job was reproduced
step by step locally at the pin (SUT on `TCK_SUT_PORT`, gRPC on port+1): the
assert line is `pass=99 fail=1 not_tested=18 skipped=6 manual=9 must_fail=0
expected_fail=1 unexpected_fail=0`, assert exit 0, `run_tck.py` exit 1 (the
accepted expected failure). Historical: through 2026-11-13 CI pinned
`263b9cfa` with Python 3.12.
TODO: re-run at `70f6f73c` (#258, aligns to spec 1.0.1) before moving
`TCK_PIN_SHA` again.

### Expected TCK failures

At TCK `104a7b4a` exactly one requirement fails, `HTTP_JSON-SVC-001`. The
decision: our error content type (`application/json`) is kept. Spec 11.1 only
says SHOULD `application/a2a+json`, and the 11.6 example does show it, but the
TCK's MUST `HTTP_JSON-ERR-001` test requires the substring `application/json`
in the same error Content-Type while the SVC-001 test requires the media type
to be exactly `application/a2a+json`. A bare `application/a2a+json` fails the
MUST; a string passing both needs a parameter valued `application/json`, which
spec 14.1.1 forbids (the media type is registered with no parameters), so no
legitimate value satisfies both and the MUST wins. The failure is recorded in
`scripts/tck_expected_failures.json` (id, reason, contradicted requirement,
spec sections, TCK commits). `scripts/tck_assert.py PATH --expected-failures
scripts/tck_expected_failures.json --tck-sha SHA` tolerates only listed ids
that still fail on the named TCK commits, and exits 1 for any unlisted failure
or for a listed id that starts passing, so the list cannot rot (its former court
`test/tck_assert_script_test.exs` is deleted; UNVERIFIED). The `tck` job's assertion step uses it and
accepts `run_tck.py` exit 1 only when the assert passed with at least one
expected failure. The unposted report text is
[tck-upstream-issue-draft.md](tck-upstream-issue-draft.md). Witnessed
2026-11-17 (all three bindings, `104a7b4a`): 240 passed, 2 failed (both
SVC-001), 21 skipped; assert `pass=99 fail=1 not_tested=18 skipped=6 manual=9
must_fail=0 expected_fail=1 unexpected_fail=0`, exit 0; `run_tck.py` exit 1.

Optional: `mix ash_a2a.v1_conformance_report --tck-report
reports/compatibility.json` folds a produced TCK report's counts into the
JSON verdict.

## Witnessed verdicts

### In-repo report — 26/26 PASS (as of 2026-10-08)

`mix ash_a2a.v1_conformance_report` at post-bump HEAD `a9cc903b`
(v26.10.8): **26/26 PASS, 0 FAIL** (`totals: {total: 26, pass: 26, fail:
0}`, task exit 0), executed 2026-10-08T10:01:27Z. Witnessed in the
campaign receipt `docs/archive/jira-releases/v26.10.8/RECEIPT.md` ("Gate verdicts"),
branch `feat/tck-vuln-hardening`. **As-of-date**: this verdict is bound
to subject `a9cc903b`; re-run the report to renew it at a later head.

Earlier witnessed runs (kept for trajectory, see the conformance
statement's Verification section): 25 PASS / 0 FAIL over 25 courts at
subject `059ff0e3` (2026-10-05), and a G6 integration re-run at tree
`2379635c` that selected 26 courts and reported 23 PASS / 3 FAIL — the
3 were the in-flight `tasks/resubscribe`/SSE-streaming semantics
changes, reproducible standalone with `--include serial` and green
after the streaming lane landed.

### In-repo report refresh — subject `13622178` (2026-10-13)

Re-ran `mix ash_a2a.v1_conformance_report` against current main at
`13622178` after the pagination fixes: **26/26 PASS, 0 FAIL**
(`totals: {total: 26, pass: 26, fail: 0}`), machine report at
`/tmp/v1-conformance-refresh-2026-10-13.json` (generated
2026-10-13T08:21:02Z, lane build root `MIX_BUILD_ROOT=_build-laneL18`,
deleted after the run per lane-lease cleanup). No regression vs the
26/26 witnessed at `a9cc903b` (2026-10-08). Two run-environment notes
from the first (flawed) attempt: (1) run the report with a lane build
root on this shared checkout — a default-build-root run raced another
lane's in-flight edits and returned a spurious 5/21; (2) the Oban
delivery court needs its dedicated Postgres on `:55432` (the court's
own refusal text documents
`docker run -d -p 55432:5432 ... postgres:16`; container
`ash-a2a-tck-pg` left running for the fleet) — with it started, the
court passes standalone (6 tests, 0 failures).

### Official TCK compatibility — historical 79.0% (STALE: old pin `263b9cfa`)

Stale: bound to pin `263b9cfa` and spec 1.0.0-era TCK semantics; not
re-run against v1.0.1 / `70f6f73c`. Record form going forward:
`{pass, fail, not_tested, skipped, manual}` + pin SHA + date. Last
recorded: `{pass: 234, fail: 0, skipped: 31}`, pin `263b9cfa`,
2026-10-13 (`not_tested`/`manual` not recorded; UNVERIFIED).

The official `a2aproject/a2a-tck` suite ran against the real `ash_a2a`
SUT on all three wire bindings. Latest witnessed verdict (2026-10-13,
branch `main`, HEAD `13622178`, TCK pin `263b9cfa`, SUT
`http://127.0.0.1:19999` + gRPC `:20000` — local Docker proxy occupied
`:10000`, worked around via `TCK_SUT_GRPC_PORT=20000`): **79.0%
overall, 234 passed / 31 skipped / 0 FAIL, MUST 87, SHOULD 7, MAY 4,
0 failing requirements** — identical overall compatibility and
requirement pass counts to the 2026-10-06 verdict at `cadb6534`
(235/30/0); the pagination fixes introduced no TCK regression. The
2026-10-05 run at G6 tree `2379635c` was **73.6%** (92 PASS / 7 FAIL /
4 SKIPPED / 26 NOT TESTED), with all 7 failing requirement classes
enumerated in the conformance statement. Full matrices,
per-requirement breakdowns, and the DY4 auth/TLS extension run:
[a2a-v1-conformance.md — A2A TCK compatibility run](a2a-v1-conformance.md#a2a-tck-compatibility-run).

## What MUST-class failures convert to

Precedent: TCK MUST-class infrastructure failures become transport
fixes in `lib/`, not doc notes. The 2026-10-05 lane-Z19 run surfaced
three MUST failures — a missing `A2A-Version` header gate (spec-mandated
`-32009`), `tasks/resubscribe` answering `-32004` instead of `-32001`
on unknown tasks (spec §3.16/STREAM-SUB-004), and a missing card
`Cache-Control`/`ETag` (spec §8.6.1). All three were fixed in
`lib/ash_a2a/transport/plug.ex` and re-verified green in the subsequent
runs (see the conformance statement's progress notes and the C27
"TCK-driven fix loop" composition history: 3 real bugs found and fixed
in one loop). The G6 run's remaining 7 FAIL classes (push lifecycle,
gRPC extended card, gRPC stream-close isolation) were likewise
converted: the 2026-10-06 run reports 0 FAIL.

## Raw reports

Raw TCK reports (JUnit, HTML, `compatibility.json`) are written to
`reports/` inside the TCK checkout (`/tmp/a2a-tck/reports`) —
session-ephemeral, not committed; re-run the
suite to regenerate. TCK in CI: the `tck` job in
`.github/workflows/ci.yml` runs the official suite against the in-tree
SUT.

## See Also

- [A2A v1.0 conformance statement](a2a-v1-conformance.md)
- [A2A endpoint contract](a2a-endpoint-contract.md)
- [A2A spec version mapping](a2a-spec-version-mapping.md)
- [Conformance profiles](conformance-profiles.md)
