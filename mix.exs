# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.MixProject do
  use Mix.Project

  @version "26.12.1"

  # Whole-suite line-coverage floor, enforced by `mix test.all --cover`.
  @coverage_threshold 75

  def cli do
    [
      preferred_envs: [
        "test.v1_1": :test,
        "test.all": :test,
        "test.serial": :test,
        "test.live": :test,
        "test.serial.shard": :test,
        "test.serial.solo": :test,
        "ash_a2a.sim": :test,
        muzak: :test,
        "muzak.sec": :test
      ]
    ]
  end

  def project do
    [
      app: :ash_a2a,
      version: @version,
      source_url: "https://github.com/seanchatmangpt/ash_a2a",
      homepage_url: "https://hexdocs.pm/ash_a2a/",
      elixir: "~> 1.20",
      description: description(),
      package: package(),
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      # Mutation-testing oracle scope. Unset = whole `test/` tree. Example:
      #   MUZAK_TEST_PATHS=test/ash_a2a/protocol/plug MIX_ENV=test mix muzak.sec
      test_paths: muzak_test_paths(),
      deps: deps(),
      docs: docs(),
      aliases: aliases(),
      test_coverage: test_coverage(),
      # :mix and :ex_unit in the PLT so lib/mix/tasks/* modules type-check.
      dialyzer: [plt_add_apps: [:mix, :ex_unit]]
    ]
  end

  defp aliases do
    [
      # `mix test` is the fast default and skips the `:serial` files
      # (`async: false` for shared-state reasons). `mix test.all` is the full
      # suite CI runs. `--include serial` cancels the earlier `--exclude
      # serial`; the trailing excludes re-apply the machine-conditional
      # exclusions from test/test_helper.exs, which `--include serial` would
      # otherwise override.
      # The tier tags are excluded too: files tagged only `:serial_shard` /
      # `:serial_solo` carry no `:serial` tag, so excluding `:serial` alone let
      # them run in the default tier and again in their own lane.
      test: "test --exclude serial --exclude serial_shard --exclude serial_solo --exclude slow",
      "test.v1_1":
        "test test/ash_a2a_v1_1_proto_corpus_test.exs test/protocol_codec_v1_1_test.exs test/card_dsl_v1_1_fields_test.exs test/dsl_verifiers_v1_1_test.exs test/task_generation_lifecycle_test.exs test/sse_generation_frames_test.exs test/generation_plug_wiring_test.exs test/generation_gating_courts_test.exs test/http_json_generation_stream_test.exs test/http_json_live_session_test.exs test/live_session_streaming_test.exs test/grpc_live_session_test.exs test/client_live_transport_test.exs test/push_config_protocol_version_test.exs test/ash_a2a_byte_server_conformance_test.exs --include serial --include serial_shard --include serial_solo",
      # Runs every tier (standard, serial, serial_shard, serial_solo, slow,
      # graphlaw, graphlaw_engine, sibling_repos); tags unavailable on this
      # machine are excluded by test/test_helper.exs with a printed reason.
      "test.all":
        "test --include serial --include serial_shard --include serial_solo --include slow --include graphlaw --include graphlaw_engine --include sibling_repos",
      "test.serial": "test --only serial --only serial_shard --only serial_solo",
      # Live, paid, networked LLM round-trips: explicit opt-in only.
      "test.live": "cmd ASH_A2A_LIVE_LLM=1 mix test --include serial --only external_api",

      # `:serial` splits into two disjoint positive tags (ExUnit `--only` does
      # not intersect with `--exclude` for another tag):
      #   :serial_solo  - host-level shared resources (fixed port, :peer
      #                   nodes, native subprocess); run in
      #                   one invocation, never sharded.
      #   :serial_shard - VM-local shared state; safe to shard with
      #                   `MIX_TEST_PARTITION=<n> mix test.serial.shard --partitions <N>`.
      "test.serial.shard": "test --only serial_shard",
      "test.serial.solo": "test --only serial_solo",

      # Compile with stdout redirected to stderr first, so `ref=$(mix
      # ash_a2a.standing_ref)` captures only the SHA on a cold `_build`.
      "ash_a2a.standing_ref": [&compile_on_stderr/1, "ash_a2a.standing_ref"],

      # One-command quality gate; stages are selectable, e.g.
      #   CHECK_STAGES=compile,test mix check
      # See `.check.exs` for the stage list.
      check: "run .check.exs",

      # Mutation testing over the auth/verify surface, scoped by `.muzak.exs`.
      # Bound runs: `MIX_ENV=test mix muzak.sec --mutations 25`.
      "muzak.sec": ["muzak"]
    ]
  end

  # Same redirect as `Mix.Tasks.AshA2a.StandingRef.on_stderr/1`, which cannot
  # be called here: on a cold `_build` that module does not exist yet.
  defp compile_on_stderr(_args) do
    stdout = Process.group_leader()
    Process.group_leader(self(), Process.whereis(:standard_error))

    try do
      Mix.Task.run("compile", [])
    after
      Process.group_leader(self(), stdout)
    end
  end

  defp docs do
    [
      main: "readme",
      extras:
        Enum.map(
          [
            # Project
            "README.md",
            "CHANGELOG.md",
            "usage-rules.md",
            "CONTRIBUTING.md",
            "CODE_OF_CONDUCT.md",
            "SECURITY.md",
            "LICENSE",
            # Tutorials
            "docs/tutorials/getting-started.md",
            "docs/tutorials/walk-the-sa2a-thin-waist.md",
            "docs/tutorials/prove-your-agent-with-the-simulation-server.md",
            "documentation/tutorials/a2a-your-first-agent.livemd",
            "documentation/tutorials/secure-your-agent.livemd",
            "documentation/tutorials/stream-and-elicit.livemd",
            # How-to guides
            "docs/how-to/authenticate-agent-requests.md",
            "docs/how-to/verify-authority-on-async-paths.md",
            "docs/how-to/enable-semantic-requests.md",
            "docs/how-to/select-among-plan-packages.md",
            "docs/how-to/construct-from-admitted-semantics.md",
            "docs/how-to/replay-receipt-basis.md",
            "docs/how-to/repair-agent-card-drift.md",
            "docs/how-to/observe-dispatch-with-ocel.md",
            "docs/how-to/use-role-based-llm-resolution.md",
            "docs/how-to/test-your-ash_a2a-app.md",
            "docs/how-to/test-governed-actions.md",
            "docs/how-to/migrate-legacy-to-strict.md",
            "docs/how-to/operate-by-email.md",
            "docs/how-to/secure-an-a2a-deployment.md",
            "docs/how-to/migrate-from-a2a-hex.md",
            "docs/how-to/mount-email-gateway.md",
            "docs/how-to/choose-a-reply-mode.md",
            "docs/how-to/operate-the-event-journal.md",
            "docs/how-to/sign-agent-cards.md",
            "docs/how-to/mount-the-grpc-server-in-your-endpoint.md",
            "docs/how-to/run-the-simulation-server.md",
            "docs/how-to/check-a2a-v1-1-parity.md",
            "docs/how-to/control-the-sim-over-mcp.md",
            "docs/how-to/run-doctor.md",
            "docs/how-to/verify-receipts.md",
            "docs/how-to/optional-dependencies.md",
            "docs/how-to/v1-1-live-and-generations.md",
            "docs/how-to/run-the-copilot-pipeline.md",
            "docs/how-to/approver-apps.md",
            "docs/how-to/release.md",
            # Reference
            "docs/reference/index.md",
            {"documentation/dsls/DSL-AshA2A.md",
             search_data:
               if(Code.ensure_loaded?(Spark.Docs) and Code.ensure_loaded?(AshA2A),
                 do: Spark.Docs.search_data_for(AshA2A),
                 else: []
               )},
            "docs/reference/dsl.md",
            "docs/reference/configuration.md",
            "docs/reference/telemetry.md",
            "docs/reference/mix-tasks.md",
            "docs/reference/a2a-endpoint-contract.md",
            "docs/reference/a2a-spec-version-mapping.md",
            "docs/reference/c2-certificate.md",
            "docs/reference/a2a-v1-conformance.md",
            "docs/reference/a2a-v1-1-conformance.md",
            "docs/reference/performance.md",
            "docs/reference/c2-wire-interop.md",
            "docs/reference/conformance-claim.md",
            "docs/reference/conformance-profiles.md",
            "docs/reference/v1-1-known-divergences.md",
            "docs/reference/tck-suite.md",
            "docs/reference/a2a-error-mapping-decisions.md",
            "docs/reference/c2-compromise-court.md",
            "docs/reference/ingress-attestation.md",
            "docs/reference/module-coverage.md",
            "docs/reference/qme-1.md",
            "docs/reference/security-advisories.md",
            "docs/reference/enterprise.md",
            "docs/reference/conference-sim-model.md",
            "docs/reference/graphlaw-v26.10.28-compat.md",
            "docs/reference/a2a-v1_1-readiness.md",
            "docs/reference/a2a-v1-1-parity-findings.md",
            "docs/reference/a2a-error-coverage.md",
            "docs/reference/agent-card-honesty.md",
            "docs/reference/event-journal.md",
            "docs/reference/environment-setup.md",
            # Explanation
            "docs/explanation/architecture.md",
            "docs/explanation/message-lifecycle.md",
            "docs/explanation/canonical-graph-identity.md",
            "docs/explanation/graphlaw-wasm-integration.md",
            "docs/explanation/pplan-seams.md",
            "docs/explanation/copilot-membrane.md",
            "docs/explanation/closure-implementations.md",
            "docs/explanation/chicago-conformance-court.md"
          ],
          # Entries already shaped as {path, opts} pass through unchanged.
          fn
            {_, _} = entry -> entry
            entry -> {entry, []}
          end
        ),
      groups_for_extras: [
        Project: ~r"README|CHANGELOG|usage-rules|CONTRIBUTING|CODE_OF_CONDUCT|SECURITY|LICENSE",
        Tutorials: ~r"(docs|documentation)/tutorials",
        "How-to guides": ~r"docs/how-to",
        Reference: ~r"docs/reference|documentation/dsls",
        Explanation: ~r"docs/explanation"
      ],
      source_ref: "v#{@version}",
      source_url: "https://github.com/seanchatmangpt/ash_a2a",
      # Pages that name internal (`@moduledoc false`) modules, functions that `use`
      # generates into the host module, or functions that earlier releases removed
      # (the CHANGELOG is history). Every other page must resolve cleanly.
      skip_undefined_reference_warnings_on: [
        "CHANGELOG.md",
        "SECURITY.md",
        "docs/explanation/architecture.md",
        "docs/explanation/message-lifecycle.md",
        "docs/how-to/authenticate-agent-requests.md",
        "docs/how-to/mount-the-grpc-server-in-your-endpoint.md",
        "docs/how-to/observe-dispatch-with-ocel.md",
        "docs/how-to/run-the-simulation-server.md",
        "docs/how-to/secure-an-a2a-deployment.md",
        "docs/how-to/use-role-based-llm-resolution.md",
        "docs/how-to/verify-authority-on-async-paths.md",
        "docs/reference/a2a-spec-version-mapping.md",
        "docs/reference/a2a-v1-1-conformance.md",
        "docs/reference/a2a-v1-1-parity-findings.md",
        "docs/reference/a2a-v1-conformance.md",
        "docs/reference/c2-certificate.md",
        "docs/reference/configuration.md",
        "docs/reference/conformance-profiles.md",
        "docs/reference/dsl.md",
        "docs/reference/event-journal.md",
        "docs/reference/telemetry.md"
      ],
      groups_for_modules: [
        "Getting started": [AshA2A, AshA2A.Agent, AshA2A.Info, AshA2A.Domain, AshA2A.Dsl],
        Protocol: ~r/^AshA2A\.Protocol\./,
        Transports: ~r/^AshA2A\.(Transport|A2ATransport)\./,
        Storage: ~r/^AshA2A\.(TaskStore|ReceiptStore)/,
        Security: ~r/^AshA2A\.(Security|Authority|AuthZEN|SecurityProfile)/,
        Telemetry: ~r/^AshA2A\.Telemetry/,
        "Conformance and assurance":
          ~r/^AshA2A\.(Chicago|Gall|C2|C3|CS2|Twin|ConsequenceKernel|DfCM|Hilt)/
      ]
    ]
  end

  defp description do
    "A Spark.Dsl.Extension that exposes Ash.Resource/Ash.Domain actions as " <>
      "A2A protocol agent skills, compiling a verified AgentCard and " <>
      "dispatching inbound A2A messages to Ash actions."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => "https://github.com/seanchatmangpt/ash_a2a",
        "Changelog" => "https://hexdocs.pm/ash_a2a/changelog.html"
      },
      # Ships lib, the priv subtrees read at runtime, and the docs that back
      # the ExDoc extras. `sa2a_crypto/lib` must ship: `elixirc_paths/1`
      # compiles it into this app (lib/ references SA2ACrypto modules).
      files: ~w(lib
           priv/architecture priv/dfcm priv/graphlaw priv/graphlaw_host priv/proto
           priv/sa2a priv/sa2a_conformance priv/sa2a_conformance_vectors
           priv/sa2a_graphlaw priv/semantic priv/spg_conformance
           mix.exs README.md CHANGELOG.md LICENSE LICENSES REUSE.toml SECURITY.md
           usage-rules.md CONTRIBUTING.md CODE_OF_CONDUCT.md
           documentation/dsls documentation/tutorials
           docs/tutorials/*.md docs/how-to/*.md docs/reference/*.md
           docs/explanation/architecture.md
           docs/explanation/message-lifecycle.md
           docs/explanation/canonical-graph-identity.md
           docs/explanation/graphlaw-wasm-integration.md
           docs/explanation/pplan-seams.md
           docs/explanation/copilot-membrane.md
           docs/explanation/closure-implementations.md
           docs/explanation/chicago-conformance-court.md
           sa2a_crypto/lib) ++ native_package_files()
    ]
  end

  # Coverage gate: `mix test.all --cover` exits 3 below the threshold.
  # Chicago bench/fixture code and test support are not library surface.
  defp test_coverage do
    [
      summary: [threshold: @coverage_threshold],
      ignore_modules: [
        ~r/^AshA2A\.Chicago\.(Bench|Fixtures)\./,
        ~r/^AshA2A\.Test\./
      ]
    ]
  end

  # sa2a_crypto stays independently testable as a nested Mix project, while
  # its runtime modules are vendored into this package (Hex packages cannot
  # depend on local path projects).
  @native_crates ~w(hddl_cli graphlaw_host)
  @doc false
  def native_package_files do
    for crate <- @native_crates,
        file <- ~w(Cargo.toml Cargo.lock rust-toolchain.toml src),
        do: "native/#{crate}/#{file}"
  end

  defp fmam_popcorn?, do: System.get_env("FMAM_POPCORN") == "1"

  defp elixirc_paths(env) do
    cond do
      fmam_popcorn?() ->
        [
          "lib/ash_a2a/task_lifecycle.ex",
          "lib/ash_a2a/consequence_class.ex",
          "lib/ash_a2a/skill.ex",
          "lib/ash_a2a/protocol/task.ex",
          "lib/ash_a2a/protocol/task/status.ex",
          "lib/ash_a2a/protocol/task/delta.ex",
          "lib/ash_a2a/protocol/task/filter.ex",
          "lib/ash_a2a/protocol/task/generation.ex",
          "lib/ash_a2a/protocol/event.ex",
          "lib/ash_a2a/protocol/push_notification_config.ex",
          "lib/ash_a2a/protocol/message.ex",
          "lib/ash_a2a/protocol/part.ex",
          "lib/ash_a2a/protocol/file_content.ex",
          "lib/ash_a2a/protocol/artifact.ex",
          "lib/ash_a2a/protocol/id.ex",
          "lib/ash_a2a/protocol/version.ex",
          "lib/ash_a2a/protocol/agent_extension.ex",
          "lib/ash_a2a/protocol/timeline_entry.ex",
          "lib/ash_a2a/protocol/event_journal.ex",
          "lib/ash_a2a/protocol/task_store.ex",
          "lib/ash_a2a/protocol/task_store/ets.ex",
          "lib/ash_a2a/task_store/event_journal_ets.ex",
          "lib/ash_a2a/authority/source.ex",
          "lib/ash_a2a/authority/source/deny_all.ex",
          "lib/ash_a2a/authority/source/allow_all.ex"
        ]

      env == :test ->
        ["lib", "sa2a_crypto/lib", "test/support", "test/conference_sim"]

      true ->
        ["lib", "sa2a_crypto/lib"]
    end
  end

  # Unset => nil => Mix default ("test"); set => comma-separated scoped oracle.
  defp muzak_test_paths do
    case System.get_env("MUZAK_TEST_PATHS") do
      nil -> nil
      "" -> nil
      paths -> String.split(paths, ",", trim: true)
    end
  end

  def application do
    if fmam_popcorn?() do
      [extra_applications: [:logger, :crypto]]
    else
      [
        extra_applications: [:logger, :crypto],
        mod: {AshA2A.Application, []}
      ]
    end
  end

  # Sibling-checkout override for cross-repo development: with
  # `ASH_A2A_LOCAL_DEPS=1`, :ash_graphlaw and :ash_pplan resolve from
  # ../ash_graphlaw and ../ash_pplan instead of Hex. Versions are unchanged.
  defp local_deps?, do: System.get_env("ASH_A2A_LOCAL_DEPS") == "1"

  # Publish order: graphlaw_ex -> ash_r2rml -> ash_a2a.
  defp ash_graphlaw_dep do
    if local_deps?(),
      # SWAP_TO_HEX_ON_RELEASE
      do: {:ash_graphlaw, path: "../ash_graphlaw"},
      else: {:ash_graphlaw, "~> 26.10"}
  end

  defp ash_pplan_dep do
    if local_deps?(),
      # SWAP_TO_HEX_ON_RELEASE
      do: {:ash_pplan, path: "../ash_pplan", optional: true},
      else: {:ash_pplan, "~> 26.11", optional: true}
  end

  # Optional (see the deps/0 note: lib/ reaches AshR2RML only through
  # Code.ensure_loaded?/1). Path form only under ASH_A2A_LOCAL_DEPS=1.
  defp ash_r2rml_dep do
    if local_deps?(),
      # SWAP_TO_HEX_ON_RELEASE: path form only under ASH_A2A_LOCAL_DEPS=1 (ash_r2rml 26.11.x
      # unreleased); override: true lets the sibling path win over Hex requirers. Drop override
      # with the path.
      do: {:ash_r2rml, path: "../ash_r2rml", optional: true, override: true},
      else: {:ash_r2rml, "~> 26.11", optional: true}
  end

  # ash_ex4pm requires ex4pm == 26.11.10 via a path dep; a dependency's own
  # `override: true` is ignored by Mix, so the root must declare it.
  defp ash_ex4pm_deps do
    if local_deps?(),
      # SWAP_TO_HEX_ON_RELEASE: path form only under ASH_A2A_LOCAL_DEPS=1
      do: [
        {:ash_ex4pm, path: "../ash_ex4pm"},
        {:ex4pm, path: "../ex4pm", override: true}
      ],
      else: [{:ash_ex4pm, "~> 26.10"}]
  end

  defp pm4exunit_dep do
    if local_deps?(),
      # SWAP_TO_HEX_ON_RELEASE: path form only under ASH_A2A_LOCAL_DEPS=1
      do: {:pm4exunit, path: "../pm4exunit", only: :test},
      else: {:pm4exunit, "~> 26.11", only: :test}
  end

  defp deps do
    if fmam_popcorn?() do
      [
        {:ash, "~> 3.0 and >= 3.38.0"},
        {:db_connection, "~> 2.0 and >= 2.10.3"},
        {:ash_state_machine, "~> 0.2"},
        {:jason, "~> 1.4"},
        {:telemetry, "~> 1.0"},
        {:spark, "~> 2.2"},
        {:reactor, "~> 1.0"},
        {:stream_data, "~> 1.0"}
      ]
    else
      full_deps()
    end
  end

  defp full_deps do
    [
      # >= 3.33.11: EEF-CVE-2026-93477 (private action args settable via bulk update/destroy)
      {:ash, "~> 3.0 and >= 3.38.0"},
      {:db_connection, "~> 2.0 and >= 2.10.3"},
      {:igniter, "~> 0.6"},
      # Dev only: its transitive Rustler/RocksDB NIF needs a Rust toolchain
      # and libclang, and nothing in lib/ or test/ references it.
      {:ggen_igniter, "~> 26.9", only: :dev},
      ash_graphlaw_dep(),
      {:ash_affidavit, "~> 26.10"},
      # HTTP client used by AshA2A.Telemetry.OcelForwarder.
      {:req, "~> 0.5"},
      # HTTP listener for the simulation server (`mix ash_a2a.sim`,
      # AshA2A.Sim.Server) and the OCEL forwarder test fixture. Optional: the
      # AshA2A.Sim.Server, PushReceiver and Prover modules compile only when
      # it is present.
      {:bandit, "~> 1.5", optional: true},
      # SAT solver for Ash policy verification (optional in Ash): the test
      # fixtures and the simulation server's resource (AshA2A.Sim.Note) carry
      # policies.
      {:simple_sat, "~> 0.1 and >= 0.1.1", optional: true},
      ash_pplan_dep(),
      pm4exunit_dep(),
      # Mutation testing (`mix muzak.sec`); needs :test because its oracle is
      # the ExUnit suite. Compatibility shims live in `.muzak.exs`.
      {:muzak, "~> 1.1", only: :test, runtime: false},
      {:opentelemetry_api, "~> 1.4", only: [:dev, :test]},
      {:req_llm, "~> 1.18", optional: true},
      # Optional: lib/ only reaches AshR2RML through Code.ensure_loaded?/1
      # (AshA2A.SemanticProjection, AshA2A.CallbackRegistry). A required dep
      # pulled :sparql, :json_ld and :sparql_client into every consumer's prod
      # closure, against the rule stated at `{:rdf, ...}` below.
      ash_r2rml_dep(),
      # Required in the prod closure by :phoenix, :ash_json_api and
      # :open_api_spex, so it cannot be `only: :test`.
      {:plug, "~> 1.16"},
      # Runtime provider adapters: AshA2A.Execution.FLAME,
      # AshA2A.Durability.DurableServer, AshA2A.Topology.Presence.
      {:flame, "~> 0.5", optional: true},
      {:durable_server, "~> 0.1.5", optional: true},
      # Task-lifecycle adapter: AshA2A.TaskLifecycle (AshStateMachine).
      {:ash_state_machine, "~> 0.2", optional: true},
      # Backs AshA2A.ReceiptStore.Ekv and the automatic EKV wiring in
      # AshA2A.Application.
      {:ekv, "~> 0.4"},
      # Property tests; also a required transitive dep of :ash.
      {:stream_data, "~> 1.0"},
      {:jason, "~> 1.4"},
      {:telemetry, "~> 1.0"},
      {:spark, "~> 2.2"},
      {:reactor, "~> 1.0"},
      {:finch, "~> 0.18"},
      {:yaml_elixir, "~> 2.9"},
      {:sourceror, "~> 1.0"},
      {:phoenix_pubsub, "~> 2.1"},
      {:phoenix, "~> 1.7"},
      # Cluster/CRDT test fixtures only; nothing in lib/ references them.
      {:libcluster, "~> 3.5", only: :test},
      {:horde, "~> 0.10.0", only: :test},
      # RDF canonicalization and parsing only (AshA2A.Semantic.CanonicalGraph:
      # RDFC-1.0 -> sorted N-Quads -> SHA-256; AshA2A.Semantic.Serialize.verify/3:
      # independent parser gating the engine digest). Validation and reasoning
      # stay in the graphlaw wasm engine; do not add :sparql, :json_ld or :shex.
      {:rdf, "~> 3.0"},
      # RFC 8785 JSON Canonicalization, used by release-closure portable identity.
      {:jcs, "~> 0.2"},
      # In-BEAM Wasmtime host for the vendored priv/graphlaw wasm
      # (AshA2A.GraphLaw.WasmexHost, AshA2A.GraphLaw.WasmexSession). Uses a
      # precompiled NIF, so no Rust toolchain is needed at build time.
      {:wasmex, ">= 0.15.1 and < 0.19.0", override: true},
      # gRPC binding: :protobuf runs the generated lib/ash_a2a/transport/grpc/pb
      # modules (from priv/proto/a2a.proto); :grpc_server is the server runtime;
      # :grpc supplies the client stub used by the generated service module.
      {:protobuf, "~> 0.17"},
      {:grpc_server, "~> 1.0"},
      {:grpc, "~> 1.0"},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      # `mix check` gate stages.
      {:credo, "~> 1.7", only: :dev, runtime: false},
      {:sobelow, "~> 0.13", only: :dev, runtime: false}
    ] ++ ash_ex4pm_deps()
  end
end
