# PPLAN-SAGA-RFC-0001: Compensated Partial-Order Workflows and Asynchronous Agent Membrane

- **Status:** Standards Track (`v1.0.0`, 2026-12-16)
- **Constitutional Anchor:** `GENESIS.ttl` (`urn:oid:1.3.6.1.4.1.0.20.0`) & `GALL.ttl` (`C0 -> C4`)
- **Digest Canon:** `ni:///sha-512;od6LOOvr_0tYyu95IBo04FmFiiq1_GfHoDwHCjROzhZ7nXktIGHeiMjqbpKMYri5UudFMmPuncOqowviHjGDUw`
- **IPR Posture:** BCP 79 (RFC 8179) royalty-free, non-assert open specification.

## 1. Scope and Normative Conventions

The key words `MUST`, `MUST NOT`, `SHALL`, `SHALL NOT`, and `MAY` follow BCP 14 (RFC 2119 and RFC 8174).

This specification defines a language-neutral wire contract for separable partial-order workflows, reverse-causal saga compensation, and asynchronous agent membranes.

Every refusal guarantees zero lease advancement (`delta_e = 0`) and an empty admitted delta (`delta_S = empty`).

## 2. Partial-Order Workflow Soundness and Single-Pivot Sagas (`0xE890`, `0xE891`, `0xE897`)

Every workflow graph SHALL form a separable partial-order tree over activities, silent temporal waits (`tau`), sequences, acyclic choices, and bounded loops.

1. Refuse cyclic choice graphs and non-separable workflow nets at compile time with `0xE890`.
2. Require every `COMPENSABLE` forward step to declare an idempotent `known_compensator` (`0xE891`).
3. Permit at most one `PIVOT` step per saga chain and pair it with a Contrary-to-Duty escalation route (`0xE891`).
4. Require every step after a `PIVOT` step to declare `RETRIABLE` idempotent semantics.
5. Append immutable `COMPENSATED`, `COUNTER_ACTION_RECORDED`, or `ALGEDONIC_ESCALATION` receipts without erasing history (`0xE897`).

## 3. Segmented Execution Across Temporal and Human Pauses

Every silent temporal wait or `INPUT_REQUIRED` pause splits forward execution at a clean durability boundary.

1. Persist the admitted `CONSTRUCT8` delta, serialized compensator inputs, and detached `FORWARD` receipt before waiting.
2. Release the active execution frame and hibernate on an absolute monotonic deadline.
3. On cancel, timeout, or authority revocation, hydrate from the nearest compressed snapshot and run reverse-causal compensation.

```cddl
saga-receipt-envelope = {
  prior_state_uri: tstr,        ; ni:///sha-512;<86-char-base64url>
  admitted_delta_uri: tstr,     ; ni:///sha-512;<86-char-base64url>
  new_state_uri: tstr,          ; ni:///sha-512;<86-char-base64url>
  idempotency_key: tstr,        ; ni:///sha-512;<86-char-base64url>
  lease_epoch: uint,            ; strict +1 monotonic increment
  lease_nonce: bstr .size 32,   ; single-use fencing nonce
  proper_time_ns: int,          ; monotonic proper time
  tzdb_pin_uri: tstr,           ; pinned RFC 9636 TZif digest
  receipt_kind: "FORWARD" / "COMPENSATED" / "COUNTER_ACTION_RECORDED" / "ALGEDONIC_ESCALATION",
  ? compensates_receipt_uri: tstr,
  ? triggering_refusal_code: uint,
  verdict_mask: 127,            ; 0x7F required for ADMIT
  crypto_profile_uri: tstr,     ; urn:oid:1.3.6.1.4.1.0.20.1 or .20.2
}
```

## 4. Bijective A2A v1.0 and MCP 2026-07-28 Task Projection (`0xE896`, `0xE898`, `0xE549`, `0xE885`)

The agent membrane SHALL expose only verified partial-order frontier steps. Unbound mutating actions SHALL fail build verification with `0xE898`.

| A2A v1.0 State (8) | MCP 2026-07-28 State (5) | Substate Preservation |
| --- | --- | --- |
| `submitted`, `working` | `working` | Exact A2A substate tag preserved |
| `input_required`, `auth_required` | `input_required` | Exact wait-kind tag preserved |
| `completed` | `completed` | Terminal success |
| `failed`, `rejected` | `failed` | Admission refusal vs mid-run failure preserved |
| `canceled` | `cancelled` | Terminal reverse-causal unwind |

1. Refuse reused idempotency keys with mismatched request payloads with `0xE896`.
2. Strip private vault triples before outbound transmission and refuse leaks with `0xE549`.
3. Validate four-character ISO 20275 GLEIF ELF entity bulkheads and refuse invalid codes with `0xE885`.
4. Enforce discovery-to-execution digest pins (`0xE840`), acyclic bounded delegation (`0xE843`/`0xE844`), and affordance-state alignment (`0xE847`).

## 5. Cryptographic Agility and Monotonic Checkpoint Progression (`0xE820`–`0xE824`, `0xE871`–`0xE873`)

Profiles `urn:oid:1.3.6.1.4.1.0.20.1` and `urn:oid:1.3.6.1.4.1.0.20.2` are mutually exclusive (`0xE824`).

Every receipt digest SHALL use untruncated FIPS 180-4 SHA-512 serialized as an 86-character unpadded Base64url `ni:///sha-512;` URI.

1. Refuse SHA-256, SHA-384, BLAKE3, RSA, ECDSA P-256, ML-DSA-65, and ML-KEM-768 with `0xE820`.
2. Seal all seven vertical legs of `GALL.ttl` checkpoint `C0` (`0xE871`) before promoting `C1` through `C4` (`0xE872`).
3. Verify detached receipt chains offline with zero network egress in under five seconds.
