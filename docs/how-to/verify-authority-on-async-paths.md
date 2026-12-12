# How to verify authority on async delivery paths

A grant revoked between the moment a command was enqueued and the moment a
worker picks it up must not actuate. On the synchronous path this is
automatic — `AshA2A.CommandBus.admit/2` consults the broker per call. On
an **async** path it is your worker's job: the queue payload carries an
enqueue-time snapshot, and `CommandBus` cannot know how stale it is.

The Oban delivery adapter and its authority helper were retired from `lib/`
(this library carries no Postgres or Oban dependency). The contract below is
unchanged and applies to any host-owned queue.

This matters enough that the v26.9.17 hardening pass specifically audited
it: this repo's own shipped reference worker
(`test/support/command_worker.ex`) was found not re-verifying live authority —
a revoked-but-unexpired authority could still actuate through it. See the
CHANGELOG under `[26.9.17]` and
`docs/archive/reports/chicago-benchmark-report.md`'s "Hardening findings"
section for the original finding.

## 1. Enqueue with an authority snapshot

Build the queue payload from an admitted `AshA2A.Command`: an **enqueue-time
snapshot** of identity, capability, input, and authority. Queue acceptance is
delivery, not execution; the command still has to survive admission again on
the other side. Your host app owns the queue — the library starts none.

## 2. Reconstruct, peek, and re-verify in the worker

The three moves that matter (see `test/support/command_worker.ex` for the
fixture-realistic version):

1. **Reconstruct the authority from the payload**: a faithful-but-static
   replay that restores the token id and expiry exactly as enqueued.
2. **Peek the receipt store before re-verifying**: an already-durable
   receipt for this `command_id` means this is redelivery of an
   already-actuated command (at-least-once delivery). Replaying it is
   correct and must not fail on a grant legitimately revoked *after* the
   consequence happened — revoking authority never invalidates evidence of
   a consequence that already happened.
3. **Re-verify live** only when there is no receipt yet: refuse
   `:authority_expired` before even querying the broker, then re-query the
   *same* broker the synchronous path consults — a since-revoked grant
   comes back refused (`:authority_stale`), and the job fails visibly
   instead of actuating.

A `nil` authority in, `nil` out is deliberate: an unauthenticated command was
never grant-eligible, and `CommandBus.admit/2` already refuses it
`:authority_required` downstream.

## 3. Observe that revocation works

Every decision emits `[:ash_a2a, :authority, :decision]`, and every grant
lifecycle change emits `[:ash_a2a, :authority, :grant, :issue | :revoke |
:renew]` (see the [telemetry reference](../reference/telemetry.md)). A
drill worth running in staging: revoke a grant
(`AshA2A.Authority.Grant.revoke(subject, capability_id)`), enqueue a
command for that principal, and confirm the worker refuses `:authority_stale`
in your telemetry — that is the whole guarantee this how-to exists for.

## See also

- [Authenticate inbound A2A requests](authenticate-agent-requests.md) —
  the synchronous-path half of the same model.
- `test/support/command_worker.ex` — the reference worker.
