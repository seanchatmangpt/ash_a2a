# Lane K clearing gate receipt

Standing: UNVERIFIED

Files: lib/ash_a2a/authority/clearing_gate.ex, test/ash_a2a_clearing_gate_test.exs.

Read-verified: contract order (fetch, Binding.check, owner/stage/idempotency/plan/scope,
claim_actuation, PPlan.dispatch, release on failure) against ReceiptStore.Memory, Binding,
PPlan source.

UNVERIFIED (no compile/test run): Receipt.finalize with `{:ok, map}` reply; re-commit of a
tampered receipt via Memory.commit; Memory.release_actuation owner semantics; refusal-class
atoms in `__sa2a_refusal_codes__` vs any conformance sweep; success path stops at PPlan's
typed missing-store error (no real ash_pplan plan built).

NEEDS ash.codegen: no.
