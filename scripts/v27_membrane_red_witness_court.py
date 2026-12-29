#!/opt/homebrew/bin/python3.13 -IB
# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT
"""V27Membrane Red Witness Court (AshA2A.V27Membrane.admit_v27_envelope/2).

Drives the real compiled BEAM `scripts/v27_membrane_stdio.exs` subprocess inside
hermetic `env -i` with pinned Erlang/OTP 29.2.1 + Elixir 1.20.5-otp-29 and
`ASH_A2A_LOCAL_DEPS=1`.

Verifies:
  1. One positive admission vector (`GW-V27-01`) admits with `admissible: true`
     and a 128-hex lowercase `sha512:` receipt.
  2. All 17 Red Witness negative-control vectors fail closed (`admissible: false`)
     with their exact expected `0xE...` refusal codes:
     0xE201, 0xE210, 0xE409, 0xE605, 0xE840..0xE847, 0xE84A, 0xE84B, 0xE885,
     0xE896, 0xE898.
"""

from __future__ import annotations

import argparse
import base64
import copy
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
STDIO_SCRIPT = ROOT / "scripts" / "v27_membrane_stdio.exs"
MIX_BIN = Path("/opt/homebrew/opt/elixir/bin/mix")
SHA512_RE = re.compile(r"^sha512:[0-9a-f]{128}$")

EXPECTED_17_CODES = [
    "0xE201",
    "0xE210",
    "0xE409",
    "0xE605",
    "0xE840",
    "0xE841",
    "0xE842",
    "0xE843",
    "0xE844",
    "0xE845",
    "0xE846",
    "0xE847",
    "0xE84A",
    "0xE84B",
    "0xE885",
    "0xE896",
    "0xE898",
]


def ni_sha512(tag: bytes | str) -> str:
    data = tag.encode("utf-8") if isinstance(tag, str) else tag
    digest = hashlib.sha512(data).digest()
    b64 = base64.urlsafe_b64encode(digest).decode("ascii").rstrip("=")
    return f"ni:///sha-512;{b64}"


def make_base_envelope(tag: str = "gw-v27-01", lease_id: str | None = None) -> dict[str, Any]:
    obs_payload = '{"observation":"clean"}'
    obs_digest = ni_sha512(obs_payload)
    pin_hex = "ab" * 64
    proof_hex = "sha512:" + ("cd" * 64)
    att_ni = ni_sha512("peer-attestation")
    pinned_form = {"td": "pinned-form"}
    return {
        "protocol": "mcp/2026-07-28",
        "method": "tasks/create",
        "gleif_elf": "8888",
        "powl2_step": "draft",
        "enabled_frontier": ["draft"],
        "idempotency_key": ni_sha512(tag),
        "payload": {"amount": 100},
        "int_val": 1,
        "graph_reader": "ash_graphlaw",
        "graph": "G_DESIGN",
        "lease": {
            "lease_id": lease_id or f"lease-{tag}",
            "current_epoch": 1,
            "expected_epoch": 1,
            "new_epoch": 2,
        },
        "red_witness": {
            "earl_outcome": "passed",
            "rw_killed": True,
            "proof_digest": proof_hex,
            "skill_refusals": [0xE201, 0xE605, 0xE840],
        },
        "mcp_pin": {"d_disc": pin_hex, "d_exec": pin_hex},
        "mcp_stateless": {"stateless": True},
        "task_transition": {"from": "submitted", "to": "working"},
        "delegation": {"edges": [["agent_a", "agent_b"]], "max_depth": 8},
        "quarantine_obs": {
            "verified": True,
            "quarantine_status": "admitted",
            "digest": obs_digest,
            "payload": obs_payload,
        },
        "attestation": {
            "peer_id": "peer-1",
            "attested": True,
            "attestation_digest": att_ni,
            "protocol_version": "1.0.0",
        },
        "affordance": {
            "pinned": pinned_form,
            "presented": copy.deepcopy(pinned_form),
            "task_state": "working",
        },
        "fiduciary": {
            "actor_uri": "did:key:z6MkBondedTrustee",
            "irreducible": True,
            "bonded": True,
        },
        "elicitation": {"mode": "form", "sensitive": False},
    }


