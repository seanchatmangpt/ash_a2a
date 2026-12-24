# WI-035 Relocation: approver wire reference

Standing: PARTIAL

## Move

| Old path (to archive-move) | New path |
|---|---|
| `/Users/sac/ash_a2a/scripts/approver_wire_reference.py` | `/Users/sac/ash_a2a/scripts/reference/approver_wire_reference.py` (later removed in `6f417377`) |

The lane copied the file (no deletion allowed). The only code change is `ROOT`, which climbs
three levels from the new location so `authority_service/` and `sa2a-approver/scripts/` still
resolve.

## References repointed to the new path

- `test/ash_a2a/c2/approve_wire_crosscheck_test.exs` (`@reference` and header comment)
- `docs/how-to/approve-over-the-wire.md`
- `sa2a-approver/README.md`
- `sa2a-approver/Tests/SA2AApproverCoreTests/WireApprovalTests.swift`

## Coordinator action

1. `grep -rn "scripts/approver_wire_reference" /Users/sac/ash_a2a --exclude-dir=_build
   --exclude-dir=deps --exclude-dir=.git` must return nothing.
2. Archive-move the old file, then run
   `mix test test/ash_a2a/c2/approve_wire_crosscheck_test.exs --include serial` (note: `scripts/reference/approver_wire_reference.py` was later removed in `6f417377`).

## Diagnosis of the 4 baseline failures

Standing: UNVERIFIED (no shell in this lane). Read-only comparison of the Python builder
against `Sa2aCrypto.SignedMessage`, `Sa2aCrypto.Envelope` and `AshA2A.C2.ApproveClient` found
no wire-spec drift: field list, domain prefix, envelope keys and body keys agree. The venv
`~/.venvs/tai-py` exists with `cryptography`. The test previously pattern-matched
`{out, 0}`, hiding the reference's exit status and stderr in a MatchError; it now flunks with
the reference output, so the next run names the real cause. Candidate causes still open:
listener startup (`mix run` in `authority_service/` not compiled for MIX_ENV=test) for the two
listener tests, and interpreter environment for the two byte-identity tests.

## Red Witness

The byte-identity test now flips one bit of the reference's request body and appends a byte to
its message; the cross-check verdict (`identical?/5`) must be false for both.
