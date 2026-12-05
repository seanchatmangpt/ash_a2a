# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

import Config

config :ash_a2a, ash_domains: [AshA2A.Test.Fixture.Domain]

# test/support/fixture.ex defines many single-purpose fixture domains; they are
# not registered app domains, so inclusion validation is noise under
# --warnings-as-errors in MIX_ENV=test.
config :ash, :validate_domain_config_inclusion?, false

# Real Phoenix.Presence host config for
# AshA2A.RuntimeProvidersIntegrationTest -- exercises
# AshA2A.Topology.Presence against a real Presence module backed by a real
# Phoenix.PubSub.
config :ash_a2a, AshA2A.Test.PresenceFixture, pubsub_server: AshA2A.Test.PubSubFixture

# req_llm's default Finch pool (stream_pool_size: 1, stream_pool_count: 16)
# genuinely bottlenecked test/ash_a2a_zai_concurrency_ocel_test.exs's real
# 50-way concurrent Z.AI dispatch -- a real NimblePool checkout timeout was
# hit and diagnosed, not guessed in advance. Raised so this repo's test
# suite can actually validate real HTTP-level concurrency at the scale it
# claims, not just claim it via `max_concurrency:` alone.
config :req_llm, stream_pool_size: 60, stream_pool_count: 4

# Role-based LLM provider resolution (AshA2A.LLMProfiles) -- the only place
# a real provider/model string is named. Ash actions reference the role
# (:semantic_reasoner), never this config's contents directly.
config :ash_a2a, :llm_profiles,
  semantic_reasoner: [
    provider: :zai_coder,
    model: "glm-5.3-flash",
    max_tokens: 4096
  ]

# GAP D -- real Oban delivery qualification
# (test/ash_a2a/oban_delivery_qualification_test.exs). AshA2A.Test.Repo is
# the real Ecto.Repo AshA2A.Delivery.Oban.enqueue/3 and a real Oban.Worker
# are exercised against (real oban_jobs table via Oban.Migrations.up/0,
# real Oban.insert/2, real Oban.Testing.perform_job/2) -- pointed at this
# release cycle's dedicated, already-running local Postgres instance. Not
# started or managed by this test suite itself; the test's own setup_all
# checks reachability for real before starting the repo.
config :ash_a2a, ecto_repos: [AshA2A.Test.Repo]

config :ash_a2a, AshA2A.Test.Repo,
  hostname: "localhost",
  port: 55432,
  username: "postgres",
  password: "postgres",
  database: "ash_a2a_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool_size: 4

# RFC-SA2A-001 S29 capability grants. `AshA2A.Authority.Grant`'s default
# policy is the fail-closed `:broker` -- a transport-authenticated caller
# holds authority for a `:change`/`:external_do` capability only when a real
# broker grant for that exact (principal, capability) pair stands. Named
# explicitly here rather than relying on the default, so this suite states
# which policy it is actually exercising.
#
# The broker process itself is started in `test/test_helper.exs`; tests issue
# their own real grants into it via
# `AshA2A.Test.AuthorityGrantCase.grant!/1`.
config :ash_a2a, c2_allow_test_plug: true

config :ash_a2a, :authority_policy, :broker
config :ash_a2a, :authority_broker, AshA2A.Authority.Broker.InMemory

# SEC-05 makes authenticated callers the production default. The pre-SEC-05
# agent/dispatch tests exercise skills with no verified identity; the
# transport court passes `require_authenticated_caller: true` explicitly per
# case, so fail-closed behavior stays witnessed there.
config :ash_a2a, :require_authenticated_caller, false

# Test-only: anonymous callers are denied, matching the library default.
# Suites that drive a transport authenticate explicitly (a real
# AshA2A.Protocol.Plug.Auth pass or put_identity/2); a suite that needs
# anonymous callers must pass `allow_anonymous: true` as a per-plug option.
# The default-false path is proven by
# test/ash_a2a/transport/allow_anonymous_court_test.exs.
config :ash_a2a, :allow_anonymous, false

# CR2 (v26.10.2): `:chicago_topology_root` has no library default anymore —
# unset refuses `:chicago_topology_root_unset`. The suite pins the checkout
# itself (machine-independent); the v26.9.17 topology court self-skips when
# its 11 sibling repos are absent under the configured root.
config :ash_a2a, :chicago_topology_root, File.cwd!()

# Reply-token MAC key for AshA2A.Email.Brief (test only; production sets its own, >= 32 bytes).
config :ash_a2a, :email_token_key, "test-only-email-token-key-0123456789abcdef"
