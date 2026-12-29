if Code.ensure_loaded?(Plug) do
  defmodule AshA2A.Protocol.Plug do
    @moduledoc """
    Plug for serving A2A agents over HTTP.

    Handles agent card discovery (GET), JSON-RPC dispatch (POST), and SSE
    streaming. Works standalone with Bandit or mounted inside Phoenix via
    `forward`.

    ## Usage

        # In a Phoenix router:
        forward "/a2a", AshA2A.Protocol.Plug, agent: MyAgent, base_url: "http://localhost:4000/a2a"

        # Standalone with Bandit:
        Bandit.start_link(plug: {AshA2A.Protocol.Plug, agent: MyAgent, base_url: "http://localhost:4000"})

    ## Options

    - `:agent` — GenServer name or pid of the agent (required)
    - `:base_url` — the public URL of the agent endpoint. Required unless
      always provided at runtime via `put_base_url/2`. When `nil`, agent
      card requests raise `ArgumentError`.
    - `:agent_card_path` — path segments for the agent card endpoint
      (default: `[".well-known", "agent-card.json"]`). Set to `false` to
      disable built-in agent card serving — useful when you want to serve
      the card from a custom route using `AshA2A.Protocol.get_agent_card/2`.
    - `:json_rpc_path` — path segments for the JSON-RPC endpoint
      (default: `[]`)
    - `:agent_card_opts` — keyword options forwarded to
      `AshA2A.Protocol.JSON.encode_agent_card/2`
    - `:last_modified` — `DateTime` served as the agent card's
      `Last-Modified` header (default: `DateTime.utc_now()` at `init/1`).
      Under Phoenix's `plug` macro `init/1` runs at compile time, so the
      default is the build time — which is accurate, since the card is
      itself a compile-time literal. Called directly, it is boot time.
      The card also carries a `sha256` `ETag` and
      `Cache-Control: public, max-age=300`.
    - `:metadata` — static metadata merged into every JSON-RPC call
      (default: `%{}`). Useful for deployment-level metadata like
      `%{"env" => "prod"}`. Overridden per-request by `put_metadata/2`.
    - `:resubscribe_timeout` — how long a `tasks/resubscribe` stream waits
      without an event before closing, in ms (default: `60_000`). A task that
      never reaches a terminal state would otherwise hold its connection
      process open indefinitely.
    - `:authorize_task` — optional authorization callback for task-scoped
      operations. Called as `(operation, task, context)` before returning,
      canceling, or listing tasks, when continuing an existing task via
      `message/send` or `message/stream`, and before any push notification
      config operation. `operation` is one of `:get`, `:cancel`, `:list`,
      `:send`, `:message_stream`, `:resubscribe`, `:push_set`, `:push_get`,
      `:push_list`, or `:push_delete` — the push
      operations are distinct so an authorizer can grant read access to a
      task without also granting the ability to rewrite its webhooks.
      Denied requests return `TaskNotFoundError` so task IDs are not leaked.
      Also accepts `:allow_all` (explicit opt-in to unauthenticated tasks) and
      `:deny` (refuse every task-scoped operation). When omitted, the
      `:default_authorize_task` application env value is used (default
      `:deny`; `:allow_all` is explicit opt-in only).
    - `:allow_anonymous` — boolean; explicit opt-in to unauthenticated
      JSON-RPC callers. Default (nil) falls back to
      `config :ash_a2a, :allow_anonymous` (default `false`), so the JSON-RPC
      route fails closed with 401 unless an upstream auth plug bound an
      identity (`AshA2A.Protocol.Plug.Auth`) or this is `true`.
    - `:max_body_bytes` — cap for a raw (unparsed) JSON-RPC request body read
      (default `1_000_000`); oversize bodies return a parse error.
    - `:extensions` — list of `AshA2A.Protocol.Extension` modules (or `{module, opts}`
      tuples) declaring protocol extensions this server supports. Required
      extensions are validated against the client's `A2A-Extensions`
      request header; missing required extensions return
      `ExtensionSupportRequiredError` (-32008). The server sets the
      `A2A-Extensions` response header to the URIs that were activated.
      Declarations are merged into `capabilities.extensions` on the
      served agent card.
    - `:transport` — optional `AshA2A.A2ATransport` instance name. When set
      **and running**, `message/stream` and `tasks/resubscribe` are served
      through the transport's per-task, sequence-numbered event log
      (`AshA2A.A2ATransport.TaskEvents`): multi-subscriber fan-out,
      `Last-Event-ID` replay, and a supervised pump so a client disconnect
      never truncates the task. When unset or not running, the legacy
      connection-consumed streaming path is used. Default `nil`.
    - `:versions` — list of supported A2A protocol versions as
      `Major.Minor` strings (default: `AshA2A.Protocol.Version.supported_default/0`,
      currently `["0.3", "1.0", "1.1"]`). The client's `A2A-Version` header is
      normalized to `Major.Minor` and validated against this list;
      unsupported versions return `VersionNotSupportedError` (-32009).
      Missing/empty headers are treated as `"0.3"` (spec §3.6.2). The
      negotiated version is echoed in the `A2A-Version` response header.
      The version is also read from the `A2A-Version` query parameter when the
      header is absent (spec §3.6.1). The negotiated version is recorded at
      `conn.private[:a2a][:version]` (`AshA2A.Protocol.Version.get_negotiated/1`)
      and in the JSON-RPC handler context as `:a2a_version`, so code can gate
      behaviour with `AshA2A.Protocol.Version.at_least?(version, "1.1")`.
      `"0.3"` and `"1.0"` are accepted-not-advertised: the card's
      `supportedInterfaces` carry protocolVersion `"1.0"` by default (a mount may opt in to `"1.1"`).
    - `:sign_with` — `[key: key, alg: :ES256 | :RS256 | :HS256, kid: kid]`
      forwarded to `AshA2A.Protocol.CardSigner.sign/2`. The served card gets a
      detached JWS entry in `signatures`; the signed body is memoised so the
      bytes and `ETag` are stable across requests.
      `[jwk: private_jwk, kid: kid]` instead signs with the standard A2A v1.1
      `AgentCardSignature` scheme (`AshA2A.Protocol.AgentCardSignature`,
      ES256 or EdDSA) over the exact served document.

    The agent card route honors conditional requests: `If-None-Match` (weak
    comparison, value lists, `*`) and `If-Modified-Since` answer `304 Not
    Modified` carrying the same `ETag`/`Last-Modified`/`Cache-Control`.

    ## Per-Request Overrides

    Use `put_base_url/2` and `put_metadata/2` in an upstream plug or
    Phoenix pipeline to set per-request values. These are stored in
    `conn.private[:a2a]` following the Ash/Absinthe convention.

        plug :set_tenant_a2a

        defp set_tenant_a2a(conn, _opts) do
          conn
          |> AshA2A.Protocol.Plug.put_base_url("https://\#{conn.host}/a2a")
          |> AshA2A.Protocol.Plug.put_metadata(%{"tenant_id" => conn.assigns.tenant_id})
        end

    ## Metadata Merge Order

    Metadata is merged in three layers (later wins):

    1. `:metadata` from `init/1` (static defaults)
    2. `put_metadata/2` on conn (per-request)
    3. `"metadata"` from JSON-RPC params (per-call from client)
    """

    @behaviour Plug
    @behaviour AshA2A.Protocol.JSONRPC

    import Plug.Conn

    require Logger

    alias AshA2A.Protocol.JSONRPC.{Error, Response}

    @env Mix.env()

    # -- Public helpers for per-request overrides ------------------------------

    @doc """
    Stores a per-request base URL in `conn.private[:a2a]`.

    Use this in an upstream plug or Phoenix pipeline to override the
    `base_url` configured at init time.
    """
    @spec put_base_url(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
    def put_base_url(conn, url) when is_binary(url) do
      a2a = Map.get(conn.private, :a2a, %{})
      put_private(conn, :a2a, Map.put(a2a, :base_url, url))
    end

    @doc """
    Returns the per-request base URL, or `nil` if not set.
    """
    @spec get_base_url(Plug.Conn.t()) :: String.t() | nil
    def get_base_url(conn) do
      conn.private |> Map.get(:a2a, %{}) |> Map.get(:base_url)
    end

    @doc """
    Stores per-request metadata in `conn.private[:a2a]`.

    This metadata is merged between the init-time `:metadata` and the
    per-call JSON-RPC `"metadata"` field.
    """
    @spec put_metadata(Plug.Conn.t(), map()) :: Plug.Conn.t()
    def put_metadata(conn, metadata) when is_map(metadata) do
      a2a = Map.get(conn.private, :a2a, %{})
      put_private(conn, :a2a, Map.put(a2a, :metadata, metadata))
    end

    @doc """
    Returns the per-request metadata, or `nil` if not set.
    """
    @spec get_metadata(Plug.Conn.t()) :: map() | nil
    def get_metadata(conn) do
      conn.private |> Map.get(:a2a, %{}) |> Map.get(:metadata)
    end

    # -- Plug callbacks --------------------------------------------------------

    @impl Plug
    @spec init(keyword()) :: map()
    def init(opts) do
      %{
        agent: Keyword.fetch!(opts, :agent),
        base_url: Keyword.get(opts, :base_url),
        agent_card_path: Keyword.get(opts, :agent_card_path, [".well-known", "agent-card.json"]),
        json_rpc_path: Keyword.get(opts, :json_rpc_path, []),
        jwks_path: Keyword.get(opts, :jwks_path, [".well-known", "jwks.json"]),
        jwks_keys: Keyword.get(opts, :jwks_keys),
        agent_card_opts: Keyword.get(opts, :agent_card_opts, []),
        last_modified: Keyword.get(opts, :last_modified, DateTime.utc_now()),
        metadata: Keyword.get(opts, :metadata, %{}),
        authorize_task: resolve_authorize(Keyword.get(opts, :authorize_task)),
        extensions: AshA2A.Protocol.Extension.compile(Keyword.get(opts, :extensions, [])),
        versions: Keyword.get(opts, :versions, AshA2A.Protocol.Version.supported_default()),
        resubscribe_timeout: Keyword.get(opts, :resubscribe_timeout, 60_000),
        transport: Keyword.get(opts, :transport, nil),
        sign_with: Keyword.get(opts, :sign_with),
        capability_overrides: Keyword.get(opts, :capability_overrides, %{}),
        max_body_bytes: Keyword.get(opts, :max_body_bytes, 1_000_000),
        allow_anonymous: Keyword.get(opts, :allow_anonymous)
      }
    end

    @doc false
    # nil -> app-env default (`:default_authorize_task`, `:deny` unless set).
    # `:allow_all` is an explicit opt-in only (option or app env); an implicit
    # `:allow_all` via app env warns once per init.
    @spec resolve_authorize(term()) :: term()
    def resolve_authorize(nil) do
      case Application.get_env(:ash_a2a, :default_authorize_task, :deny) do
        :allow_all ->
          if allow_all_forbidden?() do
            raise ArgumentError,
                  "AshA2A.Protocol.Plug: :default_authorize_task :allow_all is forbidden in production/release/strict mode"
          end

          Logger.warning(
            "AshA2A.Protocol.Plug: :default_authorize_task is :allow_all; tasks are " <>
              "unauthenticated. Prefer authorize_task: :allow_all per plug."
          )

          :allow_all

        other ->
          other
      end
    end

    def resolve_authorize(:allow_all) do
      if allow_all_forbidden?() do
        raise ArgumentError,
              "AshA2A.Protocol.Plug: authorize_task: :allow_all is forbidden in production/release/strict mode"
      end

      :allow_all
    end

    def resolve_authorize(value), do: value

    defp allow_all_forbidden? do
      @env == :prod or System.get_env("RELEASE_NAME") != nil or
        AshA2A.Authority.SecurityPreflight.strict?()
    end

    @impl Plug
    @spec call(Plug.Conn.t(), map()) :: Plug.Conn.t()
    def call(%{method: "GET", path_info: path} = conn, %{agent_card_path: path} = opts) do
      resolved = resolve_opts(conn, opts)
      serve_agent_card(conn, resolved)
    end

    def call(%{method: "POST", path_info: path} = conn, %{json_rpc_path: path} = opts) do
      if Map.get(opts, :authorize_task) == :allow_all and allow_all_forbidden?() do
        raise ArgumentError,
              "AshA2A.Protocol.Plug: authorize_task: :allow_all is forbidden in production/release/strict mode"
      end

      conn = require_caller(conn, opts)

      cond do
        conn.halted ->
          conn

        not json_content_type?(conn) ->
          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(415, "Unsupported Media Type")
          |> halt()

        true ->
          resolved = resolve_opts(conn, opts)
          handle_json_rpc(conn, resolved)
      end
    end

    def call(
          %{method: "GET", path_info: path} = conn,
          %{jwks_path: path, jwks_keys: jwks_keys} = opts
        )
        when is_list(jwks_keys) and jwks_keys != [] do
      serve_jwks(conn, opts)
    end

    def call(%{path_info: path} = conn, %{agent_card_path: path}) do
      conn
      |> put_resp_header("allow", "GET")
      |> send_resp(405, "Method Not Allowed")
      |> halt()
    end

    def call(conn, _opts) do
      conn |> send_resp(404, "Not Found") |> halt()
    end

    # Fail-closed caller gate, mirroring AshA2A.Transport.Plug. A wrapper that
    # already ran `Principal.require_caller/2` (AshA2A.A2ATransport.Plug) marks
    # the conn with `conn.private[:a2a][:caller_checked]` so the gate is not
    # applied twice with divergent options.
    defp require_caller(conn, opts) do
      if conn.private |> Map.get(:a2a, %{}) |> Map.get(:caller_checked) == true do
        conn
      else
        AshA2A.Transport.Principal.require_caller(conn, opts)
      end
    end

    # Absent content-type is tolerated (raw bodies from bare clients); a present
    # non-JSON type is refused. Accepts `application/json` and `+json` suffixes.
    defp json_content_type?(conn) do
      case get_req_header(conn, "content-type") do
        [] ->
          true

        [value | _] ->
          type =
            value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

          type in ["application/json", "application/json-rpc", "application/jsonrequest"] or
            String.ends_with?(type, "+json")
      end
    end

    # -- JWKS publication ------------------------------------------------------

    # Serves the public keys backing card signatures as a JWKS document
    # (RFC 7517). Verifiers resolve the `kid` from a signature's PROTECTED
    # header against this document; key rotation publishes the old and new
    # generations side by side during the rotation window. Unconfigured
    # (`:jwks_keys` not set) the path 404s — a JWKS endpoint that silently
    # serves an empty key set would be a vacuous admission surface.
    defp serve_jwks(conn, opts) do
      json = AshA2A.Protocol.CardSigning.jwks(opts.jwks_keys) |> Jason.encode!()

      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "public, max-age=300")
      |> send_resp(200, json)
      |> halt()
    end

    # -- Option resolution -----------------------------------------------------

    defp resolve_opts(conn, opts) do
      overrides = Map.get(conn.private, :a2a, %{})

      base_url = Map.get(overrides, :base_url, opts.base_url)
      conn_metadata = Map.get(overrides, :metadata)

      metadata =
        if conn_metadata,
          do: Map.merge(opts.metadata, conn_metadata),
          else: opts.metadata

      auth = Map.get(overrides, :auth)
      metadata = if auth, do: Map.put(metadata, "a2a.auth", auth), else: metadata

      %{opts | base_url: base_url, metadata: metadata}
    end

    # -- Agent card ------------------------------------------------------------

    defp serve_agent_card(_conn, %{base_url: nil}) do
      raise ArgumentError,
            "AshA2A.Protocol.Plug requires a base_url for agent card requests. " <>
              "Set it via init option :base_url or AshA2A.Protocol.Plug.put_base_url/2."
    end

    defp serve_agent_card(conn, opts) do
      case fetch_agent_card(opts.agent) do
        {:ok, card} ->
          serve_agent_card(conn, opts, card)

        {:error, %Error{} = error} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(503, Jason.encode!(Response.error(nil, error)))
          |> halt()
      end
    end

    # Agent exit (noproc / timeout / crash): typed -32000 UNAVAILABLE, HTTP 503,
    # same shape as `AshA2A.Transport.Plug`'s agent card.
    defp fetch_agent_card(agent) do
      {:ok, GenServer.call(agent, :get_agent_card)}
    catch
      :exit, reason -> {:error, agent_unavailable_error({:agent_exit, reason})}
    end

    defp serve_agent_card(conn, opts, card) do
      agent_card_opts =
        card
        |> merge_extension_declarations(opts.agent_card_opts, opts.extensions)
        |> apply_capability_overrides(card, Map.get(opts, :capability_overrides, %{}))

      json =
        AshA2A.Protocol.JSON.encode_agent_card(
          card,
          [url: opts.base_url] ++ agent_card_opts
        )

      # Hash the body actually sent: `base_url` can be overridden per request via
      # put_base_url/2, so the encoded card is not constant across requests.
      # With `:sign_with` the SIGNED body is served (memoised, so the bytes and
      # the ETag are stable across requests).
      body = AshA2A.Protocol.Plug.CardServe.signed_body(json, Map.get(opts, :sign_with))

      # Conditional GET (If-None-Match / If-Modified-Since -> 304 with the same
      # cache headers); Last-Modified is the plug's init-time (boot/build) time,
      # never the request time.
      AshA2A.Protocol.Plug.CardServe.respond(
        conn,
        body,
        etag(body),
        http_date(opts.last_modified),
        "public, max-age=300"
      )
    end

    # Transport-level capability facts (push enabled, extended-card provider
    # configured) layered OVER the card's own capabilities instead of replacing
    # them: `encode_agent_card/2` treats a `:capabilities` option as the whole
    # map, so a bare partial override would drop `streaming` etc.
    defp apply_capability_overrides(agent_card_opts, _card, overrides)
         when overrides == %{} or is_nil(overrides),
         do: agent_card_opts

    defp apply_capability_overrides(agent_card_opts, card, overrides) do
      base =
        case Keyword.fetch(agent_card_opts, :capabilities) do
          {:ok, caps} -> caps
          :error -> Map.get(card, :capabilities, %{})
        end

      Keyword.put(agent_card_opts, :capabilities, Map.merge(base, overrides))
    end

    defp etag(body) do
      digest = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
      ~s("#{digest}")
    end

    # RFC 7231 IMF-fixdate. Neither Plug nor Bandit exposes a public formatter.
    # Round-tripping through Unix time normalizes any zone to UTC without
    # needing a timezone database.
    defp http_date(%DateTime{} = dt) do
      dt
      |> DateTime.to_unix()
      |> DateTime.from_unix!()
      |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
    end

    defp merge_extension_declarations(_card, agent_card_opts, []), do: agent_card_opts

    # Seeds from the card's own capabilities when the opts carry none (a bare
    # `%{}` seed silently dropped the capability index's default capabilities —
    # streaming/push/extendedAgentCard — whenever `:extensions` was set).
    # `existing` is normalized through List.wrap/1 so a single struct (or nil)
    # can never reach MapSet.new/2, which would Enumerable-crash.
    defp merge_extension_declarations(card, agent_card_opts, compiled) do
      caps =
        case Keyword.fetch(agent_card_opts, :capabilities) do
          {:ok, caps} -> caps
          :error -> Map.get(card, :capabilities, %{})
        end

      existing = caps |> Map.get(:extensions, []) |> List.wrap()
      existing_uris = MapSet.new(existing, & &1.uri)

      new =
        compiled
        |> AshA2A.Protocol.Extension.declarations()
        |> Enum.reject(&MapSet.member?(existing_uris, &1.uri))

      caps = Map.put(caps, :extensions, existing ++ new)
      Keyword.put(agent_card_opts, :capabilities, caps)
    end

    # Reads the raw agent_card_opts rather than the extension-merged form: only
    # `:extensions` is injected there, and that is a card concern, not a gate.
    defp streaming_declared?(opts) do
      opts.agent_card_opts
      |> Keyword.get(:capabilities, %{})
      |> Map.get(:streaming, false)
    end

    # Transport-backed streaming is used only when a transport instance is
    # both configured and actually running — a stale option value (e.g. a
    # transport that was stopped) falls back to the legacy path rather than
    # erroring.
    defp transport_streaming?(opts) do
      opts.transport && AshA2A.A2ATransport.running?(opts.transport)
    end

    # After-response event-log publishing for non-streaming task replies
    # (message/send, tasks/cancel): mirrors AshA2A.A2ATransport.Plug's
    # publish_result so a LIVE subscriber of a task created/updated through
    # the bare Protocol.Plug still observes the transition (STREAM-SUB-002).
    # The inner plug under AshA2A.A2ATransport.Plug runs without a :transport
    # option, so the two never double-publish.
    defp publish_result(conn, opts) do
      if conn.status == 200 do
        case Jason.decode(IO.iodata_to_binary(conn.resp_body || "")) do
          {:ok, payload} ->
            case extract_result_task(payload) do
              %{"id" => task_id, "status" => %{"state" => state}} = task when is_binary(state) ->
                final? = closed_wire_state?(state)

                AshA2A.A2ATransport.TaskEvents.publish(
                  opts.transport,
                  task_id,
                  "task",
                  %{"task" => AshA2A.A2ATransport.Ownership.strip_wire(task)},
                  final?
                )

              _ ->
                :ok
            end

          {:error, _reason} ->
            :ok
        end
      end

      conn
    end

    defp extract_result_task(%{
           "result" => %{"task" => %{"id" => _, "status" => %{"state" => _}} = task}
         }),
         do: task

    defp extract_result_task(%{"result" => %{"id" => _, "status" => %{"state" => _}} = task}),
      do: task

    defp extract_result_task(_), do: nil

    defp closed_wire_state?(state) when is_binary(state) do
      state
      |> String.downcase()
      |> String.replace_prefix("task_state_", "")
      |> then(
        &(&1 in ~w(completed canceled cancelled failed rejected input-required input_required auth-required auth_required))
      )
    end

    # A client may register a webhook on the initial send rather than through
    # the CRUD methods, which is how the spec's delivery flow reads and how the
    # compliance suite drives it. The task does not exist until the call
    # returns, so the config can only be attached to it afterwards.
    defp register_inline_push_config(agent, %AshA2A.Protocol.Task{} = task, params, plug_opts) do
      if push_notifications_declared?(plug_opts) == true do
        case Map.get(params, "configuration") do
          %{"taskPushNotificationConfig" => raw} when is_map(raw) ->
            case AshA2A.Protocol.JSON.decode(raw, :push_notification_config) do
              {:ok, config} ->
                # The task is in hand, so this authorizes the same `:push_set`
                # operation the CRUD method does rather than skipping the hook.
                case authorize_task(:push_set, task, params, plug_opts) do
                  {:ok, _task} ->
                    config = %{
                      config
                      | task_id: task.id,
                        id: config.id || AshA2A.Protocol.ID.generate("pcfg")
                    }

                    case agent_call(agent, {:set_push_config, config}) do
                      {:ok, _stored} ->
                        # Every state change this task had happened while the webhook was
                        # still unregistered — a task that finishes in one turn would
                        # otherwise never see a delivery, though the spec requires at least
                        # one per configured webhook.
                        GenServer.cast(agent, {:deliver_push, task.id})

                      {:error, %Error{}} = unavailable ->
                        {:agent_unavailable, unavailable}

                      {:error, reason} ->
                        {:agent_unavailable, {:error, internal_error(reason)}}
                    end

                  {:error, %Error{}} = error ->
                    error
                end

              {:error, _reason} ->
                {:error, Error.invalid_params("\"pushNotificationConfig\" is invalid")}
            end

          nil ->
            :ok

          %{} ->
            :ok

          _non_map ->
            :ok
        end
      else
        :ok
      end
    end

    defp register_inline_push_config(_agent, _result, _params, _plug_opts), do: :ok

    defp push_notifications_declared?(opts) do
      opts.agent_card_opts
      |> Keyword.get(:capabilities, %{})
      |> Map.get(:push_notifications, false)
    end

    # -- JSON-RPC dispatch -----------------------------------------------------

    defp handle_json_rpc(conn, opts) do
      # Header, else the `A2A-Version` query parameter (spec §3.6.1), else "0.3".
      version = AshA2A.Protocol.Version.from_conn(conn)
      requested = AshA2A.Protocol.Extension.parse_header(get_req_header(conn, "a2a-extensions"))

      with :ok <- AshA2A.Protocol.Version.validate(version, opts.versions),
           :ok <- AshA2A.Protocol.Extension.validate_required(opts.extensions, requested),
           {:ok, activations, activated_uris} <-
             AshA2A.Protocol.Extension.activate(opts.extensions, requested, %{conn: conn}) do
        conn =
          conn
          |> put_resp_header("a2a-version", version)
          |> AshA2A.Protocol.Version.put_negotiated(version)
          |> put_extensions_response_header(activated_uris)

        dispatch_json_rpc(conn, opts, activations)
      else
        {:error, rejected} when is_binary(rejected) ->
          conn
          |> put_resp_header("a2a-version", AshA2A.Protocol.Version.safe_echo(rejected))
          |> send_json(Response.error(nil, Error.version_not_supported(rejected)))

        {:error, missing} when is_list(missing) ->
          send_json(
            conn,
            Response.error(
              nil,
              Error.extension_support_required(
                "Client missing required extensions: " <> Enum.join(missing, ", ")
              )
            )
          )

        {:error, %Error{} = err} ->
          send_json(conn, Response.error(nil, err))
      end
    end

    defp dispatch_json_rpc(conn, opts, activations) do
      case read_json_body(conn, opts) do
        {:ok, decoded, conn} ->
          context = %{
            agent: opts.agent,
            opts: opts,
            extensions: activations,
            a2a_version: AshA2A.Protocol.Version.get_negotiated(conn)
          }

          case AshA2A.Protocol.JSONRPC.handle(decoded, __MODULE__, context) do
            {:reply, response} ->
              conn =
                if transport_streaming?(opts),
                  do: register_before_send(conn, &publish_result(&1, opts)),
                  else: conn

              send_json(conn, response)

            {:stream, "message/stream", params, id} ->
              with true <- streaming_declared?(opts),
                   {:ok, message, params, activations} <-
                     guarded_callback(:extension_request, fn ->
                       AshA2A.Protocol.Extension.run_request(
                         activations,
                         params["message"],
                         params
                       )
                     end),
                   task_id = non_empty_id(params["id"]) || (message && message.task_id),
                   :ok <-
                     authorize_continued_task(
                       opts.agent,
                       task_id,
                       :message_stream,
                       params,
                       opts
                     ),
                   :ok <-
                     authorize_reference_tasks(
                       opts.agent,
                       message,
                       :message_stream,
                       params,
                       opts
                     ) do
                call_opts =
                  params
                  |> build_call_opts(opts)
                  |> maybe_put_fallback(:task_id, message && message.task_id)
                  |> maybe_put_fallback(:context_id, message && message.context_id)
                  |> Keyword.put(
                    :extensions,
                    AshA2A.Protocol.Extension.to_context_map(activations)
                  )

                if transport_streaming?(opts) do
                  AshA2A.A2ATransport.SSE.stream_message(
                    conn,
                    opts.transport,
                    opts.agent,
                    message,
                    id,
                    call_opts,
                    []
                  )
                else
                  AshA2A.Protocol.Plug.SSE.stream_message(
                    conn,
                    opts.agent,
                    message,
                    id,
                    call_opts
                  )
                end
              else
                false -> send_json(conn, Response.error(id, Error.unsupported_operation()))
                {:error, %Error{} = error} -> send_json(conn, Response.error(id, error))
                {:error, reason} -> send_json(conn, Response.error(id, internal_error(reason)))
              end

            {:stream, "tasks/resubscribe", params, id} ->
              # Ordered so each rejection carries the code the spec asks for:
              # an undeclared capability and a terminal task are both
              # unsupported operations, but an unknown task is not found.
              with true <- streaming_declared?(opts),
                   {:ok, task} <-
                     authorized_task(opts.agent, params["id"], :resubscribe, params, opts) do
                if transport_streaming?(opts) do
                  AshA2A.A2ATransport.SSE.resubscribe(
                    conn,
                    opts.transport,
                    opts.agent,
                    Map.merge(
                      %{"id" => task.id},
                      Map.take(params, ["lastSeenGeneration"])
                    ),
                    id,
                    []
                  )
                else
                  AshA2A.Protocol.Plug.SSE.subscribe_task(
                    conn,
                    opts.agent,
                    task.id,
                    id,
                    opts.resubscribe_timeout,
                    params: params,
                    transport: opts.transport
                  )
                end
              else
                false -> send_json(conn, Response.error(id, Error.unsupported_operation()))
                {:error, error} -> send_json(conn, Response.error(id, error))
              end
          end

        {:error, :parse_error} ->
          send_json(conn, Response.error(nil, Error.parse_error()))

        {:error, :body_too_large} ->
          send_json(conn, Response.error(nil, Error.parse_error("Body too large")))

        {:error, reason} ->
          send_json(conn, Response.error(nil, internal_error(reason)))
      end
    end

    defp put_extensions_response_header(conn, []), do: conn

    defp put_extensions_response_header(conn, uris) do
      put_resp_header(conn, "a2a-extensions", Enum.join(uris, ", "))
    end

    # Returns the decoded JSON body, handling both pre-parsed (Phoenix with
    # Plug.Parsers) and raw (standalone Bandit) request bodies.
    defp read_json_body(%{body_params: %Plug.Conn.Unfetched{}} = conn, opts) do
      max = Map.get(opts, :max_body_bytes, 1_000_000)

      case read_body(conn, length: max) do
        {:ok, body, conn} ->
          case AshA2A.Protocol.JSONGuard.decode(body) do
            {:ok, decoded} -> {:ok, decoded, conn}
            _ -> {:error, :parse_error}
          end

        {:more, _partial, _conn} ->
          {:error, :body_too_large}

        {:error, reason} ->
          {:error, reason}
      end
    end

    # Any already-decoded body: a map, or a list (a JSON-RPC batch handed on by
    # `AshA2A.A2ATransport.Plug`), which `JSONRPC.handle/3` answers itself.
    defp read_json_body(%{body_params: params} = conn, _opts) do
      {:ok, params, conn}
    end

    defp send_json(conn, response) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(AshA2A.Protocol.DowngradeWire.body(conn, response)))
      |> halt()
    end

    # -- JSONRPC behaviour callbacks -------------------------------------------

    @impl AshA2A.Protocol.JSONRPC
    def handle_send(message, params, ctx) do
      %{agent: agent, opts: plug_opts} = ctx
      activations = Map.get(ctx, :extensions, [])

      with {:ok, message, params, activations} <-
             guarded_callback(:extension_request, fn ->
               AshA2A.Protocol.Extension.run_request(activations, message, params)
             end),
           {:ok, task_id} <- resolve_send_task_id(message, params),
           :ok <-
             authorize_continued_task(
               agent,
               task_id,
               :send,
               params,
               plug_opts
             ),
           :ok <-
             authorize_reference_tasks(
               agent,
               message,
               :send,
               params,
               plug_opts
             ) do
        if is_nil(message) do
          {:ok, {:artifact_only, task_id}}
        else
          call_opts =
            params
            |> build_call_opts(plug_opts)
            |> maybe_put_fallback(:task_id, message && message.task_id)
            |> maybe_put_fallback(:context_id, message && message.context_id)
            |> Keyword.put(:extensions, AshA2A.Protocol.Extension.to_context_map(activations))

          case protocol_call(agent, message, call_opts) do
            {:ok, result} ->
              case register_inline_push_config(agent, result, params, plug_opts) do
                {:agent_unavailable, {:error, %Error{}} = unavailable} ->
                  unavailable

                {:error, %Error{}} = error ->
                  error

                :ok ->
                  with {:ok, result, _activations} <-
                         guarded_callback(:extension_response, fn ->
                           AshA2A.Protocol.Extension.run_response(activations, result, params)
                         end),
                       {:ok, result} <-
                         guarded_callback(:output_modes, fn ->
                           AshA2A.Protocol.InputModeValidator.apply_output_modes(
                             result,
                             Map.get(ctx, :accepted_output_modes)
                           )
                         end) do
                    {:ok, result}
                  else
                    {:error, %Error{} = error} -> {:error, error}
                    {:error, reason} -> {:error, internal_error_or_typed(reason)}
                  end
              end

            {:error, :not_found} ->
              {:error, Error.task_not_found()}

            {:error, reason}
            when reason in [:generation_mismatch, :context_mismatch, :not_continuable] or
                   (is_tuple(reason) and tuple_size(reason) == 2 and
                      elem(reason, 0) in [
                        :unsupported_operation,
                        :content_type_not_supported,
                        :invalid_agent_response
                      ]) ->
              {:error, internal_error_or_typed(reason)}

            {:error, {:agent_exit, _} = reason} ->
              {:error, agent_unavailable_error(reason)}

            {:error, :message_on_task} ->
              {:error, Error.invalid_agent_response("Message reply to a task-scoped request")}

            {:error, reason} ->
              {:error, internal_error(reason)}
          end
        end
      else
        {:error, %Error{}} = error -> error
        {:error, reason} -> {:error, internal_error(reason)}
      end
    end

    @impl AshA2A.Protocol.JSONRPC
    def handle_get(task_id, params, %{agent: agent, opts: plug_opts}) do
      case normalize_agent_result(agent_call(agent, {:get_task, task_id})) do
        {:ok, task} -> authorize_task(:get, task, params, plug_opts)
        {:error, %Error{}} = error -> error
      end
    end

    @impl AshA2A.Protocol.JSONRPC
    def handle_cancel(task_id, params, %{agent: agent, opts: plug_opts}) do
      with {:ok, task} <- fetch_task(agent, task_id),
           {:ok, _task} <- authorize_task(:cancel, task, params, plug_opts) do
        case agent_call(agent, {:cancel, task_id}) do
          {:error, %Error{}} = unavailable ->
            unavailable

          :ok ->
            fetch_task(agent, task_id)

          {:error, :not_found} ->
            {:error, Error.task_not_found()}

          {:error, _reason} ->
            # The cancel failure reason is internal state; -32002 carries no
            # detail (SEC-08 — same redaction discipline as internal_error/1).
            {:error, Error.task_not_cancelable()}
        end
      else
        {:error, :not_found} -> {:error, Error.task_not_found()}
        {:error, %Error{} = error} -> {:error, error}
      end
    end

    @impl AshA2A.Protocol.JSONRPC
    def handle_list(params, %{agent: agent, opts: plug_opts}) do
      case agent_call(agent, {:list_tasks, params}) do
        {:error, %Error{}} = unavailable ->
          unavailable

        {:ok, result} ->
          authorize_task_list(result, params, plug_opts)

        {:error, :invalid_page_token} ->
          {:error, Error.invalid_params("\"pageToken\" is invalid")}

        {:error, :invalid_filter} ->
          {:error, Error.invalid_params("\"statusTimestampAfter\" is invalid")}

        {:error, reason} ->
          {:error, internal_error(reason)}
      end
    end

    @impl AshA2A.Protocol.JSONRPC
    def handle_set_push_config(config, params, %{agent: agent, opts: plug_opts}) do
      with :ok <- push_declared(plug_opts),
           {:ok, _task} <-
             authorized_task(agent, config.task_id, :push_set, params, plug_opts) do
        config = %{config | id: config.id || AshA2A.Protocol.ID.generate("pcfg")}

        case agent_call(agent, {:set_push_config, config}) do
          {:error, %Error{}} = unavailable -> unavailable
          {:ok, _config} = ok -> ok
          {:error, reason} -> {:error, internal_error(reason)}
        end
      end
    end

    @impl AshA2A.Protocol.JSONRPC
    def handle_get_push_config(task_id, config_id, params, %{agent: agent, opts: plug_opts}) do
      with :ok <- push_declared(plug_opts),
           {:ok, _task} <- authorized_task(agent, task_id, :push_get, params, plug_opts) do
        case agent_call(agent, {:get_push_config, task_id, config_id}) do
          {:error, %Error{}} = unavailable ->
            unavailable

          {:ok, _config} = ok ->
            ok

          {:error, :not_found} ->
            {:error, Error.task_not_found("Push notification config not found")}

          {:error, reason} ->
            {:error, internal_error(reason)}
        end
      end
    end

    @impl AshA2A.Protocol.JSONRPC
    def handle_list_push_configs(task_id, params, %{agent: agent, opts: plug_opts}) do
      with :ok <- push_declared(plug_opts),
           {:ok, _task} <- authorized_task(agent, task_id, :push_list, params, plug_opts) do
        normalize_agent_result(agent_call(agent, {:list_push_configs, task_id}))
      end
    end

    @impl AshA2A.Protocol.JSONRPC
    def handle_delete_push_config(task_id, config_id, params, %{agent: agent, opts: plug_opts}) do
      with :ok <- push_declared(plug_opts),
           {:ok, _task} <- authorized_task(agent, task_id, :push_delete, params, plug_opts) do
        normalize_agent_result(agent_call(agent, {:delete_push_config, task_id, config_id}))
      end
    end

    # -- Helpers ---------------------------------------------------------------

    defp fetch_task(agent, task_id) do
      case agent_call(agent, {:get_task, task_id}) do
        {:ok, task} -> {:ok, task}
        {:error, :not_found} -> {:error, :not_found}
        {:error, %Error{}} = unavailable -> unavailable
        {:error, reason} -> {:error, internal_error(reason)}
      end
    end

    defp normalize_agent_result({:ok, _} = ok), do: ok
    defp normalize_agent_result(:ok), do: :ok
    defp normalize_agent_result({:error, :not_found}), do: {:error, Error.task_not_found()}
    defp normalize_agent_result({:error, %Error{}} = error), do: error
    defp normalize_agent_result({:error, reason}), do: {:error, internal_error(reason)}

    # The agent GenServer.call sites are the only place an exit means "agent
    # unavailable"; callback exits (authorizers, extensions) are not caught here.
    defp agent_call(agent, request) do
      GenServer.call(agent, request)
    catch
      :exit, {:timeout, _} = reason ->
        if non_idempotent?(request),
          do: {:error, outcome_unknown_error(reason)},
          else: {:error, agent_unavailable_error({:agent_exit, reason})}

      :exit, reason ->
        {:error, agent_unavailable_error({:agent_exit, reason})}
    end

    defp non_idempotent?({:cancel, _}), do: true
    defp non_idempotent?({:set_push_config, _}), do: true
    defp non_idempotent?({:delete_push_config, _, _}), do: true
    defp non_idempotent?(_), do: false

    # A call timeout on a mutating request: the agent may still have applied it.
    # Typed -32000, distinct message; reason logged under a ref only.
    defp outcome_unknown_error(reason) do
      %{ref: ref} = AshA2A.Transport.SafeError.internal(:outcome_unknown, reason)
      Error.server_busy("outcome unknown, verify before retry ref=" <> ref, :unavailable)
    end

    # Extension / output-mode callback exits are internal errors (-32603 + ref,
    # no reason on the wire), never agent_unavailable.
    defp guarded_callback(site, fun) do
      fun.()
    catch
      :exit, reason -> {:error, internal_error({site, reason})}
    end

    defp protocol_call(agent, message, call_opts) do
      AshA2A.Protocol.call(agent, message, call_opts)
    catch
      :exit, reason -> {:error, {:agent_exit, reason}}
    end

    # Non-lifecycle agent exit (noproc / timeout / crash): typed -32000
    # UNAVAILABLE (HTTP 503), the `:agent_exit` / `:agent_unavailable`
    # refusal class (`AshA2A.Semantic.Refusal`, :blocked_resource). The exit
    # reason is logged under a ref, never sent on the wire (SEC-08).
    defp agent_unavailable_error(reason) do
      %{ref: ref} = AshA2A.Transport.SafeError.internal(:agent_unavailable, reason)
      Error.server_busy("agent_unavailable ref=" <> ref, :unavailable)
    end

    # SEC-08: internal failure reasons never reach the wire verbatim — the
    # caller gets -32603 with an opaque correlation `ref`; the full reason is
    # logged server-side under the same ref (AshA2A.Transport.SafeError, the
    # same convention AshA2A.Transport.Plug and AshA2A.ToA2AError use).
    # Shared typed table (AshA2A.Transport.Plug.reason_error/1).
    defp internal_error_or_typed(reason) do
      AshA2A.Transport.Plug.reason_error(reason) || internal_error(reason)
    end

    defp internal_error(reason) do
      %{ref: ref} = AshA2A.Transport.SafeError.internal(:internal_error, reason)
      Error.internal_error(%{"code" => "internal_error", "ref" => ref})
    end

    defp push_declared(plug_opts) do
      if push_notifications_declared?(plug_opts) do
        :ok
      else
        {:error, Error.push_notification_not_supported()}
      end
    end

    defp authorize_continued_task(_agent, nil, _operation, _params, _plug_opts), do: :ok

    defp authorize_continued_task(agent, task_id, operation, params, plug_opts) do
      case authorized_task(agent, task_id, operation, params, plug_opts) do
        {:ok, _task} -> :ok
        {:error, _} = error -> error
      end
    end

    defp authorize_reference_tasks(_agent, nil, _operation, _params, _plug_opts), do: :ok

    defp authorize_reference_tasks(agent, message, operation, params, plug_opts) do
      message
      |> Map.get(:reference_task_ids)
      |> List.wrap()
      |> Enum.uniq()
      |> Enum.reduce_while(:ok, fn ref_id, :ok ->
        case authorize_continued_task(agent, ref_id, operation, params, plug_opts) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end

    defp resolve_send_task_id(nil, params) do
      param_id = non_empty_id(params["id"])

      case artifact_only_task_id(params) do
        nil ->
          {:error, Error.invalid_params("artifactUpdates without a message must name one taskId")}

        task_id when not is_nil(param_id) and param_id != task_id ->
          {:error,
           Error.invalid_params("params.id must match artifactUpdates taskId when present")}

        task_id ->
          {:ok, task_id}
      end
    end

    defp resolve_send_task_id(message, params) do
      {:ok, non_empty_id(params["id"]) || message.task_id}
    end

    defp non_empty_id(id) when is_binary(id) and id != "", do: id
    defp non_empty_id(_), do: nil

    defp artifact_only_task_id(params) do
      params
      |> AshA2A.Protocol.JSONRPC.Request.artifact_updates()
      |> Enum.map(&(&1["taskId"] || &1["task_id"]))
      |> Enum.uniq()
      |> case do
        [task_id] when is_binary(task_id) and task_id != "" -> task_id
        _ -> nil
      end
    end

    # A config attached to a task that does not exist can never fire, so the
    # lookup is part of the contract rather than a convenience.
    defp authorized_task(agent, task_id, operation, params, plug_opts) do
      case fetch_task(agent, task_id) do
        {:ok, task} -> authorize_task(operation, task, params, plug_opts)
        {:error, :not_found} -> {:error, Error.task_not_found()}
        {:error, %Error{} = error} -> {:error, error}
      end
    end

    # Single-task paths (get/cancel/resubscribe/push): a crashed authorizer and
    # an authorizer-returned error both surface as the same plain wire error.
    defp authorize_task(operation, task, params, plug_opts) do
      case authorize_task_tagged(operation, task, params, plug_opts) do
        {:error, {:authorizer_exit, %Error{} = error}} -> {:error, error}
        other -> other
      end
    end

    # Crash stays distinguishable: `{:error, {:authorizer_exit, error}}` is a
    # crashed authorizer; `{:error, %Error{}}` is a returned denial/error.
    defp authorize_task_tagged(_operation, task, _params, %{authorize_task: :allow_all}),
      do: {:ok, task}

    # Explicit nil/:deny or absent key: fail closed, never a KeyError.
    defp authorize_task_tagged(operation, task, params, plug_opts) do
      authorizer = Map.get(plug_opts, :authorize_task)

      outcome =
        if authorizer in [nil, :deny] do
          :deny
        else
          context = authorization_context(params, plug_opts)
          guarded_authorizer(authorizer, operation, task, context)
        end

      case outcome do
        {:authorizer_exit, error} ->
          {:error, {:authorizer_exit, error}}

        :ok ->
          {:ok, task}

        true ->
          {:ok, task}

        {:ok, true} ->
          {:ok, task}

        {:ok, _identity} ->
          {:ok, task}

        {:error, %Error{} = error} ->
          commit_refusal_receipt(operation, task, error)
          {:error, error}

        _deny ->
          commit_refusal_receipt(operation, task, Error.task_not_found())
          {:error, Error.task_not_found()}
      end
    end

    # Additive committed refusal receipt (L153, strata-valve parity shape, see
    # `AshA2A.Semantic.Refusal.commit/2`): every authorize rejection commits a
    # 32-byte receipt over the refused task/action identity. No behavior
    # change to the wire response -- the receipt rides the `Refusal` struct
    # (additive `:receipt` field) published through telemetry, mirroring how
    # `AshA2A.Semantic.Iri.mint_private/1` surfaces its committed receipt.
    defp commit_refusal_receipt(operation, task, wire_error) do
      refusal =
        AshA2A.Semantic.Refusal.new(
          :refused_authority,
          :denied,
          :protocol_plug_authorize,
          operation
        )
        |> AshA2A.Semantic.Refusal.commit({:task, task.id})

      :telemetry.execute([:ash_a2a, :protocol, :plug, :authorize_refused], %{}, %{
        operation: operation,
        task_id: task.id,
        refusal: refusal,
        wire_code: wire_error.code
      })
    end

    # One list-level refusal receipt (not N per-task receipts) for a blanket deny.
    defp commit_list_refusal_receipt([]), do: :ok

    defp commit_list_refusal_receipt(tasks) do
      task_ids = Enum.map(tasks, & &1.id)

      refusal =
        AshA2A.Semantic.Refusal.new(
          :refused_authority,
          :denied,
          :protocol_plug_authorize,
          :list
        )
        |> AshA2A.Semantic.Refusal.commit({:tasks, task_ids})

      :telemetry.execute([:ash_a2a, :protocol, :plug, :authorize_refused], %{}, %{
        operation: :list,
        task_ids: task_ids,
        refusal: refusal,
        wire_code: Error.task_not_found().code
      })
    end

    defp authorize_task_list(result, _params, %{authorize_task: :allow_all}), do: {:ok, result}

    defp authorize_task_list(%{tasks: tasks} = result, params, plug_opts) do
      if Map.get(plug_opts, :authorize_task) in [nil, :deny] do
        # Blanket deny: every task is refused, so commit ONE list-level receipt
        # and scrub total_size / next_page_token so no count or cursor leaks.
        commit_list_refusal_receipt(tasks)
        {:ok, %{result | tasks: [], total_size: 0, next_page_token: ""}}
      else
        with {:ok, authorized} <- authorize_each(tasks, params, plug_opts) do
          {:ok, shrink_list(result, tasks, authorized)}
        end
      end
    end

    defp authorize_each(tasks, params, plug_opts) do
      Enum.reduce_while(tasks, {:ok, []}, fn task, {:ok, acc} ->
        case authorize_task_tagged(:list, task, params, plug_opts) do
          {:ok, ^task} ->
            {:cont, {:ok, [task | acc]}}

          # Only a crashed authorizer is tagged: an outage must not read as
          # "no tasks", so fail the whole list. An authorizer-RETURNED error
          # (any code, even -32603) is a per-task denial like :deny: that
          # task is filtered out, the rest of the list survives.
          {:error, {:authorizer_exit, %Error{} = error}} ->
            :telemetry.execute([:ash_a2a, :protocol, :plug, :authorizer_exit], %{}, %{
              operation: :list,
              task_id: task.id,
              wire_code: error.code
            })

            {:halt, {:error, error}}

          _denied ->
            {:cont, {:ok, acc}}
        end
      end)
      |> case do
        {:ok, acc} -> {:ok, Enum.reverse(acc)}
        other -> other
      end
    end

    defp shrink_list(result, tasks, authorized) do
      # page_size echoes the REQUESTED cap (already set by Task.Filter.apply),
      # not the post-authorization result length — same contract as Y10
      # (commit 68e4724e): filtering shrinks the page, not the reported cap.
      #
      # total_size is the PRE-pagination count (Task.Filter.apply: length of
      # the full filtered set), not the page length. Authorization only saw
      # this page, so the tasks it denied are subtracted from the total; the
      # total never drops below the number of tasks actually returned.
      denied = length(tasks) - length(authorized)
      total = Map.get(result, :total_size)

      total_size =
        if is_integer(total),
          do: max(total - denied, length(authorized)),
          else: length(authorized)

      updated = %{result | tasks: authorized, total_size: total_size}

      # Task.Filter.apply encodes the last pre-authorization task's timestamp
      # and ID into next_page_token; scrub it when any task on the page was
      # denied so those fields do not leak via base64url cursors.
      if denied > 0 do
        Map.put(updated, :next_page_token, nil)
      else
        updated
      end
    end

    # A callback exit, raise, or throw is an internal error (-32603 + ref),
    # never agent_unavailable.
    defp guarded_authorizer(authorizer, operation, task, context) do
      call_authorizer(authorizer, operation, task, context)
    rescue
      e -> {:authorizer_exit, internal_error({:authorizer_raise, e})}
    catch
      :exit, reason -> {:authorizer_exit, internal_error({:authorizer_exit, reason})}
      :throw, v -> {:authorizer_exit, internal_error({:authorizer_throw, v})}
    end

    defp call_authorizer(fun, operation, task, context) when is_function(fun, 3) do
      fun.(operation, task, context)
    end

    defp call_authorizer(fun, operation, task, _context) when is_function(fun, 2) do
      fun.(operation, task)
    end

    defp call_authorizer({module, function}, operation, task, context)
         when is_atom(module) and is_atom(function) do
      apply(module, function, [operation, task, context])
    end

    # Unrecognized authorizer shape: deny (fail closed).
    defp call_authorizer(_other, _operation, _task, _context), do: :deny

    defp authorization_context(params, plug_opts) do
      %{metadata: request_metadata(params, plug_opts), params: params}
    end

    defp build_call_opts(params, plug_opts) do
      # 3-layer metadata merge: init → conn.private → JSON-RPC params
      metadata = request_metadata(params, plug_opts)

      principal =
        case AshA2A.Transport.Principal.from_metadata(metadata) do
          :anonymous -> nil
          key -> key
        end

      configuration = if is_map(params["configuration"]), do: params["configuration"], else: %{}
      alias AshA2A.Protocol.JSONRPC.Request, as: Req

      return_immediately =
        case Req.return_immediately(configuration) do
          true -> true
          _ -> nil
        end

      []
      |> maybe_put(:if_generation_match, Req.if_generation_match(configuration))
      |> maybe_put(:return_immediately, return_immediately)
      |> maybe_put(:accepted_output_modes, Req.accepted_output_modes(configuration))
      |> maybe_put(
        :timeline_length,
        Req.timeline_length(configuration) || Req.timeline_length(params)
      )
      |> maybe_put(:task_id, non_empty_id(params["id"]))
      |> maybe_put(:context_id, params["contextId"])
      |> maybe_put(:metadata, if(metadata == %{}, do: nil, else: metadata))
      |> maybe_put(:principal, principal)
    end

    defp merge_unless_nil(base, nil), do: base
    defp merge_unless_nil(base, override), do: Map.merge(base, override)

    # Reserved metadata keys the CALLER may never set: `"a2a.auth"` is the
    # verified identity the Auth plug stored on the conn (resolve_opts/2 puts
    # it under plug_opts.metadata last), `"ash_a2a.owner"` is the transport's
    # unforgeable owner key. Both are merged AFTER this function consumes
    # params.metadata downstream, so a caller-supplied value must be dropped
    # before the merge or it clobbers the verified identity (an attacker
    # answering as a different principal, or silently downgrading auth to
    # :anonymous). Mirrors AshA2A.Transport.Plug.call_opts/2, which drops the
    # same keys for the same reason.
    @reserved_metadata_keys ["a2a.auth", "ash_a2a.owner", "ash_a2a.tenant", "a2a.tenant"]

    defp request_metadata(params, plug_opts) do
      caller_metadata =
        case params["metadata"] do
          %{} = m -> Map.drop(m, @reserved_metadata_keys)
          _ -> nil
        end

      merge_unless_nil(plug_opts.metadata, caller_metadata)
    end

    defp maybe_put(opts, _key, nil), do: opts
    defp maybe_put(opts, key, val), do: [{key, val} | opts]

    defp maybe_put_fallback(opts, key, val) do
      if Keyword.has_key?(opts, key), do: opts, else: maybe_put(opts, key, val)
    end
  end
end
