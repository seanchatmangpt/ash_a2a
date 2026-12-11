# divergences

Standing: UNVERIFIED

## DIV-A2A-01

Class: Plumbing Divergence

AshAi-backed live LLM fixtures and their tests were removed on 2026-12-08
because the Hex package ash_ai lists ash_postgres as an optional dependency,
leaving the substring in mix.lock and violating the zero-Postgres lock gate;
req_llm remains for non-AshAi LLM profiles; restoring them requires an ash_ai
release without the optional ash_postgres edge or an RDBMS-free fork.

Removed files (all absent on disk; commit bc852d8d later deleted the whole
pre-court suite, so no live court covers LLM profiles):

- test/support/llm_profiles_fixture.ex
- test/support/freedom_gym_llm_fixture.ex
- test/ash_a2a_freedom_gym_llm_test.exs
- test/ash_a2a_freedom_gym_zai_test.exs
- test/ash_a2a_zai_concurrency_ocel_test.exs

Formerly trimmed: test/ash_a2a_llm_profiles_test.exs (deleted in bc852d8d; its
two config-resolution tests no longer exist).

## DIV-A2A-02

Class: Admission Divergence

Standing: UNVERIFIED

The principal gate is fail-closed: a request with no resolved principal is
refused. Test fixtures and embedders that relied on anonymous access must opt in
explicitly; there is no implicit anonymous pass.

## DIV-A2A-03

Class: Bounds Divergence

Standing: UNVERIFIED

List page_size is clamped: the default is 50 and the maximum is 100. Requests
above 100 are reduced to 100 rather than refused.

## DIV-A2A-04

Class: Wire Divergence

Standing: UNVERIFIED

The streaming payload is split into StreamResponse (spec-shaped frames) and
StreamResponseExt (extension frames). Consumers expecting a single unified
stream type must handle both.

## DIV-A2A-06

Class: Authority Divergence

Standing: UNVERIFIED

Surface: Authority.Broker.verify/2. An AshA2A.Authority is an unsigned
in-process bearer struct, so a forged struct with a fresh token id verifies
unless the broker issued or tombstoned that id. Evidence: former court
test/ash_a2a/authority_forge_court_test.exs was deleted in bc852d8d (absent on
disk); no live court re-pins the forgery (UNVERIFIED). Close condition: signed authority
(MAC under a broker key) verified on every verify/2.

## DIV-A2A-05

Class: Profile Divergence

Standing: PARTIAL

The strict profile is unmet by embedders: Loupe runs with :legacy_compat, so
strict-profile conformance is not exercised in that embedding.