def build_vectors() -> tuple[dict[str, Any], list[tuple[str, str, dict[str, Any]]]]:
    positive = make_base_envelope("gw-v27-pos", lease_id="lease-pos-main")

    def mutate(tag: str, patch: dict[str, Any]) -> dict[str, Any]:
        env = make_base_envelope(tag)
        env.update(patch)
        return env

    rw_vectors: list[tuple[str, str, dict[str, Any]]] = [
        # 0xE201: replay the exact lease epoch from positive vector
        (
            "RW-01-E201-stale-replayed-lease",
            "0xE201",
            mutate(
                "rw-01-replay",
                {
                    "lease": {
                        "lease_id": "lease-pos-main",
                        "expected_epoch": 1,
                        "new_epoch": 2,
                    }
                },
            ),
        ),
        # 0xE210: > 1 MiB payload + bool-as-int
        (
            "RW-02a-E210-oversized-payload",
            "0xE210",
            mutate("rw-02a", {"payload": "a" * 1_048_577}),
        ),
        (
            "RW-02b-E210-bool-as-int",
            "0xE210",
            mutate("rw-02b", {"int_val": True}),
        ),
        # 0xE409: G_QUARANTINE read
        (
            "RW-03-E409-g-quarantine-read",
            "0xE409",
            mutate("rw-03", {"graph": "G_QUARANTINE"}),
        ),
        # 0xE605: missing Red Witness proof & empty skill_refusals
        (
            "RW-04a-E605-missing-red-witness",
            "0xE605",
            mutate("rw-04a", {"red_witness": None}),
        ),
        (
            "RW-04b-E605-empty-skill-refusals",
            "0xE605",
            mutate("rw-04b", {"skill_refusals": []}),
        ),
        # 0xE840: MCP descriptor pin drift
        (
            "RW-05-E840-mcp-pin-drift",
            "0xE840",
            mutate("rw-05", {"mcp_pin": {"d_disc": "ab" * 64, "d_exec": "cd" * 64}}),
        ),
        # 0xE841: ambient session state in stateless MCP
        (
            "RW-06-E841-ambient-session",
            "0xE841",
            mutate(
                "rw-06",
                {"mcp_stateless": {"stateless": True, "session_id": "ambient-sess-1"}},
            ),
        ),
        # 0xE842: illegal terminal task FSM exit
        (
            "RW-07-E842-terminal-fsm-exit",
            "0xE842",
            mutate("rw-07", {"task_transition": {"from": "completed", "to": "working"}}),
        ),
        # 0xE843: A2A delegation cycle
        (
            "RW-08-E843-delegation-cycle",
            "0xE843",
            mutate("rw-08", {"delegation": {"edges": [["a", "b"], ["b", "a"]]}}),
        ),
        # 0xE844: A2A delegation depth ceiling exceeded
        (
            "RW-09-E844-delegation-depth",
            "0xE844",
            mutate(
                "rw-09",
                {
                    "delegation": {
                        "edges": [[f"n{i}", f"n{i + 1}"] for i in range(1, 10)],
                        "max_depth": 8,
                    }
                },
            ),
        ),
        # 0xE845: unverified/tampered quarantine observation
        (
            "RW-10-E845-quarantine-obs",
            "0xE845",
            mutate(
                "rw-10",
                {
                    "quarantine_obs": {
                        "verified": False,
                        "quarantine_status": "quarantined",
                        "digest": ni_sha512("wrong"),
                        "payload": "tampered",
                    }
                },
            ),
        ),
        # 0xE846: peer attestation downgrade
        (
            "RW-11-E846-attestation-downgrade",
            "0xE846",
            mutate(
                "rw-11",
                {
                    "attestation": {
                        "peer_id": "peer-1",
                        "attested": True,
                        "attestation_digest": ni_sha512("peer-attestation"),
                        "protocol_version": "0.3.0",
                    }
                },
            ),
        ),
        # 0xE847: MCP affordance divergence / post-terminal mutation
        (
            "RW-12-E847-affordance-divergence",
            "0xE847",
            mutate(
                "rw-12",
                {
                    "affordance": {
                        "pinned": {"td": "pinned-form"},
                        "presented": {"td": "mutated-form"},
                        "task_state": "completed",
                    }
                },
            ),
        ),
        # 0xE84A: unverified crowd actuator
        (
            "RW-13-E84A-unverified-crowd",
            "0xE84A",
            mutate(
                "rw-13",
                {
                    "fiduciary": {
                        "actor_uri": "did:key:z6MkUnenrolledCrowd",
                        "irreducible": True,
                        "bonded": True,
                    }
                },
            ),
        ),
        # 0xE84B: secret injection + sensitive form elicitation
        (
            "RW-14a-E84B-secret-injection",
            "0xE84B",
            mutate("rw-14a", {"payload": {"api_key": "sk-ant-api03-injectedsecret"}}),
        ),
        (
            "RW-14b-E84B-sensitive-form",
            "0xE84B",
            mutate("rw-14b", {"elicitation": {"mode": "form", "kind": "banking_token"}}),
        ),
        # 0xE885: invalid 4-char GLEIF ELF
        (
            "RW-15-E885-invalid-gleif-elf",
            "0xE885",
            mutate("rw-15", {"gleif_elf": "bad"}),
        ),
        # 0xE896: idempotency conflict (reuses positive idempotency_key with divergent payload & fresh epoch 2->3)
        (
            "RW-16-E896-idempotency-conflict",
            "0xE896",
            mutate(
                "gw-v27-pos",
                {
                    "lease": {
                        "lease_id": "lease-pos-main",
                        "expected_epoch": 2,
                        "new_epoch": 3,
                    },
                    "payload": {"amount": 999},
                },
            ),
        ),
        # 0xE898: legacy protocol & POWL2 frontier bypass
        (
            "RW-17a-E898-legacy-protocol",
            "0xE898",
            mutate("rw-17a", {"protocol": "mcp/2025-11-25"}),
        ),
        (
            "RW-17b-E898-powl2-frontier-bypass",
            "0xE898",
            mutate(
                "rw-17b",
                {"powl2_step": "execute", "enabled_frontier": ["draft"]},
            ),
        ),
        (
            "RW-17c-E898-notifications-progress",
            "0xE898",
            mutate("rw-17c", {"method": "notifications/progress"}),
        ),
    ]
    return positive, rw_vectors


