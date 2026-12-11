# AshA2A

[![Hex Version](https://img.shields.io/hexpm/v/ash_a2a.svg)](https://hex.pm/packages/ash_a2a)
[![HexDocs](https://img.shields.io/badge/docs-hexdocs-blue.svg)](https://hexdocs.pm/ash_a2a/)
[![CI](https://github.com/seanchatmangpt/ash_a2a/actions/workflows/ci.yml/badge.svg)](https://github.com/seanchatmangpt/ash_a2a/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

`AshA2A` is a `Spark.Dsl.Extension` for [Ash Framework](https://ash-hq.org/) that exposes public `Ash.Resource` and `Ash.Domain` actions as [A2A](https://github.com/a2aproject/A2A) agent skills (published spec: v1.0.x).

- **Ash is the source of truth:** public actions compile into A2A skills and a verified `AgentCard` (`/.well-known/agent-card.json`), while Ash policies and authority grants govern every invocation.
- **A2A v1.0.x wire surface plus an opt-in 1.1 draft extension:** JSON-RPC, HTTP+JSON, and gRPC bindings over `lf.a2a.v1.A2AService`. The draft extension (task generations/timeline, `ifGenerationMatch` (`-32010` / `409` / `ABORTED`), `currentGeneration` long-poll, `lastSeenGeneration` resume, `userArtifacts` / `artifactUpdates`, and `SendLiveMessage`) is implemented ahead of any final spec and is only emitted to callers that negotiate `A2A-Version` 1.1.
- **Compile-time verification:** Spark DSL verifiers catch invalid skill declarations, unserializable types, and misconfigured transports at compile time.

> **Spec vintage:** the published upstream spec is v1.0.0 / v1.0.1. The 1.1 surface comes
> from SDK tracker issues and unmerged proposals, not a normative release; `SendLiveMessage`
> is an unmerged upstream proposal. No upstream commit SHA is recorded for the vendored
> protos. See [proto provenance](docs/reference/proto-provenance.md) and
> [known divergences](docs/reference/v1-1-known-divergences.md).

## Installation

Add `ash_a2a` to your dependencies in `mix.exs` (requires Elixir `~> 1.19` and Ash `>= 3.38.0`):

```elixir
def deps do
  [
    {:ash_a2a, "~> 26.12.1"},
    {:bandit, "~> 1.5"} # optional; or any Plug server
  ]
end
```

Or install with Igniter:

```sh
mix ash_a2a.install
```

Optional adapters (`bandit`, `oban`, `ash_oban`, `ash_state_machine`, `postgrex`, `flame`, `durable_server`, `req_llm`, `simple_sat`) compile only when present. See [Optional Dependencies](docs/how-to/optional-dependencies.md).

## Quickstart

Add `extensions: [AshA2A]` to your resource and domain:

```elixir
defmodule MyApp.Echo do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshA2A]

  attributes do
    uuid_primary_key :id
    attribute :message, :string, public?: true
  end

  actions do
    defaults [:read]
  end
end

defmodule MyApp.Domain do
  use Ash.Domain, extensions: [AshA2A]

  resources do
    resource MyApp.Echo
  end
end
```

Wrap the resource or domain in an agent and mount the plug:

```elixir
defmodule MyApp.EchoAgent do
  use AshA2A.Agent,
    resource_or_domain: MyApp.Echo,
    name: "echo_agent",
    require_authenticated_caller: false # demo only; enforce auth in production
end

# config/config.exs
config :ash_a2a, :agents, [MyApp.EchoAgent]

# Application supervision tree (or Phoenix router `forward "/a2a", ...`)
{Bandit, plug: {AshA2A.Protocol.Plug, agent: MyApp.EchoAgent, base_url: "http://localhost:4000"}}
```

Your AgentCard is served at `GET http://localhost:4000/.well-known/agent-card.json`. See the [Getting Started tutorial](docs/tutorials/getting-started.md) for calling it with `AshA2A.Protocol.Client`.

## A2A 1.1 Draft Extension Surface (opt-in, `A2A-Version` 1.1)

| Capability | Binding / Entrypoint | Reference |
|---|---|---|
| AgentCard & Discovery | `GET /.well-known/agent-card.json`, `GetExtendedAgentCard` | [AgentCard Honesty](docs/reference/agent-card-honesty.md) |
| JSON-RPC / SSE | `AshA2A.Protocol.Plug`, `AshA2A.A2ATransport.Plug` | [Endpoint Contract](docs/reference/a2a-endpoint-contract.md) |
| HTTP+JSON REST | `AshA2A.Transport.HTTPJSON` | [v1.1 Conformance](docs/reference/a2a-v1-1-conformance.md) |
| gRPC (`lf.a2a.v1.A2AService`) | `AshA2A.Transport.GRPC.Server` | [Mount gRPC Server](docs/how-to/mount-the-grpc-server-in-your-endpoint.md) |
| Bidirectional Live (`SendLiveMessage`) | gRPC, `POST /message:live`, JSON-RPC `SendLiveMessage` | [v1.1 Live & Generations](docs/how-to/v1-1-live-and-generations.md) |
| Generations & Optimistic Concurrency | `Task.generation`, `Task.timeline`, `ifGenerationMatch`, `currentGeneration`, `lastSeenGeneration` | [v1.1 Live & Generations](docs/how-to/v1-1-live-and-generations.md) |
| Client-Written Artifacts | `capabilities.userArtifacts`, `SendMessageRequest.artifactUpdates` | [v1.1 Conformance](docs/reference/a2a-v1-1-conformance.md) |
| Push Notifications | `TaskPushNotificationConfig` CRUD + SSRF-guarded webhook delivery | [Secure an A2A Deployment](docs/how-to/secure-an-a2a-deployment.md) |

## Verification & Testing

```sh
# Fast A2A v1.1 conformance, codec, DSL verifier, live/generation, and Python oracle gate (< 10s)
mix test.v1_1

# Default async suite
mix test

# Full suite (default + serial)
mix test.all

# Parity run against the vendored protobuf/gRPC reference (not an upstream byte-equality claim)
scripts/a2a_v1_1_parity/setup.sh
ulimit -n 4096 && mix ash_a2a.sim --parity --strict
```

## Documentation

- **Tutorials:** [Getting Started](docs/tutorials/getting-started.md) · [Simulation Server Prover](docs/tutorials/prove-your-agent-with-the-simulation-server.md)
- **How-to Guides:** [v1.1 Live & Generations](docs/how-to/v1-1-live-and-generations.md) · [Authenticate Requests](docs/how-to/authenticate-agent-requests.md) · [Secure a Deployment](docs/how-to/secure-an-a2a-deployment.md) · [Check v1.1 Parity](docs/how-to/check-a2a-v1-1-parity.md) · [Mount gRPC](docs/how-to/mount-the-grpc-server-in-your-endpoint.md) · [Release](docs/how-to/release.md)
- **Reference:** [Docs Index](docs/README.md) (repo-only) · [A2A v1.1 Conformance](docs/reference/a2a-v1-1-conformance.md) · [DSL Reference](docs/reference/dsl.md) · [Configuration](docs/reference/configuration.md) · [Mix Tasks](docs/reference/mix-tasks.md) · [Known Divergences](docs/reference/v1-1-known-divergences.md)
- **Explanation:** [Architecture](docs/explanation/architecture.md) · [Message Lifecycle](docs/explanation/message-lifecycle.md)

## License

MIT — see [LICENSE](LICENSE).
