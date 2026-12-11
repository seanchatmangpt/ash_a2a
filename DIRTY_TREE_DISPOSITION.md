# DIRTY_TREE_DISPOSITION

Standing: UNVERIFIED

Subject: ash_a2a working tree, reported as 126 M, 13 D, 56 ??. Per-file lists were not
re-derived by this author (no shell); counts come from the lane brief. The coordinator pastes
`git status --porcelain` under "Per-file ledger" before landing. Every tracked deletion is
AWAITING D-3 approval; nothing here authorizes deleting or committing them.

## Classification by area

| area | status | disposition |
|---|---|---|
| Oban delivery files (tracked, deleted) | D | AWAITING D-3 approval |
| freedom-gym / Z.ai tests (tracked, deleted) | D | AWAITING D-3 approval |
| Durable delivery modules (untracked) | ?? | additive; replacement for the deleted Oban delivery. Present on disk: lib/ash_a2a/delivery.ex, lib/ash_a2a/delivery/durable.ex, lib/ash_a2a/delivery/durable_authority.ex, lib/ash_a2a/durability/durable_server.ex, lib/ash_a2a/receipt_outbox.ex, lib/ash_a2a/consequence_kernel/effect_claim_store/durable_file.ex |
| Security profile / boot (modified, new tests) | M, ?? | additive; strict-boot court at test/ash_a2a/security_profile/strict_boot_test.exs |
| Remaining modified files (about 126) | M | non-deleting; classify per area in the ledger |
| Remaining untracked files (about 56) | ?? | must be `git add`ed explicitly by path, never `git add -A` |

## Deletion gate (D-3)

13 tracked deletions: all AWAITING D-3 approval. Required evidence before approval:
the untracked replacement for each deleted Oban delivery file exists and is tracked, and
each deleted freedom-gym/Z.ai test has a named replacement test or an explicit retirement
reason. Until then, restore-or-keep: do not commit the deletions.

## Oban consumer check

A search of ash_a2a lib/test/docs for `AshPPlan.Oban` found no references. mix.exs still
declares ash_pplan as optional (path or `~> 26.11`); see the ash_pplan disposition for the
Oban to Scheduler replacement.

## Per-file ledger

BLOCKED: awaiting `git status --porcelain` output from the coordinator.
