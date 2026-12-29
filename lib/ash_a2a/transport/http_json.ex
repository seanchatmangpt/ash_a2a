# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Transport.HTTPJSON do
  @moduledoc """
  A2A v1.0 HTTP+JSON/REST transport binding for `AshA2A.Agent` processes --
  the same owner-scoped surface as `AshA2A.Transport.Plug` (the JSON-RPC 2.0
  binding) with the v1.0 spec's native REST shape instead of JSON-RPC
  envelopes.

  The A2A v1.0 specification
  (https://a2a-protocol.org/latest/specification/) names the REST endpoints
  of this binding in §5.3 ("Method Mapping Reference"):

      | Operation    | REST endpoint             |
      |--------------|---------------------------|
      | Send message | `POST /message:send`      |
      | Stream message | `POST /message:stream`  |
      | List tasks   | `GET /tasks`              |
      | Get task     | `GET /tasks/{id}`         |
      | Cancel task  | `POST /tasks/{id}:cancel` |
      | Subscribe to task | `GET /tasks/{id}:subscribe` (POST: deprecated alias) |
      | Extended card | `GET /extendedAgentCard` (POST /agent: legacy alias) |

  Every route is also served under a leading `/{tenant}` segment (stripped when
  the remainder is a known route, recorded in `conn.private[:a2a][:tenant]`).

  plus the §8.2 well-known Agent Card (`GET /.well-known/agent-card.json`).
  §3.3.2/§5.4 map the error model onto HTTP statuses: validation errors ->
  `400 Bad Request`, resource not found -> `404 Not Found`, system errors ->
  `500`/`503`; the §3.3/§11.6 error body is the AIP-193 envelope
  `{"error": {"code": <HTTP status>, "status": <gRPC status name>,
  "message": ..., "details": [...]}}` (AIP-193 pins `error.code` to the HTTP
  status code; the well-known `google.rpc.ErrorInfo` detail objects keep
  their `@type` and the A2A code travels inside them). Errors are mapped
  through `AshA2A.Protocol.JSONRPC.Error` (whose constructors stamp
  `google.rpc.ErrorInfo` payloads read-only), consumed through
  `Error.to_map/1`.

  ## Routes

      GET  /.well-known/agent-card.json   agent card, served through the same
                                          encode path as the JSON-RPC plug
                                          (AshA2A.Transport.Plug.agent_card_json/3)
      POST /message:send                  MessageSendParams body; 200 with the
                                          SendMessageResponse oneof wrapper
                                          `{"task": ...}` | `{"message": ...}`
      POST /message:stream                MessageSendParams body; SSE
                                          (`text/event-stream`), one
                                          StreamResponse JSON object per
                                          `data:` frame
      GET  /tasks                         200 list envelope (`tasks`,
                                          `totalSize`, `pageSize`,
                                          `nextPageToken`, the same shape as
                                          the JSON-RPC `tasks/list` result);
                                          query parameters pageSize/pageToken/
                                          status/contextId/statusTimestampAfter/
                                          historyLength/includeArtifacts
      GET  /tasks/{id}                    200 task JSON | 404 error body
      POST /tasks/{id}:cancel             200 task JSON | 404 | 400 (a terminal
                                          task is TaskNotCancelable -> 400)
      GET  /tasks/{id}:subscribe          SSE: task snapshot frame first, then
                                          follow events until final; POST is a
                                          deprecated alias. Unknown/foreign
                                          task -> 404 TaskNotFound; terminal
                                          task -> 400 UnsupportedOperation

  A2A v1.1 additions (see the `/message:live` section below for the live
  contract): `POST /message:live` (SSE downlink; uplink calls answer the ack
  Task only), `GET /tasks/{id}?timelineLength=&currentGeneration=` (long-poll,
  held up to `config :ash_a2a, :long_poll_timeout_ms`), `GET /tasks?timelineLength=`,
  `:subscribe?lastSeenGeneration=` (no snapshot frame when set),
  `configuration.ifGenerationMatch` (stale -> 409 `-32010`
  TASK_GENERATION_MISMATCH), `configuration.timelineLength`,
  `artifactUpdates` (refused 400 unless `capabilities.user_artifacts`), event
  generations on every statusUpdate/artifactUpdate frame, `messageUpdate`
  frames only for `A2A-Version >= 1.1`, and `protocolVersion` passthrough on
  push-config set.

  plus the push-notification-config CRUD routes and the authenticated
  extended-card route. The push CRUD serves the §5.3/TCK collection path
  `pushNotificationConfigs` (plural) and keeps the historical singular
  `pushNotificationConfig` spelling as an alias (`AshA2A.Protocol.Client`'s
  REST mode speaks the singular form):

      POST /tasks/{id}/pushNotificationConfigs          set: body
                                                        {"pushNotificationConfig": {...}}
                                                        (the config object itself is
                                                        also accepted); 200 with the
                                                        TaskPushNotificationConfig
                                                        {"taskId", "pushNotificationConfig"}
                                                        shape
      GET  /tasks/{id}/pushNotificationConfigs          200 [TaskPushNotificationConfig]
      GET  /tasks/{id}/pushNotificationConfigs/{cid}    200 config | 404 when missing
      DELETE /tasks/{id}/pushNotificationConfigs/{cid}  200 `null`

  The four push verbs delegate to the very same `AshA2A.A2ATransport.PushConfigRPC`
  handlers the JSON-RPC binding dispatches (`tasks/pushNotificationConfig/{set,get,
  list,delete}` against the named `:transport`'s `PushConfigStore`), so both
  bindings answer identical error envelopes by construction: unknown or foreign
  task -> `-32001` (404 here), refused webhook URL -> `-32602` with the
  `refused_webhook_*` detail, missing config on get -> `-32001` TaskNotFound
  (spec 3.1.8, as `PushConfigRPC` answers it; 404 here; delete is idempotent
  per TCK PUSH-DEL-002 and answers success on a miss). When push notifications are not
  enabled (`:push_notifications` false, the default, or no running `:transport`)
  every push route answers `400` with the `-32003`
  `PUSH_NOTIFICATION_NOT_SUPPORTED` `ErrorInfo` -- never a 404, so the routes'
  existence is not disclosed while the feature is off.

      GET  /extendedAgentCard            (also `POST /agent`, legacy alias, and
                                         both under `/{tenant}`) authenticated extended agent card: the
                                         same provider flow as
                                         `AshA2A.A2ATransport.ExtendedCard`
                                         (2-arity fun or `{m, f, a}` called
                                         through `AshA2A.CallbackRegistry`).
                                         No verified identity -> `401` with a
                                         `Bearer` challenge and a `-32600`
                                         envelope; no provider -> `400` with the
                                         `-32007` `ErrorInfo`; provider error ->
                                         `-32007` -- the public card is never
                                         substituted. Success is the
                                         provider-extended card itself, stripped
                                         of the internal credential keys.

  Subscribing to a terminal task answers `400` with an `UNSUPPORTED_OPERATION`
  `ErrorInfo`; on an unknown or foreign task `404` with
  `TaskNotFound` (TCK STREAM-SUB-004, §5.4 status mapping). A recognized path
  with the wrong method answers `405` with an `allow` header; anything else
  answers `404`.

  ## Ownership and auth

  Task reads, lists and cancels are owner-scoped exactly like
  `AshA2A.Transport.Plug` (SEC-01): a task is answered only for the verified
  principal in `conn.private[:a2a][:auth]`; anyone else's (or an unknown) task
  is `404` -- never `403` -- so existence is not revealed, and a `GET /tasks`
  listing only ever contains tasks the verified caller owns (the same
  `AshA2A.Transport.Runtime.list_tasks_for` path the JSON-RPC binding
  takes). The verified `"a2a.auth"` is
  merged into call metadata last, so a caller-supplied `"metadata"` field can
  never forge it, and task results are stripped of `"a2a.auth"`, the owner
  key and the internal `:stream` metadata before encoding.

  ## Content negotiation and body bound

  Responses are `application/json` by default (TCK-safe); the `:content_type`
  option changes the default, and an `Accept` containing `application/a2a+json`
  (§14.1.1) is answered with `application/a2a+json`. Requests with either
  content type are accepted. `:versions` (default `Version.supported_default`)
  sets the supported `A2A-Version`s; `A2A-Version` / `A2A-Extensions` also arrive
  as same-named query parameters when the header is absent. A missing required
  extension (`:extensions` option) answers `400` with `-32008`; activated URIs
  echo in the `a2a-extensions` response header. The JSON body read is capped by `:max_body_bytes`
  (default 1,000,000, mirroring `AshA2A.Transport.Plug`): an over-cap body is
  refused `413` before parse. The `A2A-Version` service parameter arrives as
  an HTTP header per §11.2 and is gated exactly like
  `AshA2A.Transport.Plug.handle_json_rpc`: a supported (or absent, `0.3`
  per §3.6.2) version dispatches with the negotiated version echoed in the
  `a2a-version` response header; an unsupported version answers `400` with
  the `VersionNotSupportedError` (-32009) envelope and echoes the rejected
  value (§3.6.2).

  Mount it like `AshA2A.Transport.Plug`:

      plug AshA2A.Transport.HTTPJSON, agent: MyAgent, base_url: "https://x"

  `:agent_card_opts` (default `[]`) is passed to the card encoder exactly as
  `AshA2A.Transport.Plug` passes its own, so a mount can state the
  `supported_interfaces` it is really served at:

      plug AshA2A.Transport.HTTPJSON,
        agent: MyAgent,
        base_url: "https://x/rest",
        agent_card_opts: [
          supported_interfaces: [%{url: "https://x/rest", protocol_binding: "HTTP+JSON"}]
        ]

  Passing `serve_schemas: true` (with the `:schema_index` capability-index
  source) also mounts the machine-readable schema endpoints
  (`AshA2A.Transport.SchemaEndpoints`): `GET /.well-known/agent-card.schema.json`
  and `GET /.well-known/skills.schema.json`. Default off -- both paths then
  answer `404` like any other unserved path.
  """

  @behaviour Plug

  import Plug.Conn

  alias AshA2A.A2ATransport.{ExtendedCard, PushConfigRPC}
  alias AshA2A.Protocol.JSONRPC.{Error, Request}
  alias AshA2A.Transport.{Follow, Principal, Runtime, SafeError}

  @default_max_body_bytes 1_000_000
  @json_ct "application/json"
  @a2a_json_ct "application/a2a+json"
  @subscribe_heartbeat_ms 15_000
  @subscribe_max_idle_ms 300_000
  @tenant_keys ["ash_a2a.tenant", "a2a.tenant"]

  # `/tasks/{id}:cancel` / `/tasks/{id}:subscribe`: the v1.0 REST binding's
  # verb-suffix route shape (`:verb` after the resource id in the final path
  # segment). A binary suffix cannot be matched with `prefix <> ":verb"` (the
  # left operand of `<>` in a match needs a known size), so the suffix is
  # checked in a guard.
  defguardp is_cancel_segment(segment)
            when is_binary(segment) and byte_size(segment) > 7 and
                   binary_part(segment, byte_size(segment) - 7, 7) == ":cancel"

  defguardp is_subscribe_segment(segment)
            when is_binary(segment) and byte_size(segment) > 10 and
                   binary_part(segment, byte_size(segment) - 10, 10) == ":subscribe"

  @typedoc "Pinned init options map produced by `init/1`."
  @type opts :: %{
          required(:agent) => module(),
          required(:base_url) => String.t() | nil,
          required(:agent_card_path) => [String.t(), ...],
          optional(:agent_card_opts) => keyword(),
          required(:metadata) => map(),
          required(:max_body_bytes) => pos_integer(),
          required(:transport) => atom() | nil,
          required(:push_notifications) => boolean(),
          required(:extended_card) =>
            (map(), map() -> {:ok, map()} | {:error, term()})
            | {module(), atom(), list()}
            | nil,
          required(:content_type) => String.t(),
          required(:versions) => [String.t()],
          required(:extensions) => list(),
          optional(:last_modified) => DateTime.t(),
          required(:serve_schemas) => boolean(),
          required(:schema_index) => module() | (-> [AshA2A.Skill.t()]) | [AshA2A.Skill.t()] | nil
        }

  @doc "Typed transport refusal codes, classified for S42 totality."
  @spec __sa2a_refusal_codes__() :: %{atom() => atom()}
  def __sa2a_refusal_codes__ do
    %{
      body_too_large: :refused_bounds,
      parse_error: :refused_structure,
      invalid_history_length: :refused_structure
    }
  end

  @impl Plug
  @spec init(keyword()) :: opts()
  # Idempotent: a runner that re-invokes `init/1` on the already-pinned map
  # (Bandit calls `init/1` again on `{plug, opts}` options) passes it through.
  def init(opts) when is_map(opts), do: opts

  def init(opts) do
    %{
      agent: Keyword.fetch!(opts, :agent),
      base_url: Keyword.get(opts, :base_url),
      allow_anonymous: Keyword.get(opts, :allow_anonymous),
      agent_card_path: Keyword.get(opts, :agent_card_path, [".well-known", "agent-card.json"]),
      agent_card_opts: Keyword.get(opts, :agent_card_opts, []),
      sign_with: Keyword.get(opts, :sign_with),
      metadata: opts |> Keyword.get(:metadata, %{}) |> normalize_metadata(),
      max_body_bytes: Keyword.get(opts, :max_body_bytes, @default_max_body_bytes),
      transport: Keyword.get(opts, :transport),
      push_notifications: Keyword.get(opts, :push_notifications, false),
      extended_card: validate_provider!(Keyword.get(opts, :extended_card)),
      content_type: Keyword.get(opts, :content_type, @json_ct),
      versions: Keyword.get(opts, :versions, AshA2A.Protocol.Version.supported_default()),
      extensions: AshA2A.Protocol.Extension.compile(Keyword.get(opts, :extensions, [])),
      last_modified: Keyword.get(opts, :last_modified, DateTime.utc_now())
    }
    |> Map.merge(AshA2A.Transport.SchemaEndpoints.init(opts))
  end

  # Same provider contract as `AshA2A.A2ATransport.Plug` (fail closed at init).
  defp validate_provider!(nil), do: nil
  defp validate_provider!(fun) when is_function(fun, 2), do: fun
  defp validate_provider!({m, f, a} = mfa) when is_atom(m) and is_atom(f) and is_list(a), do: mfa

  defp validate_provider!(other),
    do:
      raise(
        ArgumentError,
        ":extended_card must be a 2-arity fun or {m, f, a}, got #{inspect(other)}"
      )

  @impl Plug
  @spec call(Plug.Conn.t(), opts()) :: Plug.Conn.t()
  def call(conn, opts) do
    conn =
      conn
      |> put_private(:a2a_http_json_ct, response_content_type(conn, opts))
      |> put_vary_accept()
      |> put_resp_header("x-content-type-options", "nosniff")
      |> strip_tenant(opts)
      |> bind_meta_tenant(opts)

    # One request span per HTTP request (W15); `ok?` is false on 4xx/5xx.
    AshA2A.Protocol.Telemetry.request_span(:http_json, %{route: route_label(conn)}, fn ->
      conn =
        try do
          if Map.get(conn.private, :a2a, %{}) |> Map.get(:tenant_conflict, false),
            do: send_error(conn, 404, Error.task_not_found()),
            else: route(conn, opts)
        rescue
          # `fetch_query_params` raises on a malformed query string (invalid
          # percent-encoding or UTF-8). That is the client's error: answer the
          # binding's 400 instead of letting the exception escape the plug.
          _ in Plug.Conn.InvalidQueryError ->
            send_error(conn, 400, Error.invalid_params("Malformed query string"))
        end

      {conn, is_integer(conn.status) and conn.status < 400}
    end)
  end

  # Low-cardinality route label (ids never appear in telemetry metadata).
  defp route_label(%{method: method, path_info: path}) do
    shape =
      case path do
        ["tasks", id] when is_binary(id) ->
          cond do
            is_cancel_segment(id) -> "/tasks/{id}:cancel"
            is_subscribe_segment(id) -> "/tasks/{id}:subscribe"
            true -> "/tasks/{id}"
          end

        ["tasks", _, c | rest] ->
          "/tasks/{id}/" <> c <> if(rest == [], do: "", else: "/{configId}")

        other ->
          "/" <> Enum.join(other, "/")
      end

    method <> " " <> shape
  end

  # Default `application/json` (TCK-safe); `application/a2a+json` (§14.1.1)
  # when the caller's Accept negotiates it (respecting RFC 9110 q-values and
  # q=0 exclusions), or when the plug is configured with
  # `content_type: "application/a2a+json"`.
  defp response_content_type(conn, opts) do
    ranges =
      conn
      |> get_req_header("accept")
      |> Enum.flat_map(&Plug.Conn.Utils.list/1)
      |> Enum.flat_map(&parse_accept_range/1)

    a2a_q = best_q(ranges, "application", "a2a+json")
    json_q = best_q(ranges, "application", "json")

    cond do
      a2a_q != nil and a2a_q > 0.0 and (json_q == nil or a2a_q >= json_q) ->
        @a2a_json_ct

      true ->
        opts.content_type
    end
  end

  defp parse_accept_range(raw) do
    case Plug.Conn.Utils.media_type(raw) do
      {:ok, type, subtype, params} ->
        case parse_q(Map.get(params, "q")) do
          {:ok, q} -> [{type, subtype, q}]
          :error -> []
        end

      :error ->
        []
    end
  end

  defp parse_q(nil), do: {:ok, 1.0}

  defp parse_q(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {q, ""} when q >= 0.0 and q <= 1.0 -> {:ok, q}
      _ -> :error
    end
  end

  defp best_q(ranges, type, subtype) do
    ranges
    |> Enum.filter(fn {t, s, _q} -> t == type and s == subtype end)
    |> Enum.map(fn {_t, _s, q} -> q end)
    |> case do
      [] -> nil
      qs -> Enum.max(qs)
    end
  end

  defp put_vary_accept(conn) do
    existing =
      conn
      |> get_resp_header("vary")
      |> Enum.flat_map(&Plug.Conn.Utils.list/1)

    if Enum.any?(existing, &(String.downcase(&1) == "accept")) do
      conn
    else
      value = Enum.join(existing ++ ["Accept"], ", ")
      put_resp_header(conn, "vary", value)
    end
  end

  # `/{tenant}/<route>`: the leading segment is a tenant only when the whole
  # path is NOT already a known route and the remainder IS one (so `tasks`,
  # `message:send`, `agent`, `extendedAgentCard` as first segments are never
  # swallowed as tenants). Preserves Plug.Conn's `script_name`/`path_info`
  # forward invariant by appending the stripped tenant to `script_name`.
  defp strip_tenant(%{path_info: [tenant | rest]} = conn, opts) when rest != [] do
    if known_route?(conn.path_info, opts) or not known_route?(rest, opts) do
      conn
    else
      a2a = conn.private |> Map.get(:a2a, %{}) |> Map.put(:tenant, tenant)

      conn
      |> put_private(:a2a, a2a)
      |> Map.put(:path_info, rest)
      |> Map.put(:script_name, conn.script_name ++ [tenant])
    end
  end

  defp strip_tenant(conn, _opts), do: conn

  # Init `:metadata` as a map; keyword lists become maps, other shapes are ignored.
  defp normalize_metadata(%{} = m), do: m

  defp normalize_metadata(list) when is_list(list) do
    if Keyword.keyword?(list), do: Map.new(list, fn {k, v} -> {to_string(k), v} end), else: %{}
  end

  defp normalize_metadata(_), do: %{}

  # Trusted transport-bound tenant (init `:metadata` merged with `put_metadata`,
  # the layers `call_opts/5` stores on create). Never from request params.
  defp bind_meta_tenant(conn, opts) do
    conn_metadata = AshA2A.Protocol.Plug.get_metadata(conn) |> normalize_metadata()

    case opts |> Map.get(:metadata, %{}) |> Map.merge(conn_metadata) |> Principal.tenant() do
      nil ->
        conn

      tenant ->
        a2a = conn.private |> Map.get(:a2a, %{}) |> Map.put(:meta_tenant, tenant)

        # A host-pinned tenant wins; a differing URL path tenant is refused (404).
        a2a =
          case Map.get(a2a, :tenant) do
            nil -> a2a
            ^tenant -> a2a
            _other -> Map.put(a2a, :tenant_conflict, true)
          end

        put_private(conn, :a2a, a2a)
    end
  end

  defp known_route?(["message:send"], _), do: true
  defp known_route?(["message:stream"], _), do: true
  defp known_route?(["message:live"], _), do: true
  defp known_route?(["tasks"], _), do: true
  defp known_route?(["tasks", id], _) when is_binary(id), do: true

  defp known_route?(["tasks", _, c], _)
       when c in ["pushNotificationConfigs", "pushNotificationConfig"], do: true

  defp known_route?(["tasks", _, c, _], _)
       when c in ["pushNotificationConfigs", "pushNotificationConfig"], do: true

  defp known_route?(["agent"], _), do: true
  defp known_route?(["extendedAgentCard"], _), do: true
  defp known_route?(path, %{agent_card_path: path}), do: true
  defp known_route?(path, _), do: Enum.member?(AshA2A.Transport.SchemaEndpoints.paths(), path)

  defp route(%{method: "GET", path_info: path} = conn, %{agent_card_path: path} = opts) do
    serve_agent_card(conn, opts)
  end

  defp route(%{path_info: path} = conn, %{agent_card_path: path}) do
    method_not_allowed(conn, "GET")
  end

  # Every non-card route runs behind the §3.6 `A2A-Version` gate, mirroring
  # `AshA2A.Transport.Plug.handle_json_rpc`: an unsupported version answers
  # `VersionNotSupportedError` (-32009) with HTTP 400 and still echoes the
  # rejected version (§3.6.2). The version (and extensions) may arrive as the
  # `A2A-Version` / `A2A-Extensions` header or, when the header is absent, as
  # the same-named query parameter (§11.2). Required extensions missing ->
  # -32008 with HTTP 400; activated URIs echo in `a2a-extensions`.
  defp route(conn, opts) do
    conn = gate_caller(conn, opts)
    if conn.halted, do: conn, else: route_negotiated(conn, opts)
  end

  # Caller gate: only known routes are gated (unknown paths stay 404);
  # `extendedAgentCard` keeps its own 401/400 handling.
  defp gate_caller(%{path_info: ["extendedAgentCard"]} = conn, _opts), do: conn

  # Schema documents are public docs (the standalone `Transport.Plug` serves
  # them ungated), so GETs of `SchemaEndpoints.paths/0` skip the gate; every
  # other method on those paths and every other known route stays gated.
  defp gate_caller(%{method: "GET", path_info: path} = conn, opts) do
    cond do
      Enum.member?(AshA2A.Transport.SchemaEndpoints.paths(), path) -> conn
      known_route?(path, opts) -> Principal.require_caller(conn, opts, :http_json)
      true -> conn
    end
  end

  defp gate_caller(%{path_info: path} = conn, opts) do
    if known_route?(path, opts),
      do: Principal.require_caller(conn, opts, :http_json),
      else: conn
  end

  defp route_negotiated(conn, opts) do
    alias AshA2A.Protocol.{Extension, Version}
    conn = Plug.Conn.fetch_query_params(conn)
    version = Version.parse_header(service_param(conn, "a2a-version", "A2A-Version"))
    requested = Extension.parse_header(service_param(conn, "a2a-extensions", "A2A-Extensions"))

    with :ok <- Version.validate(version, opts.versions),
         :ok <- Extension.validate_required(opts.extensions, requested),
         {:ok, _acts, uris} <- Extension.activate(opts.extensions, requested, %{conn: conn}) do
      conn = put_resp_header(conn, "a2a-version", version)
      conn = put_negotiated_version(conn, version)
      conn = echo_trace(conn)

      conn =
        if uris == [],
          do: conn,
          else: put_resp_header(conn, "a2a-extensions", Enum.join(uris, ", "))

      dispatch(conn, opts)
    else
      {:error, rejected} when is_binary(rejected) ->
        conn
        |> put_resp_header("a2a-version", AshA2A.Protocol.Version.safe_echo(rejected))
        |> send_error(400, Error.version_not_supported(rejected))

      {:error, missing} when is_list(missing) ->
        send_error(
          conn,
          400,
          Error.extension_support_required(
            "Client missing required extensions: " <> Enum.join(missing, ", ")
          )
        )

      {:error, %Error{} = err} ->
        send_error(conn, status_for(err), err)
    end
  end

  # The negotiated A2A-Version, kept in `conn.private[:a2a][:version]` so
  # v1.1-only frames (messageUpdate) can be gated per consumer.
  defp put_negotiated_version(conn, version) do
    a2a = conn.private |> Map.get(:a2a, %{}) |> Map.put(:version, version)
    put_private(conn, :a2a, a2a)
  end

  defp v11?(conn) do
    version = conn.private |> Map.get(:a2a, %{}) |> Map.get(:version)
    is_binary(version) and AshA2A.Protocol.Version.at_least?(version, "1.1")
  end

  # W17: a valid inbound traceparent/tracestate is echoed on the response
  # (SSE included: headers go out with `send_chunked/2`).
  defp echo_trace(conn) do
    []
    |> AshA2A.Trace.W3C.inject(AshA2A.Trace.W3C.extract(conn))
    |> Enum.reduce(conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)
  end

  # Header context wins over metadata context (W17); the resolved context is
  # stamped on the message metadata, where the dispatcher reads `traceparent`.
  defp with_trace(%{metadata: md} = message, conn) do
    md = if is_map(md), do: md, else: %{}

    ctx =
      AshA2A.Trace.W3C.resolve(AshA2A.Trace.W3C.extract(conn), AshA2A.Trace.W3C.from_metadata(md))

    md =
      Enum.reduce(ctx, md, fn {k, v}, acc -> Map.put(acc, Atom.to_string(k), v) end)

    %{message | metadata: md}
  end

  defp service_param(conn, header, query_key) do
    case get_req_header(conn, header) do
      [] ->
        case conn.query_params do
          %{^query_key => value} when is_binary(value) -> value
          _ -> nil
        end

      values ->
        values
    end
  end

  defp dispatch(%{method: "POST", path_info: ["message:send"]} = conn, opts) do
    handle_send(conn, opts)
  end

  defp dispatch(%{path_info: ["message:send"]} = conn, _opts) do
    method_not_allowed(conn, "POST")
  end

  defp dispatch(%{method: "POST", path_info: ["message:stream"]} = conn, opts) do
    handle_stream(conn, opts)
  end

  defp dispatch(%{path_info: ["message:stream"]} = conn, _opts) do
    method_not_allowed(conn, "POST")
  end

  # A2A v1.1 SendLiveMessage (`POST /message:live`, also under `/{tenant}`).
  defp dispatch(%{method: "POST", path_info: ["message:live"]} = conn, opts) do
    handle_live(conn, opts)
  end

  defp dispatch(%{path_info: ["message:live"]} = conn, _opts) do
    method_not_allowed(conn, "POST")
  end

  defp dispatch(%{method: "GET", path_info: ["tasks", id]} = conn, opts)
       when is_binary(id) and byte_size(id) > 0 and not is_cancel_segment(id) and
              not is_subscribe_segment(id) do
    handle_get(conn, opts, id)
  end

  defp dispatch(%{method: "GET", path_info: ["tasks", segment]} = conn, _opts)
       when is_cancel_segment(segment) do
    method_not_allowed(conn, "POST")
  end

  defp dispatch(%{method: "POST", path_info: ["tasks", segment]} = conn, opts)
       when is_cancel_segment(segment) do
    handle_cancel(conn, opts, binary_part(segment, 0, byte_size(segment) - 7))
  end

  defp dispatch(%{method: "GET", path_info: ["tasks"]} = conn, opts) do
    handle_list(conn, opts)
  end

  # §3.1.6/TCK STREAM-SUB-004: a `:subscribe` for an unknown (or foreign) task
  # answers TaskNotFoundError (404). GET is the current verb; POST is the
  # deprecated alias.
  defp dispatch(%{method: method, path_info: ["tasks", segment]} = conn, opts)
       when method in ["GET", "POST"] and is_subscribe_segment(segment) do
    handle_subscribe(conn, opts, binary_part(segment, 0, byte_size(segment) - 10))
  end

  defp dispatch(%{path_info: ["tasks", segment]} = conn, _opts)
       when is_subscribe_segment(segment) do
    method_not_allowed(conn, "GET, POST")
  end

  # A recognized task path hit with the wrong method answers 405 with an
  # `allow` header, not 404.
  defp dispatch(%{path_info: ["tasks", _]} = conn, _opts) do
    method_not_allowed(conn, "GET")
  end

  # -- /tasks/{id}/pushNotificationConfig[/{configId}] --------------------------
  #
  # The v1.0 REST mapping of the `tasks/pushNotificationConfig/*` JSON-RPC
  # methods. All four verbs run through the same `AshA2A.A2ATransport.PushConfigRPC`
  # handlers the JSON-RPC binding uses (identical error envelopes by
  # construction), gated fail-closed on push notifications being enabled: the
  # disabled answer is the -32003 ErrorInfo envelope, never a 404.

  # The push-config CRUD routes serve the §5.3/TCK REST path
  # `pushNotificationConfigs` (plural, the collection resource) and keep the
  # historical singular `pushNotificationConfig` spelling as an alias —
  # `AshA2A.Protocol.Client`'s REST mode and the repo's courts speak the
  # singular form.
  defp dispatch(%{path_info: ["tasks", id, "pushNotificationConfigs"]} = conn, opts)
       when is_binary(id) and byte_size(id) > 0 do
    push_collection(conn, opts, id)
  end

  defp dispatch(%{path_info: ["tasks", id, "pushNotificationConfigs", config_id]} = conn, opts)
       when is_binary(id) and byte_size(id) > 0 and is_binary(config_id) and
              byte_size(config_id) > 0 do
    push_item(conn, opts, id, config_id)
  end

  defp dispatch(%{path_info: ["tasks", id, "pushNotificationConfig"]} = conn, opts)
       when is_binary(id) and byte_size(id) > 0 do
    push_collection(conn, opts, id)
  end

  defp dispatch(%{path_info: ["tasks", id, "pushNotificationConfig", config_id]} = conn, opts)
       when is_binary(id) and byte_size(id) > 0 and is_binary(config_id) and
              byte_size(config_id) > 0 do
    push_item(conn, opts, id, config_id)
  end

  # -- POST /agent (authenticated extended agent card) ---------------------------

  defp dispatch(%{method: "GET", path_info: ["extendedAgentCard"]} = conn, opts) do
    handle_extended_card(conn, opts)
  end

  defp dispatch(%{path_info: ["extendedAgentCard"]} = conn, _opts) do
    method_not_allowed(conn, "GET")
  end

  # Legacy alias (pre-`GET /extendedAgentCard` spelling).
  defp dispatch(%{method: "POST", path_info: ["agent"]} = conn, opts) do
    handle_extended_card(conn, opts)
  end

  defp dispatch(%{path_info: ["agent"]} = conn, _opts) do
    method_not_allowed(conn, "POST")
  end

  # Machine-readable schema endpoints (mounted only when `serve_schemas: true`;
  # disabled the helper answers :next and these paths fall through to 404).
  # Membership is tested in the body, not a guard: `SchemaEndpoints.paths/0`
  # is a runtime list, and a guard's `in` right operand must be compile-time.
  defp dispatch(%{path_info: path} = conn, opts) do
    if Enum.member?(AshA2A.Transport.SchemaEndpoints.paths(), path) do
      case AshA2A.Transport.SchemaEndpoints.serve(conn, opts) do
        %Plug.Conn{} = conn -> conn
        :next -> not_found(conn)
      end
    else
      not_found(conn)
    end
  end

  # -- push-config CRUD ----------------------------------------------------------

  defp push_collection(conn, opts, task_id) do
    unless_push_enabled(conn, opts, fn ->
      case conn.method do
        "POST" ->
          with {:ok, params, conn} <- read_json_body(conn, opts.max_body_bytes) do
            # The body is the TaskPushNotificationConfig resource; the config
            # object itself is also accepted (taskId comes from the path).
            config = push_protocol_version(params["pushNotificationConfig"] || params, params)

            dispatch_push(
              conn,
              opts,
              "tasks/pushNotificationConfig/set",
              %{"taskId" => task_id, "pushNotificationConfig" => config}
            )
          else
            # `read_json_body/2` is this `with`'s only generator, so no
            # `%Error{}` can reach this else (unlike `handle_send/2`, whose
            # `call_agent/3` step produces one); the %Error clause there is
            # live, this one never was.
            {:error, kind} when kind in [:body_too_large, :parse_error, :unsupported_media_type] ->
              body_error(conn, kind)
          end

        "GET" ->
          conn = Plug.Conn.fetch_query_params(conn)

          params =
            conn.query_params
            |> Map.take(["pageSize", "pageToken"])
            |> Map.put("id", task_id)

          dispatch_push(conn, opts, "tasks/pushNotificationConfig/list", params)

        _other ->
          method_not_allowed(conn, "GET, POST")
      end
    end)
  end

  # v1.1: `protocolVersion` on the TaskPushNotificationConfig passes through
  # to the store (a top-level request value fills a config that omits it).
  defp push_protocol_version(%{} = config, %{"protocolVersion" => pv}) when is_binary(pv) do
    if Map.has_key?(config, "protocolVersion"),
      do: config,
      else: Map.put(config, "protocolVersion", pv)
  end

  defp push_protocol_version(config, _params), do: config

  defp push_item(conn, opts, task_id, config_id) do
    unless_push_enabled(conn, opts, fn ->
      case conn.method do
        "GET" ->
          dispatch_push(conn, opts, "tasks/pushNotificationConfig/get", %{
            "id" => task_id,
            "pushNotificationConfigId" => config_id
          })

        "DELETE" ->
          dispatch_push(conn, opts, "tasks/pushNotificationConfig/delete", %{
            "id" => task_id,
            "pushNotificationConfigId" => config_id
          })

        _other ->
          method_not_allowed(conn, "GET, DELETE")
      end
    end)
  end

  # Fail closed when push notifications are off: the -32003 envelope for every
  # verb, so the routes' existence is not revealed (W6's pinned finding).
  defp unless_push_enabled(conn, opts, continuation) do
    if push_enabled?(opts) do
      continuation.()
    else
      send_error(conn, 400, Error.push_notification_not_supported())
    end
  end

  # Same gate as `AshA2A.A2ATransport.Plug.push_enabled?/1`: the flag AND a
  # running transport instance (the push store hangs off the transport).
  defp push_enabled?(opts),
    do: opts.push_notifications and AshA2A.A2ATransport.running?(opts.transport)

  # Identical envelopes to the JSON-RPC binding by construction: the handler is
  # the very same `PushConfigRPC.handle/4` call `AshA2A.A2ATransport.Plug`
  # dispatches; only the wrapper differs (REST: the error map is the body with
  # `"data"` renamed `"details"`, paired with the §5.4 HTTP status).
  defp dispatch_push(conn, opts, method, params) do
    case PushConfigRPC.handle(method, params, nil, push_ctx(conn, opts)) do
      %{"result" => result} ->
        send_json(conn, 200, push_result(method, result))

      %{"error" => error} ->
        send_rest_error(conn, error)
    end
  end

  # REST shapes (§5.3): list is `{configs, nextPageToken}`, delete is `{}`.
  # Accepts both the bare-list and the v1 `%{"configs", "nextPageToken"}` shapes.
  # Neither member is REQUIRED in `ListTaskPushNotificationConfigsResponse`, so
  # an empty list and an empty token are proto3 defaults and are omitted.
  defp push_result("tasks/pushNotificationConfig/list", configs) when is_list(configs),
    do: push_list_result(configs, nil)

  defp push_result("tasks/pushNotificationConfig/list", %{} = result),
    do: push_list_result(Map.get(result, "configs") || [], Map.get(result, "nextPageToken"))

  defp push_result("tasks/pushNotificationConfig/list", _other), do: %{}

  defp push_result("tasks/pushNotificationConfig/delete", _), do: %{}

  # set echoes the nested legacy shape when the body was nested: flatten to the
  # v1 TaskPushNotificationConfig the other verbs answer.
  defp push_result(
         "tasks/pushNotificationConfig/set",
         %{"pushNotificationConfig" => %{} = inner} = result
       ),
       do: Map.put(inner, "taskId", result["taskId"])

  defp push_result(_method, result), do: result

  defp push_list_result(configs, token) do
    %{}
    |> then(&if(configs == [], do: &1, else: Map.put(&1, "configs", configs)))
    |> then(&if(token in [nil, ""], do: &1, else: Map.put(&1, "nextPageToken", token)))
  end

  # The same ctx shape `AshA2A.A2ATransport.Plug.ctx/2` builds (read-only reuse).
  defp push_ctx(conn, opts) do
    %{
      agent: opts.agent,
      transport: opts.transport,
      push_opts: AshA2A.A2ATransport.TaskEvents.push_opts(opts.transport),
      principal: scoped_caller(conn),
      wire: :v1,
      a2a_version: AshA2A.Protocol.DowngradeWire.version(conn)
    }
  end

  # -- POST /agent ---------------------------------------------------------------

  # The `AshA2A.A2ATransport.ExtendedCard` provider flow, mirrored with the REST
  # envelope: no provider -> -32007; provider but no verified identity -> 401
  # with a Bearer challenge; provider error -> -32007; success is the
  # provider-extended card, stripped of the internal credential keys. The public
  # card is never substituted for a failure.
  defp handle_extended_card(conn, opts) do
    if is_nil(opts.extended_card) do
      send_error(conn, 400, Error.authenticated_extended_card_not_configured())
    else
      case AshA2A.Protocol.Plug.Auth.get_identity(conn) do
        nil ->
          conn
          |> put_resp_header("www-authenticate", "Bearer")
          |> send_error(401, Error.invalid_request("authentication required"))

        identity ->
          base_url = AshA2A.Protocol.Plug.get_base_url(conn) || opts.base_url

          public =
            ExtendedCard.public_card(conn, %{
              a2a: %{
                base_url: base_url,
                agent: opts.agent,
                agent_card_opts: Map.get(opts, :agent_card_opts, []),
                capability_overrides:
                  if(push_enabled?(opts),
                    do: %{extended_agent_card: true, push_notifications: true},
                    else: %{extended_agent_card: true}
                  )
              }
            })

          case invoke_provider(opts.extended_card, identity, public) do
            {:ok, card} when is_map(card) ->
              # Per-caller body: never cacheable by a shared cache (mirrors
              # AshA2A.A2ATransport.ExtendedCard).
              conn
              |> put_resp_header("cache-control", "private, no-store")
              |> send_json(
                200,
                card
                |> strip_internal_keys()
                |> ExtendedCard.resign(%{
                  a2a: %{
                    agent_card_opts: opts[:agent_card_opts] || [],
                    sign_with: Map.get(opts, :sign_with)
                  }
                })
              )

            {:error, reason} ->
              send_error(
                conn,
                400,
                Error.authenticated_extended_card_not_configured(log_provider_failure(reason))
              )

            other ->
              send_error(
                conn,
                400,
                Error.authenticated_extended_card_not_configured(log_provider_failure(other))
              )
          end
      end
    end
  end

  # The ExtendedCard provider contract (read-only reuse): a 2-arity fun, or an
  # `{m, f, a}` resolved through `AshA2A.CallbackRegistry` (a non-member yields
  # `{:error, %{code: :callback_not_permitted}}` without ever running).
  defp invoke_provider(provider, identity, public) do
    do_invoke(provider, identity, public)
  rescue
    e -> {:error, {:provider_raised, SafeError.redact(e)}}
  end

  defp do_invoke(fun, identity, public) when is_function(fun, 2), do: fun.(identity, public)

  defp do_invoke({m, f, a}, identity, public) when is_atom(m) and is_atom(f) and is_list(a),
    do: AshA2A.CallbackRegistry.invoke(m, f, [identity, public | a])

  defp do_invoke(other, _identity, _public),
    do: {:error, {:invalid_provider, other}}

  # Deep drop of the internal credential keys from every map in the card (the
  # same key set `AshA2A.A2ATransport.Ownership` strips from task payloads, kept
  # in sync by court) -- a provider cannot stream credentials onto the wire by
  # embedding them in skills, nested metadata or any other field.
  @internal_keys ["a2a.auth", "ash_a2a.owner", :stream]

  defp strip_internal_keys(%{} = card),
    do: card |> Map.drop(@internal_keys) |> Map.new(fn {k, v} -> {k, strip_internal_keys(v)} end)

  defp strip_internal_keys(list) when is_list(list), do: Enum.map(list, &strip_internal_keys/1)
  defp strip_internal_keys(other), do: other

  # -- agent card ------------------------------------------------------------

  defp serve_agent_card(conn, opts) do
    base_url = AshA2A.Protocol.Plug.get_base_url(conn) || opts.base_url

    if is_nil(base_url) do
      raise ArgumentError,
            "AshA2A.Transport.HTTPJSON requires :base_url for agent card requests"
    end

    case agent_card(opts.agent) do
      {:ok, card} -> serve_card_body(conn, opts, base_url, card)
      {:error, %Error{} = error} -> send_error(conn, status_for(error), error)
    end
  end

  defp serve_card_body(conn, opts, base_url, card) do
    # `:sign_with` serves the memoised signed card (same option and schemes
    # as the JSON-RPC plugs; see `AshA2A.Protocol.Plug.CardServe.signed_body/2`).
    body =
      AshA2A.Protocol.Plug.CardServe.signed_body(
        card_json(card, opts, base_url),
        Map.get(opts, :sign_with)
      )

    etag = <<?"::utf8, :crypto.hash(:sha512, body) |> Base.encode16(case: :lower)::binary, ?"::utf8>>

    last_modified =
      opts
      |> Map.get(:last_modified, DateTime.utc_now())
      |> AshA2A.Protocol.Plug.CardServe.http_date()

    conn =
      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("last-modified", last_modified)
      |> put_resp_header("cache-control", "max-age=60")

    if AshA2A.Protocol.Plug.CardServe.not_modified?(conn, etag, last_modified) do
      send_resp(conn, 304, "")
    else
      conn
      |> put_resp_content_type(Map.get(conn.private, :a2a_http_json_ct, @json_ct))
      |> send_resp(200, body)
    end
  end

  # Same encode path as the JSON-RPC transport: the vendored encoder via the
  # transport plug's public `agent_card_json/3` (consumed read-only). The
  # capabilities are truthful for THIS binding: push is advertised only when
  # push routes are live, the extended card only when a provider is set.
  defp card_json(card, opts, base_url) do
    AshA2A.Transport.Plug.agent_card_json(
      card,
      %{
        agent_card_opts: Map.get(opts, :agent_card_opts, []),
        push_notifications: push_enabled?(opts),
        extended_card: not is_nil(opts.extended_card),
        extensions: []
      },
      base_url
    )
  end

  # -- POST /message:send ------------------------------------------------------

  defp handle_send(conn, opts) do
    with {:ok, params, conn} <- read_json_body(conn, opts.max_body_bytes),
         :ok <- validate_message_params("message/send", params),
         {:ok, message} <- decode_message_opt(params),
         {:ok, result, push_config, cfg} <- execute_send(conn, opts, params, message) do
      case result do
        %AshA2A.Protocol.Task{} = task ->
          history = Request.history_length(configuration(params))
          attach_push(conn, opts, task, push_config)
          publish_task(opts, task)
          # v1.0 SendMessageResponse oneof wrapper (`{"task" | "message"}`):
          # the TCK validates the body against the SendMessageResponse schema
          # (additionalProperties: false, task|message keys only), so a bare
          # task at the root fails the matrix's DM-*/CORE-SEND schema class.
          send_json(conn, 200, %{"task" => encode_task(task, history, cfg.timeline_length)})

        %AshA2A.Protocol.Message{} = message ->
          {:ok, encoded} = AshA2A.Protocol.JSON.encode(message)
          send_json(conn, 200, %{"message" => encoded})
      end
    else
      {:error, %Error{} = error} ->
        send_error(conn, status_for(error), error)

      {:error, kind} when kind in [:body_too_large, :parse_error, :unsupported_media_type] ->
        body_error(conn, kind)

      {:error, reason} ->
        error = error_for(reason)
        send_error(conn, status_for(error), error)
    end
  end

  # Shared send pipeline for message:send and the live uplink/downlink send:
  # v1.1 configuration (timelineLength / ifGenerationMatch), inline push
  # admission, client `artifactUpdates` (user_artifacts capability gate), the
  # agent call, output-mode validation. `message` may be nil only for an
  # artifact-only request (the task is then named by the first update).
  defp execute_send(conn, opts, params, message, output_modes? \\ true, extra_call_opts \\ []) do
    with {:ok, cfg} <- v11_config(params),
         {:ok, push_config} <- inline_push(params, opts),
         {:ok, updates} <- decode_updates(params, opts),
         message = message && with_trace(message, conn),
         call_opts = Keyword.merge(call_opts(params, message, conn, opts, cfg), extra_call_opts),
         {:ok, result} <- run_send(opts.agent, message, updates, call_opts, params, cfg, conn),
         {:ok, result} <- maybe_output_modes(result, call_opts, output_modes?) do
      {:ok, result, push_config, cfg}
    end
  end

  defp maybe_output_modes(result, _call_opts, false), do: {:ok, result}

  defp maybe_output_modes(result, call_opts, true) do
    AshA2A.Protocol.InputModeValidator.apply_output_modes(
      result,
      Keyword.get(call_opts, :accepted_output_modes)
    )
  end

  # A non-negative int64 query/body value (integer or numeric string).
  defp nonneg(nil, _name), do: {:ok, nil}
  defp nonneg(n, _name) when is_integer(n) and n >= 0 and n <= 9_223_372_036_854_775_807,
    do: {:ok, n}

  defp nonneg(s, name) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} when n >= 0 and n <= 9_223_372_036_854_775_807 -> {:ok, n}
      _ -> {:error, Error.invalid_params("\"#{name}\" must be a non-negative integer")}
    end
  end

  defp nonneg(_other, name),
    do: {:error, Error.invalid_params("\"#{name}\" must be a non-negative integer")}

  defp v11_config(params) do
    cfg = configuration(params)

    with {:ok, timeline} <- nonneg(cfg["timelineLength"], "timelineLength"),
         {:ok, if_gen} <- nonneg(cfg["ifGenerationMatch"], "ifGenerationMatch") do
      {:ok, %{timeline_length: timeline, if_generation_match: if_gen}}
    end
  end

  # `artifactUpdates`: refused (-32004 -> 400 UNSUPPORTED_OPERATION) unless the
  # agent card declares `capabilities.user_artifacts`, BEFORE any work starts.
  defp decode_updates(params, opts) do
    case Map.get(params, "artifactUpdates") do
      nil ->
        {:ok, []}

      [] ->
        {:ok, []}

      raw when is_list(raw) ->
        with {:ok, card} <- agent_card(opts.agent),
             :ok <- AshA2A.Protocol.ClientArtifacts.check_user_artifacts(card, raw) do
          case AshA2A.Protocol.ClientArtifacts.decode_updates(raw) do
            {:ok, decoded} ->
              {:ok, decoded}

            {:error, reason} ->
              {:error,
               Error.invalid_params(
                 safe_invalid_param_message(
                   reason,
                   "invalid artifactUpdates",
                   "invalid artifactUpdates: "
                 )
               )}
          end
        end

      _ ->
        {:error, Error.invalid_params("\"artifactUpdates\" must be an array")}
    end
  end

  # `{:ok, card}` (card may legitimately be nil) or a typed 503 UNAVAILABLE
  # error when the agent process is dead / unresponsive.
  defp agent_card(agent) do
    {:ok, GenServer.call(agent, :get_agent_card)}
  catch
    :exit, reason -> {:error, agent_unavailable({:agent_exit, reason})}
  end

  # Message present -> normal call, then client artifacts applied to the
  # resulting task. Message absent (artifact-only) -> generation check against
  # the named, owned task, then the updates alone.
  defp run_send(agent, nil, updates, _call_opts, params, cfg, conn) do
    task_id = artifact_only_task_id(params)

    with true <-
           is_binary(task_id) or
             {:error, Error.invalid_params("artifact-only requests must name a taskId")},
         {:ok, task} <- owned_task(agent, scoped_caller(conn), task_id),
         :ok <- AshA2A.Protocol.ClientArtifacts.check_generation(task, cfg.if_generation_match),
         {:ok, task} <-
           GenServer.call(
             agent,
             {:apply_artifact_updates, task_id, updates, cfg.if_generation_match}
           ) do
      {:ok, task}
    else
      {:error, _} = error -> error
    end
  catch
    :exit, reason -> {:error, agent_unavailable({:agent_exit, reason})}
  end

  defp run_send(agent, message, updates, call_opts, _params, _cfg, _conn) do
    with {:ok, result} <- call_agent(agent, message, call_opts) do
      apply_client_updates(agent, result, updates)
    end
  end

  defp apply_client_updates(_agent, result, []), do: {:ok, result}

  defp apply_client_updates(agent, %AshA2A.Protocol.Task{id: id}, updates) do
    GenServer.call(agent, {:apply_artifact_updates, id, updates})
  catch
    :exit, reason -> {:error, agent_unavailable({:agent_exit, reason})}
  end

  defp apply_client_updates(_agent, result, _updates), do: {:ok, result}

  defp artifact_only_task_id(params) do
    case params["artifactUpdates"] do
      [%{"taskId" => id} | _] when is_binary(id) and id != "" -> id
      _ -> if is_binary(params["taskId"]) and params["taskId"] != "", do: params["taskId"]
    end
  end

  # Message is optional only when a non-empty `artifactUpdates` list is present.
  defp decode_message_opt(params) do
    case {params["message"], params["artifactUpdates"]} do
      {nil, [_ | _]} -> {:ok, nil}
      _ -> decode_message(params)
    end
  end

  # `configuration` tolerates non-map input (the schema check below refuses
  # it before any agent call; readers elsewhere must still never crash).
  defp configuration(params) do
    case params["configuration"] do
      %{} = configuration -> configuration
      _ -> %{}
    end
  end

  defp validate_message_params(method, params) do
    with :ok <- Request.validate_params(%Request{jsonrpc: "2.0", method: method, params: params}) do
      case params["configuration"] do
        nil -> :ok
        %{} -> :ok
        _ -> {:error, Error.invalid_params("\"configuration\" must be a JSON object")}
      end
    end
  end

  # Same contract as the JSON-RPC plug: `configuration.pushNotificationConfig`
  # is honored when push is enabled (URL admitted BEFORE any work starts) and
  # refused with -32003 otherwise -- never silently ignored.
  defp inline_push(params, opts) do
    # v1.1 names the member `taskPushNotificationConfig`
    # (`SendMessageConfiguration.task_push_notification_config`); the 1.0
    # spelling `pushNotificationConfig` is still read.
    configuration = configuration(params)

    case configuration["taskPushNotificationConfig"] || configuration["pushNotificationConfig"] do
      nil ->
        {:ok, nil}

      config ->
        if push_enabled?(opts) do
          with :ok <-
                 PushConfigRPC.preflight(
                   config,
                   AshA2A.A2ATransport.TaskEvents.push_opts(opts.transport)
                 ),
               do: {:ok, config}
        else
          {:error, Error.push_notification_not_supported()}
        end
    end
  end

  defp attach_push(_conn, _opts, _task, nil), do: :ok

  defp attach_push(conn, opts, task, config),
    do: PushConfigRPC.attach_inline(task.id, config, push_ctx(conn, opts))

  # Publishes the task through the shared per-task event log so configured
  # webhooks (and any SSE subscriber) observe REST-created/cancelled tasks
  # exactly like JSON-RPC ones. A no-op when no transport is configured.
  defp publish_task(%{transport: nil}, _task), do: :ok

  defp publish_task(%{transport: transport} = opts, task) do
    if AshA2A.A2ATransport.running?(transport) do
      wire = encode_task(task, nil)
      final? = closed_state?(task.status.state)

      AshA2A.A2ATransport.TaskEvents.publish(
        transport,
        task.id,
        "task",
        %{"task" => wire},
        final?
      )

      # A task answered while still running: follow it, so its push configs
      # hear the later states too.
      AshA2A.A2ATransport.DetachedWatch.start(opts.agent, transport, task)
    end

    :ok
  end

  # Same closed-state set as AshA2A.A2ATransport.Plug (a paused task is a
  # closed stream segment, not a terminal task).
  defp closed_state?(state),
    do:
      state in [
        :completed,
        :canceled,
        :cancelled,
        :failed,
        :rejected,
        :input_required,
        :auth_required
      ]

  # -- POST /message:stream -----------------------------------------------------
  #
  # The §11 streaming binding: `text/event-stream`, one StreamResponse JSON
  # object per `data:` frame (the same `{"task" | "statusUpdate" |
  # "artifactUpdate" | "message"}` discriminator wrapper the codec's
  # `encode_stream_response/1` emits for the JSON-RPC binding's SSE frames,
  # minus the JSON-RPC envelope). The agent-call flow mirrors
  # `AshA2A.Transport.Plug.stream_message/4` (read-only reuse): a task whose
  # metadata carries a `:stream` enum emits its chunks as framed
  # TaskArtifactUpdateEvents sharing one artifactId (`append`/`lastChunk`),
  # a plain task replays task -> artifact events -> final status, a Message
  # answer is a single frame, and every failure before the stream starts is
  # the AIP-193 JSON error envelope.

  # Admit first (spec 3.1.2): the send is admitted with `return_immediately`
  # and this process joins the task's subscriber fan-out at admission
  # (`AshA2A.Transport.Follow.admit_opts/1`), so the Task frame is written
  # before the handler runs and its id is usable at once. The stream then
  # carries one event per stored mutation until the task is terminal or
  # interrupted; while the handler is quiet a `: keepalive` comment is written
  # every tick, the stream is not cut for silence.
  defp handle_stream(conn, opts) do
    with {:ok, params, conn} <- read_json_body(conn, opts.max_body_bytes),
         :ok <- validate_message_params("message/stream", params),
         {:ok, message} <- decode_message(params),
         {:ok, result, push_config, _cfg} <-
           execute_send(conn, opts, params, message, false, Follow.admit_opts([])) do
      conn = start_sse(conn)

      case result do
        %AshA2A.Protocol.Task{} = task ->
          attach_push(conn, opts, task, push_config)
          publish_task(opts, task)
          follow_task(conn, opts, task)

        %AshA2A.Protocol.Message{} = msg ->
          {:ok, encoded} = AshA2A.Protocol.JSON.encode(msg)
          send_raw_frame(conn, %{"message" => encoded})
      end
    else
      {:error, %Error{} = error} ->
        send_error(conn, status_for(error), error)

      {:error, kind} when kind in [:body_too_large, :parse_error, :unsupported_media_type] ->
        body_error(conn, kind)

      {:error, reason} ->
        error = error_for(reason)
        send_error(conn, status_for(error), error)
    end
  end

  # The opening Task already reflects every client message on its timeline;
  # only later mutations follow it (spec 3.2.7: no event twice).
  defp follow_task(conn, opts, task) do
    wired = Follow.wire(task)

    stream_opts =
      [subscribed?: true, keepalive: true] ++
        Follow.stream_opts(Map.get(opts, :stream, []))

    opts.agent
    |> Follow.events(wired, [wired], :send, stream_opts)
    |> Enum.reduce_while(conn, fn
      :keepalive, conn ->
        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} -> {:cont, conn}
          {:error, _closed} -> {:halt, conn}
        end

      event, conn ->
        {:ok, encoded} = AshA2A.Protocol.JSON.encode_stream_response(event)

        # These events come from the agent fan-out, not the transport log, so
        # no log seq exists; the task generation (strictly increasing per task,
        # the same cursor `?lastSeenGeneration=` resumes from) is the `id:`.
        case write_raw_frame(conn, encoded, AshA2A.A2ATransport.TaskEvents.generation_of(encoded)) do
          {:ok, conn} -> {:cont, conn}
          {:error, conn} -> {:halt, conn}
        end
    end)
  end

  defp start_sse(conn) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> send_chunked(200)
  end

  defp send_frame(conn, struct) do
    {_status, conn} = write_frame(conn, struct)
    conn
  end

  defp write_frame(conn, struct) do
    {:ok, encoded} = AshA2A.Protocol.JSON.encode_stream_response(struct)
    write_raw_frame(conn, encoded, nil)
  end

  defp send_raw_frame(conn, encoded) do
    {_status, conn} = write_raw_frame(conn, encoded, nil)
    conn
  end

  # `{:error, conn}` means the client is gone: callers stop their loop. A
  # logged event carries its seq as the SSE `id:` line (Last-Event-ID resume).
  defp write_raw_frame(conn, encoded, seq) do
    case AshA2A.Protocol.DowngradeWire.frame(conn, encoded) do
      :drop ->
        {:ok, conn}

      {:ok, encoded} ->
        id_line = if is_integer(seq), do: "id: #{seq}\n", else: ""
        data = id_line <> "data: " <> Jason.encode!(encoded) <> "\n\n"

        case chunk(conn, data) do
          {:ok, conn} -> {:ok, conn}
          {:error, _closed} -> {:error, conn}
        end
    end
  end

  # `AshA2A.Protocol.JSON.decode(nil, :message)` raises on the missing
  # required `messageId`, so the presence check happens here, at the
  # transport boundary, and answers the spec's 400 not a 500.
  defp decode_message(params) do
    case params["message"] do
      %{} = message_map ->
        case AshA2A.Protocol.JSON.decode(message_map, :message) do
          {:ok, _message} = ok ->
            ok

          {:error, reason} ->
            {:error,
             Error.invalid_params(safe_invalid_param_message(reason, "\"message\" is invalid"))}
        end

      _ ->
        {:error, Error.invalid_params("\"message\" is required")}
    end
  end

  defp safe_invalid_param_message(reason, fallback, prefix \\ "") do
    case SafeError.redact(reason) do
      detail when is_binary(detail) and detail != "" -> prefix <> detail
      _other -> fallback
    end
  end

  # Metadata layers, later wins: init -> put_metadata -> body "metadata" ->
  # verified auth. The verified auth is last so no caller field can forge it
  # (same layering as `AshA2A.Transport.Plug.call_opts/3`).
  defp call_opts(params, message, conn, opts, cfg) do
    message_metadata = if message, do: message.metadata, else: %{}

    conn_metadata = AshA2A.Protocol.Plug.get_metadata(conn) || %{}

    params_metadata =
      case params["metadata"] do
        %{} = m -> Map.drop(m, ["a2a.auth", Runtime.owner_key()] ++ @tenant_keys)
        _ -> %{}
      end

    metadata = opts.metadata |> Map.merge(conn_metadata) |> Map.merge(params_metadata)
    metadata = if auth = auth(conn), do: Map.put(metadata, "a2a.auth", auth), else: metadata

    # W12: the path tenant is bound AFTER any client-supplied tenant is dropped.
    metadata =
      case tenant(conn) do
        nil -> metadata
        tenant -> metadata |> Map.drop(@tenant_keys) |> Map.put("ash_a2a.tenant", tenant)
      end

    # W17: the resolved trace context (already stamped on the message).
    metadata =
      Enum.reduce(AshA2A.Trace.W3C.from_metadata(message_metadata), metadata, fn {k, v}, acc ->
        Map.put(acc, Atom.to_string(k), v)
      end)

    configuration = configuration(params)

    []
    |> put_opt(:return_immediately, Request.return_immediately(configuration))
    |> put_opt(:accepted_output_modes, Request.accepted_output_modes(configuration))
    |> put_opt(:principal, scoped_caller(conn))
    |> put_opt(:task_id, message && message.task_id)
    |> put_opt(:context_id, message && message.context_id)
    |> put_opt(:if_generation_match, cfg.if_generation_match)
    |> put_opt(:metadata, if(metadata == %{}, do: nil, else: metadata))
  end

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, key, value), do: [{key, value} | opts]

  defp call_agent(agent, message, call_opts) do
    case AshA2A.Protocol.call(agent, message, call_opts) do
      {:error, {:agent_exit, _} = reason} -> {:error, agent_unavailable(reason)}
      other -> other
    end
  catch
    :exit, reason -> {:error, agent_unavailable({:agent_exit, reason})}
  end

  # -- GET /tasks/{id} ---------------------------------------------------------

  defp handle_get(conn, opts, task_id) do
    conn = Plug.Conn.fetch_query_params(conn)
    history = history_param(conn.query_params)

    with false <- match?({:error, _}, history),
         {:ok, timeline} <- nonneg(conn.query_params["timelineLength"], "timelineLength"),
         {:ok, current_gen} <- nonneg(conn.query_params["currentGeneration"], "currentGeneration") do
      principal = scoped_caller(conn)

      with {:ok, task} <- owned_task(opts.agent, principal, task_id),
           {:ok, task} <- long_poll(opts.agent, principal, task, current_gen) do
        send_json(conn, 200, encode_task(task, history, timeline))
      else
        {:error, %Error{} = error} -> send_error(conn, status_for(error), error)
        {:error, _} -> send_error(conn, 404, Error.task_not_found())
      end
    else
      true ->
        {:error, %Error{} = error} = history
        send_error(conn, status_for(error), error)

      {:error, %Error{} = error} ->
        send_error(conn, status_for(error), error)
    end
  end

  # v1.1 long-poll (spec 3.2.7): `currentGeneration` set and the task's
  # generation not yet greater -> hold the request until it advances, the task
  # is terminal, or `config :ash_a2a, :long_poll_timeout_ms` elapses (then the
  # current state is answered). Bandit does not bound a running handler, so
  # the hold is limited only by that deadline. Subscribing first and re-reading
  # closes the register/mutate race.
  defp long_poll(_agent, _principal, task, nil), do: {:ok, task}

  defp long_poll(agent, principal, task, current_gen) do
    if advanced?(task, current_gen) do
      {:ok, task}
    else
      deadline =
        System.monotonic_time(:millisecond) +
          AshA2A.Protocol.ClientArtifacts.long_poll_timeout_ms()

      case subscribe_agent(agent, task.id) do
        {:ok, _snapshot} ->
          with {:ok, fresh} <- owned_task(agent, principal, task.id) do
            wait_generation(agent, principal, fresh, current_gen, deadline)
          end

        _terminal_or_error ->
          {:ok, task}
      end
    end
  end

  defp advanced?(task, current_gen),
    do:
      AshA2A.Protocol.Task.Generation.generation_of(task) > current_gen or
        AshA2A.Protocol.Task.terminal?(task)

  defp wait_generation(agent, principal, task, current_gen, deadline) do
    if advanced?(task, current_gen) do
      {:ok, task}
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)
      task_id = task.id

      receive do
        {:a2a_task_event, ^task_id, _snapshot} ->
          with {:ok, fresh} <- owned_task(agent, principal, task_id) do
            wait_generation(agent, principal, fresh, current_gen, deadline)
          end
      after
        remaining -> {:ok, task}
      end
    end
  end

  # §11.5: request parameters arrive as query parameters on the REST binding.
  defp history_param(query_params) do
    case Request.history_length(query_params) do
      nil ->
        nil

      value when is_integer(value) ->
        value

      value when is_binary(value) ->
        case Integer.parse(value) do
          {n, ""} when n >= 0 -> n
          _ -> {:error, Error.invalid_params("\"historyLength\" must be a non-negative integer")}
        end

      _other ->
        {:error, Error.invalid_params("\"historyLength\" must be a non-negative integer")}
    end
  end

  # -- GET /tasks ---------------------------------------------------------------

  # §5.3 tasks/list over REST. Per §11.5 the request parameters arrive as
  # query parameters, so the string-typed query values are coerced into the
  # JSON-RPC `tasks/list` params shapes and then validated by the very same
  # `AshA2A.Protocol.ListTasksParams.validate/1` the JSON-RPC and gRPC bindings
  # run; a value that cannot be coerced stays a binary and fails that
  # validation, so all bindings reject the same values. The listing is
  # owner-scoped through the same `{:ash_a2a_list_tasks, principal, params}`
  # GenServer call `AshA2A.Transport.Plug.handle_list/2` makes, whose runtime
  # (`AshA2A.Transport.Runtime.list_tasks_for`) applies the real
  # `AshA2A.Protocol.Task.Filter` semantics (sort -> filter -> paginate) over
  # only the verified caller's tasks.
  defp handle_list(conn, opts) do
    conn = Plug.Conn.fetch_query_params(conn)
    params = list_params(conn.query_params)

    with :ok <- validate_list_params(params),
         {:ok, %{tasks: tasks} = result} <- list_tasks(opts.agent, scoped_caller(conn), params) do
      send_json(conn, 200, %{
        "tasks" =>
          Enum.map(
            tasks,
            &encode_task(
              &1,
              nil,
              if(is_integer(params["timelineLength"]), do: params["timelineLength"])
            )
          ),
        "totalSize" => result.total_size,
        "pageSize" => result.page_size,
        "nextPageToken" => result.next_page_token
      })
    else
      {:error, %Error{} = error} ->
        send_error(conn, status_for(error), error)

      {:error, :invalid_page_token} ->
        send_error(conn, 400, Error.invalid_params("\"pageToken\" is invalid"))

      {:error, :invalid_filter} ->
        send_error(conn, 400, Error.invalid_params("\"statusTimestampAfter\" is invalid"))

      {:error, reason} ->
        error = error_for(reason)
        send_error(conn, status_for(error), error)
    end
  end

  defp list_params(query_params) do
    query_params
    |> Map.take([
      "pageSize",
      "pageToken",
      "status",
      "contextId",
      "statusTimestampAfter",
      "historyLength",
      "timelineLength",
      "includeArtifacts"
    ])
    |> Map.new(fn
      {"pageSize", value} -> {"pageSize", integer_param(value)}
      {"timelineLength", value} -> {"timelineLength", integer_param(value)}
      {"historyLength", value} -> {"historyLength", integer_param(value)}
      {"includeArtifacts", value} -> {"includeArtifacts", boolean_param(value)}
      {key, value} -> {key, value}
    end)
  end

  defp integer_param(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> value
    end
  end

  defp integer_param(value), do: value

  # Only the literal query values `true`/`false` are booleans; anything else
  # stays a binary and is refused by the shared validator (never read as false).
  defp boolean_param("true"), do: true
  defp boolean_param("false"), do: false
  defp boolean_param(value), do: value

  # Same validator as the JSON-RPC and gRPC bindings (400 INVALID_ARGUMENT).
  defp validate_list_params(params) do
    case AshA2A.Protocol.ListTasksParams.validate(params) do
      :ok -> :ok
      {:error, message} -> {:error, AshA2A.Protocol.ListTasksParams.to_error(message)}
    end
  end

  defp list_tasks(agent, principal, params) do
    GenServer.call(agent, {:ash_a2a_list_tasks, principal, params})
  catch
    :exit, reason -> {:error, agent_unavailable({:agent_exit, reason})}
  end

  # -- GET /tasks/{id}:subscribe ------------------------------------------------
  #
  # Snapshot first (`{"task": ...}` frame), then the transport's logged
  # backlog and live events (when a `:transport` is running) plus the agent's
  # own subscriber fan-out, until a final event. A TERMINAL task has nothing
  # left to follow and answers 400 UNSUPPORTED_OPERATION (§3.1.6,
  # STREAM-SUB-003). Unknown/foreign task -> 404.
  #
  # v1.1: `?lastSeenGeneration=N` resumes WITHOUT the snapshot frame (the
  # client already holds the task through generation N); events at or below N
  # are suppressed, and a task already past N with no logged backlog gets one
  # catch-up statusUpdate. Absent, the snapshot is sent first as before.
  defp handle_subscribe(conn, opts, task_id) do
    conn = Plug.Conn.fetch_query_params(conn)

    with {:ok, last_seen} <- nonneg(conn.query_params["lastSeenGeneration"], "lastSeenGeneration") do
      case owned_task(opts.agent, scoped_caller(conn), task_id) do
        {:ok, task} ->
          if AshA2A.Protocol.Task.terminal?(task) do
            send_error(conn, 400, Error.unsupported_operation("tasks:subscribe"))
          else
            stream_subscription(conn, opts, task, last_seen)
          end

        {:error, %Error{} = error} ->
          send_error(conn, status_for(error), error)

        {:error, _} ->
          send_error(conn, 404, Error.task_not_found())
      end
    else
      {:error, %Error{} = error} -> send_error(conn, status_for(error), error)
    end
  end

  defp stream_subscription(conn, opts, task, last_seen) do
    transport = opts.transport
    transport? = transport != nil and AshA2A.A2ATransport.running?(transport)
    gen = AshA2A.Protocol.Task.Generation.generation_of(task)

    backlog =
      if transport?,
        do:
          transport
          |> AshA2A.A2ATransport.TaskEvents.subscribe(task.id)
          |> Enum.reject(fn {_, k, _, _} -> k == "task" end),
        else: []

    # One event per task mutation, each at the task's generation after it and
    # none at a generation the client already holds (A2A v1.1 3.2.7): `floor`
    # is the highest generation delivered so far (the snapshot's, or
    # `lastSeenGeneration`), whichever source an event comes from. `prev` is
    # the last snapshot seen, which the agent fan-out's next one is compared
    # with (`AshA2A.Protocol.Task.Delta`).
    st = %{
      floor: last_seen || gen,
      seen: last_seen || gen,
      v11?: v11?(conn),
      prev: task,
      agent: opts.agent
    }

    conn = start_sse_once(conn)

    # Register with the agent fan-out BEFORE the snapshot goes out. Events
    # racing the snapshot queue in the mailbox and follow it in order.
    registered = subscribe_agent(opts.agent, task.id)
    {conn, st} =
      if last_seen == nil do
        case write_frame(conn, Runtime.wire_task(task)) do
          {:ok, conn} -> {conn, st}
          {:error, conn} -> {conn, Map.put(st, :closed, true)}
        end
      else
        {conn, st}
      end

    {conn, last, final?, st} =
      if Map.get(st, :closed, false) do
        {conn, 0, true, st}
      else
        Enum.reduce_while(backlog, {conn, 0, false, st}, fn {seq, _kind, payload, final?},
                                                            {conn, _last, _, st} ->
          {conn, st} = send_logged(conn, seq, payload, st)

          cond do
            Map.get(st, :closed, false) -> {:halt, {conn, seq, true, st}}
            final? -> {:halt, {conn, seq, true, st}}
            true -> {:cont, {conn, seq, false, st}}
          end
        end)
      end

    # A resume behind the stored task with no logged events to replay: the
    # missed mutations are derived from the stored task itself.
    {conn, st} =
      if is_integer(last_seen) and gen > st.floor do
        send_delta(conn, AshA2A.Protocol.Task.Delta.events_after(task, st.floor), st)
      else
        {conn, st}
      end

    # Mutations between the read above and the fan-out registration.
    {conn, st} =
      case registered do
        {:ok, %AshA2A.Protocol.Task{} = current} ->
          {conn, st} = send_delta(conn, AshA2A.Protocol.Task.Delta.events(task, current), st)
          {conn, %{st | prev: current}}

        _ ->
          {conn, st}
      end

    try do
      if final? or Map.get(st, :closed, false),
        do: conn,
        else: follow_subscription(conn, task.id, last, 0, st)
    after
      if transport?, do: AshA2A.A2ATransport.TaskEvents.unsubscribe(transport, task.id)
    end
  end

  # A logged transport event: delivered unless the client already holds its
  # generation.
  defp send_logged(conn, seq, payload, st) do
    if frame_allowed?(payload, st) do
      gen = payload_generation(payload)
      floor = if is_integer(gen), do: max(gen, st.floor), else: st.floor
      st = %{st | floor: floor, seen: max(st.seen, floor)}

      case write_raw_frame(conn, payload, seq) do
        {:ok, conn} -> {conn, st}
        {:error, conn} -> {conn, Map.put(st, :closed, true)}
      end
    else
      {conn, st}
    end
  end

  # Events derived from a task snapshot (`Task.Delta`), newer than the floor.
  defp send_delta(conn, _events, %{closed: true} = st), do: {conn, st}

  defp send_delta(conn, events, st) do
    Enum.reduce_while(events, {conn, st}, fn {gen, event}, {conn, st} ->
      cond do
        gen <= st.floor ->
          {:cont, {conn, st}}

        match?(%AshA2A.Protocol.Event.MessageUpdate{}, event) and not st.v11? ->
          {:cont, {conn, %{st | floor: gen, seen: gen}}}

        true ->
          st = %{st | floor: gen, seen: gen}

          case write_frame(conn, event) do
            {:ok, conn} -> {:cont, {conn, st}}
            {:error, conn} -> {:halt, {conn, Map.put(st, :closed, true)}}
          end
      end
    end)
  end

  # The SSE response is started once.
  defp start_sse_once(%Plug.Conn{state: :chunked} = conn), do: conn
  defp start_sse_once(conn), do: start_sse(conn)

  # messageUpdate frames never reach pre-1.1 consumers; with a resume floor,
  # frames at or below it are suppressed.
  defp frame_allowed?(%{"messageUpdate" => _}, %{v11?: false}), do: false

  defp frame_allowed?(payload, %{floor: floor}) when is_integer(floor) do
    case payload_generation(payload) do
      nil -> true
      gen -> gen > floor
    end
  end

  defp frame_allowed?(_payload, _st), do: true

  defp payload_generation(%{} = payload) do
    Enum.find_value(["statusUpdate", "artifactUpdate", "messageUpdate"], fn key ->
      with %{"generation" => g} <- update_map(payload, key),
           {n, ""} <- g |> to_string() |> Integer.parse() do
        n
      else
        nil -> nil
        %{} -> nil
        :error -> nil
        {_n, _rest} -> nil
      end
    end)
  end

  defp payload_generation(_other), do: nil

  defp update_map(payload, key) do
    case Map.get(payload, key) do
      %{} = map -> map
      _non_map -> nil
    end
  end

  defp subscribe_agent(agent, task_id) do
    GenServer.call(agent, {:subscribe, task_id}, 5_000)
  catch
    :exit, _ -> :error
  end

  # `st`: %{floor: resume floor | nil, seen: highest generation already sent,
  # v11?: negotiated >= 1.1}. Every statusUpdate frame carries the task's
  # generation; client messages new since `seen` go out as messageUpdate
  # frames (v1.1 consumers only).
  defp follow_subscription(conn, task_id, last, idle, st) do
    receive do
      {:a2a_task_event, ^task_id, seq, _kind, _payload, _final?}
      when is_integer(seq) and seq <= last ->
        follow_subscription(conn, task_id, last, idle, st)

      {:a2a_task_event, ^task_id, seq, _kind, payload, final?} when is_integer(seq) ->
        {conn, st} = send_logged(conn, seq, payload, st)

        if final? or Map.get(st, :closed, false),
          do: conn,
          else: follow_subscription(conn, task_id, seq, 0, st)

      # Evicted by the events server (mailbox over cap): typed :slow_consumer.
      {:a2a_slow_consumer, ^task_id} ->
        conn

      {:a2a_task_event, ^task_id, %AshA2A.Protocol.Task{} = task} ->
        {conn, st} = send_delta(conn, AshA2A.Protocol.Task.Delta.events(st.prev, task), st)
        st = %{st | prev: task}

        if AshA2A.Protocol.Task.terminal?(task) or Map.get(st, :closed, false),
          do: conn,
          else: follow_subscription(conn, task_id, last, 0, st)
    after
      @subscribe_heartbeat_ms ->
        idle = idle + @subscribe_heartbeat_ms

        # The idle bound closes a stream nothing can come to any more; a task
        # that is still running keeps its subscriber (spec 3.1.6).
        idle =
          if idle >= @subscribe_max_idle_ms and Follow.running?(Map.get(st, :agent), task_id),
            do: 0,
            else: idle

        with true <- idle < @subscribe_max_idle_ms,
             {:ok, conn} <- chunk(conn, ": keepalive\n\n") do
          follow_subscription(conn, task_id, last, idle, st)
        else
          false -> conn
          {:error, _reason} -> conn
        end
    end
  end

  # -- POST /message:live ------------------------------------------------------
  #
  # A2A v1.1 SendLiveMessage over HTTP+JSON (spec 3.1.12), bound to the
  # transport-independent `AshA2A.Transport.Live` core (the same one the gRPC
  # bidi binding uses). The invoking call's response IS the downlink SSE: the
  # handler process is the session's downlink pid, the first request body is
  # fed with `Live.uplink/2`, and every `{:a2a_live, sid, event}` is written
  # as a `Live.encode/1` frame (messageUpdate only for A2A-Version >= 1.1).
  # The session id travels in the `a2a-live-session-id` response header.
  #
  # While a downlink is open, further short-lived POSTs to the same operation
  # are UPLINKS: they carry the session id (`a2a-live-session-id` header,
  # `live_session_id` query/body key) or name a task an open session of the
  # same principal is bound to. They go through `Live.uplink_call/4` and answer
  # 200 with the ack Task JSON ONLY -- events travel on the downlink. Request
  # level problems on the downlink (unknown payload, unknown task) are
  # StreamError frames, never a transport failure.

  defp handle_live(conn, opts) do
    with {:ok, card} <- agent_card(opts.agent),
         :ok <- require_streaming(card),
         {:ok, body, conn} <- read_json_body(conn, opts.max_body_bytes) do
      conn = Plug.Conn.fetch_query_params(conn)
      sid = live_sid(conn, body)
      request = Map.delete(body, "live_session_id")

      if live_uplink?(opts, conn, sid, request) do
        live_uplink(conn, opts, request, sid)
      else
        live_downlink(conn, opts, request)
      end
    else
      {:error, %Error{} = error} ->
        send_error(conn, status_for(error), error)

      {:error, kind} when kind in [:body_too_large, :parse_error, :unsupported_media_type] ->
        body_error(conn, kind)
    end
  end

  defp require_streaming(card) do
    if AshA2A.Transport.Live.capability?(card, :streaming),
      do: :ok,
      else: {:error, Error.unsupported_operation("message:live requires capabilities.streaming")}
  end

  defp live_sid(conn, body) do
    sid =
      List.first(get_req_header(conn, "a2a-live-session-id")) ||
        conn.query_params["live_session_id"] || body["live_session_id"]

    if is_binary(sid) and sid != "", do: sid
  end

  # An uplink names a session, or a task an open session of this principal is
  # bound to (same registry key `Live.uplink_call/4` routes by).
  defp live_uplink?(_opts, _conn, sid, _request) when is_binary(sid), do: true

  defp live_uplink?(opts, conn, nil, request) do
    with id when is_binary(id) <- body_task_id(request),
         registry = AshA2A.Transport.Live.registry(),
         pid when is_pid(pid) <- Process.whereis(registry),
         [_ | _] = entries <- Registry.lookup(registry, {:task, opts.agent, id}) do
      owner = scoped_caller(conn)
      Enum.any?(entries, fn {_pid, entry_owner} -> entry_owner == owner end)
    else
      nil -> false
      [] -> false
      port when is_port(port) -> false
    end
  end

  defp body_task_id(%{"sendMessage" => %{"message" => %{"taskId" => id}}})
       when is_binary(id) and id != "", do: id

  defp body_task_id(_), do: nil

  # Call context for the Live core: metadata layered like `call_opts/5`
  # (verified auth last, path tenant bound after dropping client tenants).
  defp live_ctx(conn, opts) do
    conn_metadata = AshA2A.Protocol.Plug.get_metadata(conn) || %{}

    metadata =
      opts.metadata
      |> Map.merge(conn_metadata)
      |> Map.drop(["a2a.auth", Runtime.owner_key()])

    metadata = if auth = auth(conn), do: Map.put(metadata, "a2a.auth", auth), else: metadata

    metadata =
      case tenant(conn) do
        nil -> metadata
        tenant -> metadata |> Map.drop(@tenant_keys) |> Map.put("ash_a2a.tenant", tenant)
      end

    %{metadata: metadata, principal: scoped_caller(conn)}
  end

  defp live_downlink(conn, opts, request) do
    case AshA2A.Transport.Live.open(opts.agent, live_ctx(conn, opts), self()) do
      {:ok, session} ->
        sid = AshA2A.Transport.Live.session_id(session)
        conn = conn |> put_resp_header("a2a-live-session-id", sid) |> start_sse()

        try do
          live_first_request(conn, session, request)
        after
          AshA2A.Transport.Live.close(session)
        end

      {:error, :unsupported_operation} ->
        send_error(
          conn,
          400,
          Error.unsupported_operation("message:live requires capabilities.streaming")
        )

      {:error, _unavailable} ->
        send_error(conn, 503, %Error{code: -32_000, message: "agent unavailable"})
    end
  end

  defp live_first_request(conn, session, request) do
    case AshA2A.Protocol.StreamRequest.decode(request) do
      {:error, reason} ->
        send_frame(conn, decode_stream_error(reason))

      {:ok, %{payload: payload}} ->
        case AshA2A.Transport.Live.uplink(session, request) do
          :ok ->
            live_loop(conn, v11?(conn), 0)

          {:error, :not_found} ->
            send_frame(conn, task_not_found_stream_error(Map.get(payload, :task_id)))

          {:error, _other} ->
            send_frame(conn, %AshA2A.Protocol.StreamError{
              code: "INTERNAL",
              message: "live session closed"
            })
        end
    end
  end

  # Writes downlink events until the session closes; keepalive comments while
  # idle, bounded by the same idle cap as `:subscribe`.
  defp live_loop(conn, v11?, idle) do
    receive do
      {:a2a_live, _sid, %AshA2A.Protocol.Event.MessageUpdate{}} when not v11? ->
        live_loop(conn, v11?, 0)

      {:a2a_live, _sid, event} ->
        case write_raw_frame(conn, AshA2A.Transport.Live.encode(event), nil) do
          {:ok, conn} -> live_loop(conn, v11?, 0)
          {:error, conn} -> conn
        end

      {:a2a_live_closed, _sid, _reason} ->
        conn
    after
      @subscribe_heartbeat_ms ->
        idle = idle + @subscribe_heartbeat_ms

        with true <- idle < @subscribe_max_idle_ms,
             {:ok, conn} <- chunk(conn, ": keepalive\n\n") do
          live_loop(conn, v11?, idle)
        else
          false -> conn
          {:error, _reason} -> conn
        end
    end
  end

  # Short-lived uplink call: the answer is the ack Task only.
  defp live_uplink(conn, opts, request, sid) do
    call_opts = if sid, do: [live_session_id: sid], else: []

    case AshA2A.Transport.Live.uplink_call(opts.agent, live_ctx(conn, opts), request, call_opts) do
      {:ack, %AshA2A.Protocol.Task{id: id} = task} ->
        if live_task_mismatch?(request, id) do
          send_error(
            conn,
            400,
            Error.invalid_params("message taskId does not match the live session's task")
          )
        else
          # The operation answers `StreamResponse` messages: the ack is the
          # current Task inside one, as on the downlink.
          send_json(conn, 200, %{"task" => AshA2A.Protocol.JSON.encode!(task)})
        end

      {:ack, %AshA2A.Protocol.Message{} = message} ->
        {:ok, encoded} = AshA2A.Protocol.JSON.encode(message)
        send_json(conn, 200, %{"message" => encoded})

      {:ack, _none} ->
        send_json(conn, 200, %{})

      {:error, :not_found} ->
        send_error(conn, 404, Error.task_not_found())

      {:error, :unknown_session} ->
        send_error(conn, 400, Error.invalid_params("unknown or expired live session"))

      {:error, :unsupported_operation} ->
        send_error(
          conn,
          400,
          Error.unsupported_operation("message:live requires capabilities.streaming")
        )

      {:error, :unavailable} ->
        send_error(conn, 503, %Error{code: -32_000, message: "agent unavailable"})

      {:error, %AshA2A.Protocol.StreamError{} = stream_error} ->
        error = stream_error_to_error(stream_error)
        send_error(conn, status_for(error), error)

      {:error, reason} ->
        error = error_for(reason)
        send_error(conn, status_for(error), error)
    end
  end

  # The session rejected a request naming a different task than the one it is
  # bound to (a StreamError went to the downlink); the uplink answers 400.
  defp live_task_mismatch?(request, ack_task_id) do
    case AshA2A.Protocol.StreamRequest.decode(request) do
      {:ok, %{kind: :send_message, payload: %{task_id: id}}} when is_binary(id) ->
        id != ack_task_id

      _ ->
        false
    end
  end

  # StreamError code -> REST error: INVALID_ARGUMENT/UNKNOWN_PAYLOAD -> 400,
  # ABORTED -> 409, UNAVAILABLE -> 503.
  defp stream_error_to_error(%AshA2A.Protocol.StreamError{code: code, message: message}) do
    case code do
      "ABORTED" -> Error.task_generation_mismatch()
      "UNAVAILABLE" -> %Error{code: -32_000, message: message || "unavailable"}
      "UNSUPPORTED_OPERATION" -> Error.unsupported_operation(message || "unsupported operation")
      "FAILED_PRECONDITION" -> Error.unsupported_operation(message || "unsupported operation")
      "UNIMPLEMENTED" -> Error.unsupported_operation(message || "unsupported operation")
      "NOT_FOUND" -> Error.task_not_found()
      "TASK_NOT_FOUND" -> Error.task_not_found()
      "INTERNAL" -> Error.internal_error(%{"code" => "internal_error"})
      _other -> Error.invalid_params(message || "invalid live request")
    end
  end

  defp decode_stream_error({:unknown_payload, keys}) do
    %AshA2A.Protocol.StreamError{
      code: "INVALID_ARGUMENT",
      message: "unrecognized StreamRequest payload: " <> Enum.map_join(keys, ", ", &to_string/1)
    }
  end

  defp decode_stream_error({:invalid, detail, reference_id}) do
    %AshA2A.Protocol.StreamError{
      code: "INVALID_ARGUMENT",
      message: detail,
      reference_id: reference_id
    }
  end

  defp decode_stream_error(_other),
    do: %AshA2A.Protocol.StreamError{code: "INVALID_ARGUMENT", message: "invalid StreamRequest"}

  defp task_not_found_stream_error(task_id),
    do: %AshA2A.Protocol.StreamError{
      code: "NOT_FOUND",
      task_id: task_id,
      message: "Task not found"
    }

  # -- POST /tasks/{id}:cancel -------------------------------------------------

  defp handle_cancel(conn, _opts, "") do
    error = Error.invalid_params("task id must be a non-empty string")
    send_error(conn, 400, error)
  end

  defp handle_cancel(conn, opts, task_id) do
    principal = scoped_caller(conn)

    with {:ok, _task} <- owned_task(opts.agent, principal, task_id),
         :ok <- cancel_agent(opts.agent, task_id),
         {:ok, task} <- owned_task(opts.agent, principal, task_id) do
      publish_task(opts, task)
      send_json(conn, 200, encode_task(task, nil))
    else
      {:error, :not_cancelable} ->
        error = Error.task_not_cancelable()
        send_error(conn, status_for(error), error)

      {:error, :not_found} ->
        send_error(conn, 404, Error.task_not_found())

      {:error, %Error{} = error} ->
        send_error(conn, status_for(error), error)

      {:error, reason} ->
        send_error(conn, status_for(error_for(reason)), error_for(reason))
    end
  end

  defp cancel_agent(agent, task_id) do
    GenServer.call(agent, {:cancel, task_id})
  catch
    :exit, reason -> {:error, agent_unavailable({:agent_exit, reason})}
  end

  # -- shared helpers ----------------------------------------------------------

  # Non-lifecycle agent exit (noproc / timeout / crash): typed -32000
  # UNAVAILABLE (HTTP 503), the `:agent_exit` / `:agent_unavailable` refusal
  # class (`AshA2A.Semantic.Refusal`). The exit reason is logged under a ref,
  # never put on the wire, and never swallowed into a 200 or a 404.
  defp agent_unavailable(reason) do
    %{ref: ref} = SafeError.internal(:agent_unavailable, reason)
    Error.server_busy("agent_unavailable ref=" <> ref, :unavailable)
  end

  defp owned_task(agent, principal, task_id) do
    GenServer.call(agent, {:ash_a2a_get_task, principal, task_id})
  catch
    :exit, reason -> {:error, agent_unavailable({:agent_exit, reason})}
  end

  defp encode_task(task, history_length, timeline_length \\ nil) do
    task
    |> Runtime.wire_task()
    |> AshA2A.Protocol.Task.strip_stream_metadata()
    |> AshA2A.Protocol.Task.truncate_history(history_length)
    |> AshA2A.Protocol.Task.truncate_timeline(timeline_length)
    |> AshA2A.Protocol.JSON.encode!()
  end

  defp auth(conn), do: conn.private |> Map.get(:a2a, %{}) |> Map.get(:auth)

  # Host-pinned put_metadata/init tenant wins; else the path tenant.
  defp tenant(conn) do
    a2a = Map.get(conn.private, :a2a, %{})
    Map.get(a2a, :meta_tenant) || Map.get(a2a, :tenant)
  end

  # Owner key narrowed by the path tenant (W12): `{key, tenant}` when tenanted.
  defp scoped_caller(conn), do: Principal.scope(caller(conn), tenant(conn))

  defp caller(conn) do
    case auth(conn) do
      %{identity: identity} -> Principal.key(identity)
      _ -> :anonymous
    end
  end

  # -- error mapping ------------------------------------------------------------

  # The HTTP status of every error code. The clauses are generated at compile
  # time from the one binding table, `AshA2A.Protocol.JSONRPC.Error.bindings/1`
  # (specification 5.4, the same at v1.0.1 and v1.1.0-rc), so this function
  # and the public `Error.http_status/1` cannot disagree. Each clause body is
  # a literal in the compiled module (the error-registry court reads them
  # there); a code the table does not know is 500.
  @spec status_for(Error.t()) :: non_neg_integer()
  for {code, {http, _grpc, _name}} <- Enum.sort(Error.bindings(:all)) do
    defp status_for(%Error{code: unquote(code)}), do: unquote(http)
  end

  defp status_for(%Error{code: _code}), do: 500

  # Raw-code variant for paths holding a bare integer code (send_rest_error):
  # one table, via status_for/1.
  defp status_code(code), do: status_for(%Error{code: code, message: ""})

  # The REST wrapper around the shared `Error.to_map/1` envelope, fed the
  # already-serialized wire map the `PushConfigRPC` handlers return.
  defp send_rest_error(conn, error_map) do
    status = status_code(error_map["code"])
    send_json(conn, status, aip193_body(status, error_map))
  end

  # Typed refusals of the underlying runtime, mapped to the same Error
  # payloads `AshA2A.Transport.Plug.wire_error/1` produces (read-only reuse),
  # paired with the HTTP status the spec assigns each class.
  defp error_for(:not_found), do: Error.task_not_found()
  defp error_for(:not_continuable), do: Error.unsupported_operation("task is terminal")
  defp error_for(:context_mismatch), do: Error.invalid_params("contextId does not match task")
  defp error_for(:generation_mismatch), do: Error.task_generation_mismatch()

  defp error_for({:unsupported_operation, :user_artifacts}),
    do: Error.unsupported_operation("userArtifacts capability is not declared")

  defp error_for({:content_type_not_supported, _data} = refusal),
    do: AshA2A.Protocol.InputModeValidator.to_error(refusal)

  defp error_for({:invalid_agent_response, _detail} = refusal),
    do: AshA2A.Transport.Plug.reason_error(refusal)

  defp error_for(%{code: code}) when code in [:server_busy, :rate_limited] do
    # -32000 is the JSON-RPC server-error code (not one of the Error module's
    # A2A-specific constructors), pinned by transport court tests; error.ex is
    # another lane's file, hence the one literal here.
    %Error{code: -32_000, message: "Server busy", data: %{"reason" => Atom.to_string(code)}}
  end

  defp error_for(%{code: _} = reason) do
    data =
      reason
      |> SafeError.redact()
      |> Map.take([:code, :ref])
      |> Map.new(fn {k, v} -> {Atom.to_string(k), to_string(v)} end)

    Error.internal_error(data)
  end

  defp error_for(reason) do
    %{ref: ref} = SafeError.internal(:internal_error, reason)
    Error.internal_error(%{"code" => "internal_error", "ref" => ref})
  end

  # §3.3.2/§11.6 error body: the AIP-193 envelope `{"error": {...}}` with
  # `error.code` pinned to the HTTP status (TCK HTTP_JSON-ERR-001 pins
  # `error.code == HTTP status`), the canonical gRPC status name, the shared
  # `Error.to_map/1` message, and `Error.to_map/1`'s `google.rpc.ErrorInfo`
  # `data` list as `details` (TCK HTTP_JSON-ERR-002). `Error.to_map/1` is
  # consumed read-only: the A2A code still travels inside the ErrorInfo, the
  # JSON-RPC `"data"` key is renamed `"details"`.
  # The provider's failure detail is logged server-side; the 400 body carries
  # only a fixed message so internal terms never cross the wire.
  defp log_provider_failure(detail) do
    require Logger
    Logger.error("A2A extended card provider failed: #{inspect(detail)}")
    "extended card provider failed"
  end

  defp send_error(conn, status, %Error{} = error) do
    send_json(conn, status, aip193_body(status, Error.to_map(error)))
  end

  defp aip193_body(status, error_map) do
    error_object =
      %{
        "code" => status,
        "status" => Error.status_name_for_code(error_map["code"]) || grpc_status_name(status),
        "message" => Map.get(error_map, "message")
      }
      |> put_details(Map.get(error_map, "data"))

    %{"error" => error_object}
  end

  defp put_details(map, nil), do: map
  defp put_details(map, details), do: Map.put(map, "details", details)

  # Canonical gRPC status names for the statuses this binding answers
  # (AIP-193 §representation: `status` is the gRPC code string).
  defp grpc_status_name(400), do: "INVALID_ARGUMENT"
  defp grpc_status_name(401), do: "UNAUTHENTICATED"
  defp grpc_status_name(403), do: "PERMISSION_DENIED"
  defp grpc_status_name(404), do: "NOT_FOUND"
  defp grpc_status_name(405), do: "UNIMPLEMENTED"
  defp grpc_status_name(409), do: "ABORTED"
  defp grpc_status_name(413), do: "INVALID_ARGUMENT"
  defp grpc_status_name(415), do: "INVALID_ARGUMENT"
  defp grpc_status_name(422), do: "INVALID_ARGUMENT"
  defp grpc_status_name(429), do: "RESOURCE_EXHAUSTED"
  defp grpc_status_name(500), do: "INTERNAL"
  defp grpc_status_name(502), do: "INTERNAL"
  defp grpc_status_name(503), do: "UNAVAILABLE"
  defp grpc_status_name(_other), do: "UNKNOWN"

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type(Map.get(conn.private, :a2a_http_json_ct, @json_ct))
    |> send_resp(status, Jason.encode!(AshA2A.Protocol.DowngradeWire.body(conn, body)))
  end

  # AIP-193 JSON envelopes (not text/plain) so a client parsing every error
  # body as JSON never chokes on a routing miss.
  defp method_not_allowed(conn, allow) do
    conn
    |> put_resp_header("allow", allow)
    |> send_json(405, aip193_body(405, %{"message" => "Method Not Allowed"}))
  end

  defp not_found(conn),
    do: send_json(conn, 404, aip193_body(404, %{"message" => "Not Found"}))

  # Body read failures: an over-cap body is 413 (Payload Too Large), not 400.
  defp body_error(conn, :body_too_large),
    do: send_error(conn, 413, Error.invalid_request("Body too large"))

  defp body_error(conn, :parse_error), do: send_error(conn, 400, Error.parse_error())

  defp body_error(conn, :unsupported_media_type),
    do: send_error(conn, 415, Error.invalid_request("Unsupported media type"))

  # A declared request media type must be JSON (`application/json`,
  # `application/a2a+json`, any `+json`); an absent header stays accepted
  # (TCK/curl clients). Checked before the body is read.
  defp json_request_media?(conn) do
    case get_req_header(conn, "content-type") do
      [] ->
        true

      # Duplicate content-type headers are ambiguous: refused (415).
      [_, _ | _] ->
        false

      [raw] ->
        case Plug.Conn.Utils.media_type(raw) do
          {:ok, "application", "json", _} -> true
          {:ok, "application", subtype, _} -> String.ends_with?(subtype, "+json")
          _ -> false
        end
    end
  end

  defp read_json_body(%{body_params: %Plug.Conn.Unfetched{}} = conn, max) do
    if json_request_media?(conn),
      do: do_read_json_body(conn, max),
      else: {:error, :unsupported_media_type}
  end

  defp read_json_body(%{body_params: %{} = params} = conn, _max), do: {:ok, params, conn}

  defp do_read_json_body(conn, max) do
    case read_body(conn, length: max) do
      {:ok, body, conn} ->
        case AshA2A.Protocol.JSONGuard.decode(body) do
          {:ok, decoded} when is_map(decoded) -> {:ok, decoded, conn}
          _ -> {:error, :parse_error}
        end

      {:more, _partial, _conn} ->
        {:error, :body_too_large}

      {:error, _reason} ->
        {:error, :parse_error}
    end
  end
end