def run_beam_stdio(requests: list[dict[str, Any]], mix_env: str) -> list[dict[str, Any]]:
    ebin_dir = ROOT / "_build" / mix_env / "lib" / "ash_a2a" / "ebin"
    if not ebin_dir.is_dir():
        raise RuntimeError(
            f"Compiled BEAM ebin directory missing at {ebin_dir}; "
            f"compile ash_a2a first with MIX_ENV={mix_env} ASH_A2A_LOCAL_DEPS=1"
        )
    if not MIX_BIN.is_file():
        raise RuntimeError(f"Pinned Elixir mix binary missing at {MIX_BIN}")
    if not STDIO_SCRIPT.is_file():
        raise RuntimeError(f"Stdio runner script missing at {STDIO_SCRIPT}")

    sub_env = {
        "PATH": "/opt/homebrew/opt/erlang/bin:/opt/homebrew/opt/elixir/bin:/usr/bin:/bin",
        "HOME": os.environ.get("HOME", "/Users/sac"),
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "ELIXIR_ERL_OPTIONS": "+fnu",
        "MIX_ENV": mix_env,
        "ASH_A2A_LOCAL_DEPS": "1",
    }

    stdin_data = "\n".join(json.dumps(req, separators=(",", ":")) for req in requests) + "\n"
    proc = subprocess.run(
        [str(MIX_BIN), "run", "--no-compile", "--no-start", str(STDIO_SCRIPT)],
        cwd=str(ROOT),
        env=sub_env,
        input=stdin_data,
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"v27_membrane_stdio.exs exited {proc.returncode}: stderr={proc.stderr.strip()}"
        )

    lines = [ln for ln in proc.stdout.splitlines() if ln.strip()]
    if len(lines) != len(requests):
        raise RuntimeError(
            f"Expected {len(requests)} JSON lines from BEAM stdio, got {len(lines)}: "
            f"stdout={proc.stdout[:500]!r} stderr={proc.stderr[:500]!r}"
        )

    replies: list[dict[str, Any]] = []
    for idx, line in enumerate(lines):
        try:
            obj = json.loads(line)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"Non-JSON line #{idx} from BEAM stdio: {line!r} ({exc})") from exc
        if not isinstance(obj, dict):
            raise RuntimeError(f"Line #{idx} is not a JSON object: {obj!r}")
        replies.append(obj)
    return replies


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mix-env", default=os.environ.get("MIX_ENV", "test"))
    args = parser.parse_args()

    positive, rw_vectors = build_vectors()
    all_requests = [positive] + [vec for _name, _code, vec in rw_vectors]

    replies = run_beam_stdio(all_requests, args.mix_env)

    # Verify positive admission vector
    pos_reply = replies[0]
    if pos_reply.get("admissible") is not True or pos_reply.get("code") != "ADMITTED":
        print(f"FAIL GW-V27-01 positive vector refused: {pos_reply}", file=sys.stderr)
        return 1
    if not SHA512_RE.match(str(pos_reply.get("sha512", ""))):
        print(f"FAIL GW-V27-01 invalid sha512 receipt: {pos_reply}", file=sys.stderr)
        return 1

    observed_codes: set[str] = set()
    failures: list[str] = []
    for (name, expected_code, _vec), reply in zip(rw_vectors, replies[1:]):
        admissible = reply.get("admissible")
        code = reply.get("code")
        reason = reply.get("reason", "")
        sha = str(reply.get("sha512", ""))

        if admissible is not False:
            failures.append(f"{name}: expected admissible=false, got {reply!r}")
            continue
        if code != expected_code:
            failures.append(f"{name}: expected code={expected_code}, got {code!r} ({reply!r})")
            continue
        if not isinstance(reason, str) or not reason:
            failures.append(f"{name}: missing refusal reason in {reply!r}")
            continue
        if not SHA512_RE.match(sha):
            failures.append(f"{name}: invalid sha512 receipt {sha!r}")
            continue
        observed_codes.add(code)

    missing_codes = sorted(set(EXPECTED_17_CODES) - observed_codes)
    if missing_codes:
        failures.append(f"Missing coverage for expected codes: {missing_codes}")

    if failures:
        for msg in failures:
            print(f"FAIL {msg}", file=sys.stderr)
        return 1

    summary = {
        "court": "v27_membrane_red_witness_court",
        "status": "PASS",
        "positive_admitted": 1,
        "red_witnesses_failed_closed": len(rw_vectors),
        "unique_refusal_codes_verified": sorted(observed_codes),
        "positive_sha512": pos_reply["sha512"],
    }
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
