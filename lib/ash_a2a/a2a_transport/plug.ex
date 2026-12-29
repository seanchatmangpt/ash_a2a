# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.A2ATransport.Plug do
  @moduledoc """
  ash_a2a-owned A2A HTTP transport: a drop-in wrapper around `AshA2A.Protocol.Plug` that
  implements the methods the vendored plug hard-codes to refusals.

  | method | `AshA2A.Protocol.Plug` | this plug |
  |--------|------------|-----------|
  | `message/stream` | SSE, stream consumed inline by the first connection | SSE; stream pumped by a supervised process, fan-out to every subscriber |
  | `tasks/resubscribe` | -32004 | SSE: snapshot, backlog replay (`Last-Event-ID` aware), live events until final |
  | `tasks/pushNotificationConfig/*` | -32003 | -32003 unless `push_notifications: true`; then set/get/list/delete + signed, SSRF-admitted webhook delivery |
  | `agent/getAuthenticatedExtendedCard` | -32004 | -32007 unless an `:extended_card` provider is configured; 401 for unauthenticated callers |
  | everything else | -- | delegated to `AshA2A.Protocol.Plug` unchanged |

  PascalCase v0.3 aliases (`SubscribeToTask`, `GetExtendedAgentCard`,
  `CreateTaskPushNotificationConfig`, ...) route identically.

  ## Usage

      # supervision tree
      {AshA2A.A2ATransport, push: [signing_secret: secret]}

      # router / endpoint
      forward "/a2a", AshA2A.A2ATransport.Plug,
        agent: MyAgent,
        base_url: "https://agents.example.com/a2a",
        push_notifications: true,
        extended_card: &MyApp.Cards.extended/2

  ## Options

  All `AshA2A.Protocol.Plug` options, plus:

    * `:transport` -- `AshA2A.A2ATransport` instance name (default
      `AshA2A.A2ATransport`). When that instance is **not running**,
      `message/stream`, `tasks/resubscribe` and push config fall back to
      `AshA2A.Protocol.Plug`'s behavior (inline stream, -32004, -32003) -- nothing is
      silently half-enabled.
    * `:push_notifications` -- default `false` (fail closed). When `false`,
      push-config methods answer -32003 and a `message/send` or
      `message/stream` carrying `configuration.pushNotificationConfig` is
      refused with -32003 instead of silently ignoring the config.
    * `:extended_card` -- provider for the authenticated extended card, see
      `AshA2A.A2ATransport.ExtendedCard`. Default `nil`.
    * `:max_body_bytes` -- request body cap for the JSON-RPC POST (default
      8_000_000); an over-cap body is a typed -32600 error, never a crash.
    * `:heartbeat_ms` (15_000) / `:max_idle_ms` (300_000) -- SSE keepalive
      and idle close for resubscribers.
    * `:strict_pascal_case` -- default `false`. When `true`, only the v1.0
      PascalCase method names are accepted; the legacy slash spellings
      (`message/send`, `tasks/subscribe`, ...) answer `-32601`.

  An unknown method name (PascalCase or slash) always answers `-32601`
  (after the version/extension negotiation gate). `tasks/subscribe` is
  accepted as a slash alias of `tasks/resubscribe`. Push methods with push
  disabled answer `-32003`. The card route honors `If-None-Match` /
  `If-Modified-Since` (`304`), `:sign_with` signs the served card, and the
  advertised `capabilities.extendedAgentCard` tracks the `:extended_card`
  provider.

  When push notifications or an extended-card provider are enabled, the
  served public agent card advertises `capabilities.pushNotifications` /
  `capabilities.extendedAgentCard` accordingly.
  """

  @behaviour Plug

  import Plug.Conn

  alias AshA2A.Protocol.JSONRPC.{Error, Request, Response}
  alias AshA2A.A2ATransport
  alias AshA2A.A2ATransport.{ExtendedCard, Ownership, PushConfigRPC, SSE, TaskEvents}
  alias AshA2A.Genesis.Ingress
  alias AshA2A.Transport.Principal

  @reserved_metadata_keys ["a2a.auth", "ash_a2a.owner", "ash_a2a.tenant", "a2a.tenant", :stream]

  @env Mix.env()

  # Mirrors AshA2A.Protocol.JSONRPC's private @method_aliases (deps/a2a/lib/a2a/jsonrpc.ex);
  # test/ash_a2a/a2a_transport/spec_mapping_doc_test.exs fails on drift.
  @method_aliases %{
    "SendMessage" => "message/send",
    "SendStreamingMessage" => "message/stream",
    "GetTask" => "tasks/get",
    "CancelTask" => "tasks/cancel",
    "SubscribeToTask" => "tasks/resubscribe",
    "ListTasks" => "tasks/list",
    "GetExtendedAgentCard" => "agent/getAuthenticatedExtendedCard",
    "CreateTaskPushNotificationConfig" => "tasks/pushNotificationConfig/set",
    "GetTaskPushNotificationConfig" => "tasks/pushNotificationConfig/get",
    "ListTaskPushNotificationConfigs" => "tasks/pushNotificationConfig/list",
    "DeleteTaskPushNotificationConfig" => "tasks/pushNotificationConfig/delete"
  }

  # Routing-only aliases this plug accepts in addition to the v0.3 PascalCase
  # table above (kept separate: `method_aliases/0` mirrors JSONRPC's table 1:1
  # and a parity court pins that). `tasks/subscribe` is the slash spelling of
  # SubscribeToTask used by some v1.0 clients; it routes to `tasks/resubscribe`.
  # `SendLiveMessage` (v1.1) has no slash spelling in the specification;
  # `message/live` is this table's name for it, mirroring `POST /message:live`.
  @extra_aliases %{"tasks/subscribe" => "tasks/resubscribe", "SendLiveMessage" => "message/live"}

  # Canonical (slash) methods this plug can serve; anything else is -32601.
  @canonical_methods @method_aliases |> Map.values() |> Enum.sort()

  @doc false
  def method_aliases, do: @method_aliases

  @doc false
  def extra_method_aliases, do: @extra_aliases

  @doc false
  def canonical_methods, do: @canonical_methods

  @impl Plug
  def init(opts) do
    {own, a2a} =
      Keyword.split(opts, [
        :transport,
        :push_notifications,
        :extended_card,
        :heartbeat_ms,
        :max_idle_ms,
        :max_body_bytes,
        :strict_pascal_case,
        :allow_anonymous,
        :require_a2a_guard,
        :min_a2a_guard_version,
        :require_quarantine_obs,
        :pinned_affordances
      ])

    min_a2a_guard_version =
      case Keyword.get(own, :min_a2a_guard_version, "1.0.0") do
        nil -> "1.0.0"
        version -> version
      end

    %{
      a2a: AshA2A.Protocol.Plug.init(a2a ++ Keyword.take(own, [:allow_anonymous])),
      strict_pascal_case: Keyword.get(own, :strict_pascal_case, false) == true,
      transport: Keyword.get(own, :transport, A2ATransport.default_name()),
      push_notifications: Keyword.get(own, :push_notifications, false),
      extended_card: validate_provider!(Keyword.get(own, :extended_card)),
      sse: Keyword.take(own, [:heartbeat_ms, :max_idle_ms]),
      max_body_bytes: Keyword.get(own, :max_body_bytes, 8_000_000),
      allow_anonymous: Keyword.get(own, :allow_anonymous),
      require_a2a_guard: Keyword.get(own, :require_a2a_guard, false) == true,
      min_a2a_guard_version: min_a2a_guard_version,
      require_quarantine_obs: Keyword.get(own, :require_quarantine_obs, false) == true,
      pinned_affordances: Keyword.get(own, :pinned_affordances)
    }
  end

  defp validate_provider!(nil), do: nil
  defp validate_provider!(fun) when is_function(fun, 2), do: fun
  defp validate_provider!({m, f, a} = mfa) when is_atom(m) and is_atom(f) and is_list(a), do: mfa

  defp validate_provider!(other),
    do:
      raise(
        ArgumentError,
        ":extended_card must be a 2-arity fun or {m, f, a}, got #{inspect(other, limit: 3, printable_limit: 40)}"
      )

  @impl Plug
  def call(conn, opts) do
    conn = AshA2A.Trace.Plug.call(conn, %{agent: opts.a2a.agent, transport: opts.transport})

    if conn.halted do
      conn
    else
      do_call(conn, opts)
    end
  end

  defp do_call(%{method: "GET", path_info: path} = conn, %{a2a: %{agent_card_path: path}} = opts),
    do: AshA2A.Protocol.Plug.call(conn, advertise(opts))

  defp do_call(%{method: "POST", path_info: path} = conn, %{a2a: %{json_rpc_path: path}} = opts) do
    if Map.get(opts.a2a, :authorize_task) == :allow_all and allow_all_forbidden?() do
      raise ArgumentError,
            "AshA2A.A2ATransport.Plug: authorize_task: :allow_all is forbidden in production/release/strict mode"
    end

    conn = Principal.require_caller(conn, opts)

    if conn.halted do
      conn
    else
      # Gate passed (identity bound or allow_anonymous): mark so the inner
      # Protocol.Plug does not re-gate delegated methods with divergent opts.
      conn = mark_caller_checked(conn)

      case read_json(conn, opts) do
        {:ok, decoded, conn} -> route(conn, decoded, opts)
        {:error, error, conn} -> send_json(conn, Response.error(nil, error))
      end
    end
  end

  defp do_call(conn, opts), do: AshA2A.Protocol.Plug.call(conn, opts.a2a)

  defp mark_caller_checked(conn) do
    a2a = conn.private |> Map.get(:a2a, %{}) |> Map.put(:caller_checked, true)
    put_private(conn, :a2a, a2a)
  end

  defp allow_all_forbidden? do
    @env == :prod or System.get_env("RELEASE_NAME") != nil or
      AshA2A.Authority.SecurityPreflight.strict?()
  end

  # -- routing ------------------------------------------------------------------

  defp route(conn, decoded, _opts) when is_list(decoded) do
    _ = sanitize(decoded)

    send_json(
      conn,
      Response.error(nil, Error.invalid_request("JSON-RPC batch requests are not supported"))
    )
  end

  # v1.1 `SendLiveMessage` (spec 5.3): served by the live module shared with
  # `POST /message:live`, after the same version and extension negotiation.
  defp route(conn, %{"method" => "SendLiveMessage"} = decoded, opts) do
    decoded = sanitize(decoded)

    case Request.parse(decoded) do
      {:ok, req} ->
        gated(conn, req, opts, fn conn ->
          authorize_live_target(conn, req, opts, fn conn ->
            case maybe_check_quarantine_obs(conn, req, opts) do
              :ok ->
                conn
                |> register_before_send(&strip_response/1)
                |> AshA2A.Transport.Live.JSONRPC.serve(req.id, req.params, opts.a2a.agent, %{
                  metadata: resolved_metadata(conn, opts),
                  principal: Ownership.caller(conn)
                })

              {:error, %Error{} = error} ->
                send_json(conn, Response.error(req.id, error))
            end
          end)
        end)

      _malformed ->
        delegate(conn, decoded, opts)
    end
  end

  defp route(conn, decoded, opts) do
    decoded = sanitize(decoded)

    with {:ok, req} <- Request.parse(decoded),
         {:ok, method} <- resolve_method(req, opts),
         req = %{req | method: method},
         # Delegated methods are re-parsed by the vendored dispatcher: hand it
         # the canonical name so aliases it does not know (`tasks/subscribe`)
         # still route.
         decoded = Map.put(decoded, "method", method),
         :ok <- Request.validate_params(req) do
      if gate_locally?(req, opts) do
        gated(conn, req, opts, &dispatch(&1, req, decoded, opts))
      else
        prechecked(conn, req, opts, &dispatch(&1, req, decoded, opts))
      end
    else
      # Unknown method (PascalCase or slash), or a legacy slash name under
      # `strict_pascal_case: true`: a typed -32601, never a delegate.
      {:unknown_method, req} ->
        gated(
          conn,
          req,
          opts,
          &send_json(&1, Response.error(req.id, Error.method_not_found(req.method)))
        )

      # Malformed envelopes or invalid params: AshA2A.Protocol.Plug produces the canonical error.
      {:error, %Error{}} ->
        delegate(conn, decoded, opts)
    end
  end

  # PascalCase v0.3 name -> canonical slash name. `strict_pascal_case` refuses
  # the slash spellings (and `tasks/subscribe`) outright.
  defp resolve_method(%Request{method: method} = req, opts) do
    cond do
      opts.strict_pascal_case and not Map.has_key?(@method_aliases, method) ->
        {:unknown_method, req}

      true ->
        canonical = Map.get(@method_aliases, method) || Map.get(@extra_aliases, method, method)
        if canonical in @canonical_methods, do: {:ok, canonical}, else: {:unknown_method, req}
    end
  end

  # Methods this plug answers itself (never reaching the vendored plug's own
  # `handle_json_rpc/2` gate) get the same A2A-Version (-32009) and
  # A2A-Extensions negotiation (spec §3.6.2/§4.5). Delegated methods are
  # gated by the vendored plug and are not gated twice (extension
  # `activate/3` is side-effecting).
  defp gate_locally?(%Request{method: method}, opts) do
    # Push methods are answered here in BOTH states (served when enabled,
    # -32003 when disabled), so the negotiation gate always runs first.
    method in ["agent/getAuthenticatedExtendedCard", "tasks/list"] or
      String.starts_with?(method, "tasks/pushNotificationConfig/") or
      (method in ["message/stream", "tasks/resubscribe"] and transport?(opts))
  end

  defp gated(conn, req, opts, fun) do
    alias AshA2A.Protocol.{Extension, Version}
    version = Version.from_conn(conn)
    requested = Extension.parse_header(get_req_header(conn, "a2a-extensions"))

    with :ok <- Version.validate(version, opts.a2a.versions),
         :ok <- Extension.validate_required(opts.a2a.extensions, requested),
         :ok <- maybe_check_a2a_guard(conn, req, opts),
         {:ok, _activations, uris} <-
           Extension.activate(opts.a2a.extensions, requested, %{conn: conn}) do
      conn = conn |> put_resp_header("a2a-version", version) |> Version.put_negotiated(version)

      conn =
        if uris == [],
          do: conn,
          else: put_resp_header(conn, "a2a-extensions", Enum.join(uris, ", "))

      fun.(conn)
    else
      {:error, _} = error -> negotiation_error(conn, req, error)
    end
  end

  # Delegated methods are gated (and their extensions activated) by the
  # vendored plug, but the owner-scope lookups this plug runs BEFORE delegating
  # (`tasks/get`, `tasks/cancel`, task-continuing `message/*`) would otherwise
  # answer -32001 for a request that should have been refused by negotiation
  # first. This pre-check validates version + required extensions only -- it
  # never activates (activation stays single, inside the delegate).
  defp prechecked(conn, req, opts, fun) do
    alias AshA2A.Protocol.{Extension, Version}
    version = Version.from_conn(conn)
    requested = Extension.parse_header(get_req_header(conn, "a2a-extensions"))

    with :ok <- Version.validate(version, opts.a2a.versions),
         :ok <- Extension.validate_required(opts.a2a.extensions, requested),
         :ok <- maybe_check_a2a_guard(conn, req, opts) do
      fun.(conn)
    else
      {:error, _} = error -> negotiation_error(conn, req, error)
    end
  end

  defp negotiation_error(conn, req, {:error, rejected}) when is_binary(rejected),
    do:
      conn
      |> put_resp_header("a2a-version", AshA2A.Protocol.Version.safe_echo(rejected))
      |> send_json(Response.error(req.id, Error.version_not_supported(rejected)))

  defp negotiation_error(conn, req, {:error, missing}) when is_list(missing) do
    send_json(
      conn,
      Response.error(
        req.id,
        Error.extension_support_required(
          "Client missing required extensions: " <> Enum.join(missing, ", ")
        )
      )
    )
  end

  defp negotiation_error(conn, req, {:error, %Error{} = err}),
    do: send_json(conn, Response.error(req.id, err))

  defp dispatch(conn, %Request{method: "agent/getAuthenticatedExtendedCard"} = req, _raw, opts),
    do: ExtendedCard.handle(conn, req.id, %{opts | a2a: advertise(opts)})

  defp dispatch(conn, %Request{method: "tasks/pushNotificationConfig/" <> _} = req, _raw, opts) do
    if push_enabled?(opts) do
      case push_task_id(req.method, req.params) do
        {:error, %Error{} = error} ->
          send_json(conn, Response.error(req.id, error))

        nil ->
          send_json(
            conn,
            Response.error(req.id, Error.invalid_params("\"taskId\" is required"))
          )

        task_id ->
          if_owned(
            conn,
            req,
            task_id,
            opts,
            &send_json(&1, PushConfigRPC.handle(req.method, req.params, req.id, ctx(&1, opts))),
            push_operation(req.method)
          )
      end
    else
      # Push disabled (`push_notifications: false`, or the transport instance
      # is not running): fail closed with PushNotificationNotSupported (-32003)
      # regardless of what the vendored plug's card capabilities declare.
      send_json(conn, Response.error(req.id, Error.push_notification_not_supported()))
    end
  end

  defp dispatch(conn, %Request{method: method} = req, raw, opts)
       when method in ["message/send", "message/stream"] do
    case continued_tasks(req.params) do
      [] ->
        dispatch_message(conn, req, raw, opts)

      task_ids ->
        op = if req.method == "message/stream", do: :message_stream
        if_all_owned(conn, req, task_ids, opts, &dispatch_message(&1, req, raw, opts), op)
    end
  end

  defp dispatch(conn, %Request{method: "message/" <> _} = req, _raw, _opts),
    do: send_json(conn, Response.error(req.id, Error.method_not_found(req.method)))

  defp dispatch(conn, %Request{method: "tasks/resubscribe"} = req, raw, opts) do
    if transport?(opts) do
      sse_opts =
        opts.sse
        |> Keyword.put(:principal, Ownership.caller(conn))
        |> Keyword.put(:authorize, authorizer(conn, req, opts))

      SSE.resubscribe(conn, opts.transport, opts.a2a.agent, req.params, req.id, sse_opts)
    else
      delegate(conn, raw, opts)
    end
  end

  defp dispatch(conn, %Request{method: "tasks/cancel"} = req, raw, opts) do
    if_owned(conn, req, req.params["id"], opts, fn conn ->
      if transport?(opts) do
        conn
        |> register_before_send(&publish_result(&1, opts, fn body -> body["result"] end))
        |> delegate(raw, opts)
      else
        delegate(conn, raw, opts)
      end
    end)
  end

  defp dispatch(conn, %Request{method: "tasks/list"} = req, _raw, opts) do
    # Owner-scoped listing (SEC-01): delegating `tasks/list` to the vendored
    # plug answers with an UNscoped list — its `{:list_tasks, params}` call
    # carries no principal, so any caller (even anonymous) could enumerate
    # other principals' tasks. The full `AshA2A.Agent` surface answers the
    # owner-scoped `{:ash_a2a_list_tasks, principal, params}` message; a bare
    # `AshA2A.Protocol.Agent` (no such clause) falls back to the delegate,
    # preserving its unscoped-but-documented behavior.
    principal = Ownership.caller(conn)

    try do
      # Transport opts nest the agent under :a2a (see init/1) — reading
      # opts.agent directly is a KeyError that escapes the rescue below
      # (only FunctionClauseError is caught) and kills the connection with
      # an empty body. Tasks are encoded through the codec (wire_task/1
      # returns the struct; the wire needs the JSON map). A bare
      # `AshA2A.Protocol.Agent` (no owner-scoped clause) makes GenServer.call
      # EXIT — caught below and delegated, preserving its documented behavior.
      case list_call(opts.a2a.agent, principal, req.params) do
        {:ok, %{tasks: tasks} = result} ->
          case authorize_list_tasks(tasks, conn, req, opts) do
            {:ok, authorized} ->
              {authorized_tasks, total_size, page_size, next_page_token} =
                if opts.a2a.authorize_task in [nil, :deny] do
                  {[], 0, 0, ""}
                else
                  denied = length(tasks) - length(authorized)
                  total = Map.get(result, :total_size)

                  total_size =
                    if is_integer(total),
                      do: max(total - denied, length(authorized)),
                      else: length(authorized)

                  {
                    authorized,
                    total_size,
                    Map.get(result, :page_size, 0),
                    Map.get(result, :next_page_token, "")
                  }
                end

              wire_tasks =
                Enum.map(authorized_tasks, fn task ->
                  task
                  |> Ownership.strip_task()
                  |> AshA2A.Protocol.JSON.encode!()
                end)

              # The runtime's list result is atom/snake-keyed; the wire envelope
              # is camelCase string-keyed (mirror of jsonrpc.ex encode_list_result).
              send_json(
                conn,
                Response.success(req.id, %{
                  "tasks" => wire_tasks,
                  "totalSize" => total_size,
                  "pageSize" => page_size,
                  "nextPageToken" => next_page_token
                })
              )

            {:error, %Error{} = error} ->
              commit_list_refusal(
                :blocked_unknown,
                :authorizer_exit,
                principal,
                {:list, principal},
                -32_603
              )

              send_json(conn, Response.error(req.id, error))
          end

        {:error, :invalid_page_token} ->
          commit_list_refusal(
            :refused_structure,
            :invalid_page_token,
            principal,
            {:list, principal},
            -32_602
          )

          send_json(
            conn,
            Response.error(req.id, Error.invalid_params("\"pageToken\" is invalid"))
          )

        {:error, :invalid_filter} ->
          commit_list_refusal(
            :refused_structure,
            :invalid_filter,
            principal,
            {:list, principal},
            -32_602
          )

          send_json(
            conn,
            Response.error(
              req.id,
              Error.invalid_params("\"statusTimestampAfter\" is invalid")
            )
          )

        {:error, :unsupported} ->
          # Bare `AshA2A.Protocol.Agent` — the typed (non-lethal) branch of
          # the same refusal the `catch :exit` backstop answers below. Note the
          # backstop path's probe CRASHES a hand-written GenServer agent (the
          # FunctionClauseError kills it; its supervisor restarts it).
          commit_list_refusal(
            :unsupported_profile,
            :unsupported,
            principal,
            {:list, principal},
            -32_004
          )

          send_json(conn, Response.error(req.id, Error.unsupported_operation()))

        {:error, {:agent_exit, _} = reason} ->
          commit_list_refusal(
            :blocked_unknown,
            :agent_unavailable,
            principal,
            {:list, principal},
            -32_000
          )

          send_json(
            conn,
            Response.error(req.id, AshA2A.Transport.Plug.agent_unavailable_error(reason))
          )

        {:error, reason} ->
          commit_list_refusal(
            :blocked_unknown,
            :unclassified_error,
            principal,
            {:list, principal},
            -32_603
          )

          %{ref: ref} = AshA2A.Transport.SafeError.internal(:internal_error, reason)

          send_json(
            conn,
            Response.error(
              req.id,
              Error.internal_error(%{"code" => "internal_error", "ref" => ref})
            )
          )
      end
    rescue
      reason ->
        commit_list_refusal(
          :blocked_unknown,
          :unclassified_error,
          principal,
          {:list, principal},
          -32_603
        )

        %{ref: ref} = AshA2A.Transport.SafeError.internal(:internal_error, reason, __STACKTRACE__)

        send_json(
          conn,
          Response.error(
            req.id,
            Error.internal_error(%{"code" => "internal_error", "ref" => ref})
          )
        )
    end
  end

  defp dispatch(conn, %Request{method: "tasks/get"} = req, raw, opts),
    do: if_owned(conn, req, req.params["id"], opts, &delegate(&1, raw, opts))

  defp dispatch(conn, _req, raw, opts), do: delegate(conn, raw, opts)

  # Only the agent call is exit-guarded. A bare `AshA2A.Protocol.Agent` (no
  # owner-scoped clause) makes the call EXIT with a FunctionClauseError: that
  # is the typed unsupported-operation refusal. Any other exit (noproc,
  # timeout, killed agent) is an unavailable agent, answered as -32000.
  defp list_call(agent, principal, params) do
    GenServer.call(agent, {:ash_a2a_list_tasks, principal, params})
  catch
    :exit, reason ->
      if function_clause_exit?(reason),
        do: {:error, :unsupported},
        else: {:error, {:agent_exit, reason}}
  end

  # True only when the exit is a FunctionClauseError raised by the agent's own
  # `handle_call/3` head for the `{:ash_a2a_list_tasks, ...}` message. A
  # clause failure inside a helper (top frame is not handle_call/3) or for a
  # different message is an agent crash, not an unsupported profile, and falls
  # through to the UNAVAILABLE (-32000) branch. Shapes (GenServer wraps the
  # reason as `{reason, {GenServer, :call, _}}`):
  #   * normalized `%FunctionClauseError{function: :handle_call, arity: 3, args: [msg | _]}`
  #   * raw VM `:function_clause` with stacktrace head `{_, :handle_call, [msg | _], _}`
  # Unknown shapes (nil args, other functions) are NOT matched.
  defp function_clause_exit?({{reason, stack}, {GenServer, :call, _}}),
    do: function_clause_exit?({reason, stack})

  defp function_clause_exit?(
         {%FunctionClauseError{function: :handle_call, arity: 3, args: [msg | _]}, _stack}
       ),
       do: list_message?(msg)

  defp function_clause_exit?(
         {:function_clause, [{_mod, :handle_call, [msg | _] = args, _loc} | _]}
       )
       when length(args) == 3,
       do: list_message?(msg)

  defp function_clause_exit?(_), do: false

  defp list_message?(msg) when is_tuple(msg) and tuple_size(msg) > 0,
    do: elem(msg, 0) == :ash_a2a_list_tasks

  defp list_message?(_), do: false

  # Additive committed refusal receipt (L175, mirroring the protocol plug's
  # L153 shape, see `AshA2A.Semantic.Refusal.commit/2`): every rejection in
  # the owner-scoped `tasks/list` handler commits a 32-byte receipt over the
  # refused list/principal identity, stage `:a2a_transport_list`. No change
  # to the wire response — the receipt rides the `Refusal` struct published
  # through telemetry, exactly like `AshA2A.Protocol.Plug`'s authorize court.
  defp commit_list_refusal(class, code, detail, subject, wire_code) do
    refusal =
      AshA2A.Semantic.Refusal.new(class, code, :a2a_transport_list, detail)
      |> AshA2A.Semantic.Refusal.commit(subject)

    :telemetry.execute([:ash_a2a, :transport, :plug, :list_refused], %{}, %{
      subject: subject,
      refusal: refusal,
      wire_code: wire_code
    })
  end

  defp dispatch_message(conn, req, raw, opts) do
    case inline_push(req.params) do
      nil ->
        send_message(conn, req, raw, opts, nil)

      push_config ->
        cond do
          not push_enabled?(opts) ->
            send_json(conn, Response.error(req.id, Error.push_notification_not_supported()))

          true ->
            case PushConfigRPC.preflight(push_config, push_opts(opts)) do
              :ok -> send_message(conn, req, raw, opts, push_config)
              {:error, error} -> send_json(conn, Response.error(req.id, error))
            end
        end
    end
  end

  defp send_message(conn, req, raw, opts, push_config) do
    case maybe_check_quarantine_obs(conn, req, opts) do
      :ok ->
        do_send_message(conn, req, raw, opts, push_config)

      {:error, %Error{} = error} ->
        send_json(conn, Response.error(req.id, error))
    end
  end

  defp do_send_message(conn, %Request{method: "message/stream"} = req, raw, opts, push_config) do
    if transport?(opts) do
      stream(conn, req, opts, push_config)
    else
      delegate(conn, raw, opts)
    end
  end

  defp do_send_message(conn, %Request{method: "message/send"}, raw, opts, push_config) do
    if transport?(opts) do
      conn
      |> register_before_send(
        &publish_result(&1, opts, fn body -> get_in(body, ["result", "task"]) end, push_config)
      )
      |> delegate(raw, opts)
    else
      delegate(conn, raw, opts)
    end
  end

  defp stream(conn, req, opts, push_config) do
    case AshA2A.Protocol.JSON.decode(req.params["message"], :message) do
      {:ok, message} ->
        case call_opts(req.params, resolved_metadata(conn, opts)) do
          {:ok, base_opts} ->
            call_opts =
              base_opts
              |> put_fallback(:task_id, message.task_id)
              |> put_fallback(:context_id, message.context_id)

            on_task =
              if push_config,
                do: fn task ->
                  attach_inline_push(task.id, push_config, conn, opts)
                end,
                else: nil

            SSE.stream_message(
              conn,
              opts.transport,
              opts.a2a.agent,
              message,
              req.id,
              call_opts,
              Keyword.put(opts.sse, :on_task, on_task)
            )

          {:error, error} ->
            send_json(conn, Response.error(req.id, error))
        end

      {:error, reason} ->
        _ = AshA2A.Transport.SafeError.internal(:invalid_params, reason)

        send_json(
          conn,
          Response.error(
            req.id,
            Error.invalid_params("\"message\" is invalid")
          )
        )
    end
  end

  # -- after-response publishing (message/send, tasks/cancel) --------------------

  defp publish_result(conn, opts, extract, push_config \\ nil) do
    with 200 <- conn.status,
         {:ok, body} <- Jason.decode(IO.iodata_to_binary(conn.resp_body || "")),
         %{"id" => task_id} = task <- extract.(body) do
      task = Ownership.strip_wire(task)
      if push_config, do: attach_inline_push(task_id, push_config, conn, opts)

      final? = task |> get_in(["status", "state"]) |> closed_wire_state?()

      # StreamResponse wrapper: kind-"task" payloads are `{"task" => ...}` so
      # SSE frames and webhook bodies are the same v1.0 shape as sse.ex's.
      TaskEvents.publish(opts.transport, task_id, "task", %{"task" => task}, final?)

      # A task answered while still running: follow it, so its push configs
      # hear the later states too.
      unless final?,
        do: AshA2A.A2ATransport.DetachedWatch.start_id(opts.a2a.agent, opts.transport, task_id)
    end

    conn
  end

  # -- helpers ------------------------------------------------------------------

  # Accepts both wire spellings of TaskState ("completed" and "TASK_STATE_COMPLETED").
  @closed_states ~w(completed canceled cancelled failed rejected input-required input_required auth-required auth_required)
  defp closed_wire_state?(state) when is_binary(state) do
    normalized = state |> String.downcase() |> String.replace_prefix("task_state_", "")
    normalized in @closed_states
  end

  defp closed_wire_state?(_), do: false

  # v1.1 names the member `taskPushNotificationConfig`; the 1.0 spelling
  # `pushNotificationConfig` is still read.
  defp inline_push(%{"configuration" => %{"taskPushNotificationConfig" => config}})
       when not is_nil(config),
       do: config

  defp inline_push(%{"configuration" => %{"pushNotificationConfig" => config}})
       when not is_nil(config),
       do: config

  defp inline_push(_), do: nil

  defp delegate(conn, decoded, opts) do
    conn
    |> register_before_send(&strip_response/1)
    |> Map.put(:body_params, decoded)
    |> AshA2A.Protocol.Plug.call(opts.a2a)
  end

  defp if_all_owned(conn, _req, [], _opts, fun, _op), do: fun.(conn)

  defp if_all_owned(conn, req, [task_id | rest], opts, fun, op) do
    if_owned(conn, req, task_id, opts, &if_all_owned(&1, req, rest, opts, fun, op), op)
  end

  defp authorize_live_target(conn, req, opts, fun) do
    sub_ids =
      case req.params do
        %{"subscribe" => %{} = sub} ->
          case sub["taskId"] || sub["id"] do
            id when is_binary(id) and id != "" -> [id]
            _ -> []
          end

        _ ->
          []
      end

    send_msg =
      case req.params do
        %{"sendMessage" => %{} = msg} -> msg
        _ -> nil
      end

    send_ids = if send_msg, do: continued_tasks(send_msg), else: []

    if_all_owned(
      conn,
      req,
      sub_ids,
      opts,
      &if_all_owned(
        &1,
        req,
        send_ids,
        opts,
        fn conn -> authorize_live_inline_push(conn, req, send_msg, opts, fun) end,
        :message_stream
      ),
      :resubscribe
    )
  end

  defp authorize_live_inline_push(conn, _req, nil, _opts, fun), do: fun.(conn)

  defp authorize_live_inline_push(conn, req, send_msg, opts, fun) do
    case inline_push(send_msg) do
      nil ->
        fun.(conn)

      push_config ->
        if push_enabled?(opts) do
          case PushConfigRPC.preflight(push_config, push_opts(opts)) do
            :ok -> fun.(conn)
            {:error, error} -> send_json(conn, Response.error(req.id, error))
          end
        else
          send_json(conn, Response.error(req.id, Error.push_notification_not_supported()))
        end
    end
  end

  # Owner scope for methods naming an existing task: a task the verified
  # caller does not own is answered exactly like a missing one (-32001).
  defp if_owned(conn, req, task_id, opts, fun, operation \\ nil) do
    case Ownership.fetch_strict(opts.a2a.agent, task_id, Ownership.caller(conn)) do
      {:ok, task} ->
        # `operation: nil` = the request is delegated to the vendored plug,
        # which authorizes (and commits its refusal receipt) itself.
        auth_result =
          if operation,
            do: Ownership.authorize(authorizer(conn, req, opts), operation, task),
            else: :ok

        with :ok <- auth_result,
             :ok <- maybe_check_affordance(conn, req, opts, task, operation) do
          fun.(conn)
        else
          {:error, error} -> send_json(conn, Response.error(req.id, error))
        end

      {:error, :not_found} ->
        send_json(conn, Response.error(req.id, Error.task_not_found()))

      {:error, :unavailable} ->
        send_json(
          conn,
          Response.error(
            req.id,
            AshA2A.Transport.Plug.agent_unavailable_error(:owner_fetch_unavailable)
          )
        )
    end
  end

  # The vendored plug's `:authorize_task` seam (fun/2, fun/3 or {m, f}),
  # applied to every task-naming path this plug answers itself. A denial is
  # indistinguishable from a missing task (-32001) unless the authorizer
  # returns its own typed `%Error{}`.
  defp authorizer(conn, req, opts) do
    case opts.a2a.authorize_task do
      # Protocol.Plug.init resolves an omitted seam to :deny (task operations
      # are refused unless the caller opts in); an explicit :allow_all leaves
      # ownership (Transport.Runtime) as the enforcement, no extra authorizer.
      :allow_all ->
        nil

      deny when deny in [nil, :deny] ->
        {fn _operation, _task, _context -> :denied end,
         %{metadata: resolved_metadata(conn, opts), params: %{}}}

      auth ->
        params = if is_map(req.params), do: req.params, else: %{}
        {auth, %{metadata: resolved_metadata(conn, opts), params: params}}
    end
  end

  # When `pushNotificationConfigId` is present (0.3 shape), `id` and `taskId`
  # both address the task (matching `PushConfigRPC.address/1`). Refuse when
  # both are given and disagree so ownership cannot be checked on one while
  # `PushConfigRPC` acts on the other.
  defp push_task_id(_method, %{"pushNotificationConfigId" => _} = params) do
    id = params["id"]
    task_id = params["taskId"]

    if not is_nil(id) and not is_nil(task_id) and id != task_id do
      {:error, Error.invalid_params("conflicting \"id\" and \"taskId\"")}
    else
      non_empty_binary(id) || non_empty_binary(task_id) || non_empty_binary(params["task_id"])
    end
  end

  # On `set`, `id` is the CONFIG id; `taskId`/`task_id` is the task. Never fall
  # back to `params["id"]` for `set`.
  defp push_task_id("tasks/pushNotificationConfig/set", %{} = params) do
    non_empty_binary(params["taskId"]) || non_empty_binary(params["task_id"])
  end

  defp push_task_id(_method, %{} = params) do
    non_empty_binary(params["taskId"]) ||
      non_empty_binary(params["task_id"]) ||
      non_empty_binary(params["id"])
  end

  defp push_task_id(_method, _params), do: nil

  defp non_empty_binary(value) when is_binary(value) and value != "", do: value
  defp non_empty_binary(_), do: nil

  defp push_operation("tasks/pushNotificationConfig/set"), do: :push_set
  defp push_operation("tasks/pushNotificationConfig/get"), do: :push_get
  defp push_operation("tasks/pushNotificationConfig/list"), do: :push_list
  defp push_operation("tasks/pushNotificationConfig/delete"), do: :push_delete

  defp continued_tasks(params) when is_map(params) do
    top_id =
      case params["id"] do
        id when is_binary(id) and id != "" -> [id]
        _ -> []
      end

    Enum.uniq(top_id ++ send_message_task_ids(params))
  end

  defp continued_tasks(_params), do: []

  defp send_message_task_ids(params) when is_map(params) do
    msg_id =
      case params["message"] do
        %{"taskId" => id} when is_binary(id) and id != "" -> [id]
        %{"task_id" => id} when is_binary(id) and id != "" -> [id]
        _ -> []
      end

    ref_ids =
      case params["message"] do
        %{} = msg ->
          for id <- List.wrap(msg["referenceTaskIds"] || msg["reference_task_ids"]),
              is_binary(id) and id != "",
              do: id

        _ ->
          []
      end

    update_ids =
      case params["artifactUpdates"] || params["artifact_updates"] do
        updates when is_list(updates) ->
          for %{} = u <- updates,
              id = u["taskId"] || u["task_id"],
              is_binary(id) and id != "",
              do: id

        _ ->
          []
      end

    Enum.uniq(msg_id ++ ref_ids ++ update_ids)
  end

  defp sanitize(list) when is_list(list), do: Enum.map(list, &sanitize/1)

  defp sanitize(%{"params" => %{} = params} = decoded),
    do: %{decoded | "params" => sanitize_params(params)}

  defp sanitize(decoded), do: decoded

  defp sanitize_params(%{} = params) do
    params
    |> Ownership.sanitize_params()
    |> sanitize_send_message()
  end

  defp sanitize_send_message(%{"sendMessage" => %{} = send_msg} = params),
    do: %{params | "sendMessage" => scrub_send_message(send_msg)}

  defp sanitize_send_message(params), do: params

  defp scrub_send_message(%{} = map) do
    map
    |> Ownership.sanitize_params()
    |> Map.new(fn
      {"metadata", %{} = meta} -> {"metadata", Map.drop(meta, @reserved_metadata_keys)}
      {"sendMessage", %{} = nested} -> {"sendMessage", scrub_send_message(nested)}
      {k, %{} = v} -> {k, scrub_send_message(v)}
      {k, v} when is_list(v) -> {k, Enum.map(v, &scrub_send_message/1)}
      {k, v} -> {k, v}
    end)
  end

  defp scrub_send_message(list) when is_list(list), do: Enum.map(list, &scrub_send_message/1)
  defp scrub_send_message(other), do: other

  # The vendored plug echoes the verified identity (`task.metadata["a2a.auth"]`,
  # which can carry the raw credential) in every task it returns.
  defp strip_response(%{status: 200, resp_body: body} = conn) when not is_nil(body) do
    with {:ok, %{"result" => result} = decoded} <- Jason.decode(IO.iodata_to_binary(body)),
         {:changed, stripped} <- strip_if_changed(result) do
      body = AshA2A.Protocol.DowngradeWire.body(conn, %{decoded | "result" => stripped})
      %{conn | resp_body: Jason.encode!(body)}
    else
      :unchanged -> conn
      {:ok, _non_result} -> conn
      {:error, %Jason.DecodeError{}} -> conn
    end
  end

  defp strip_response(conn), do: conn

  defp strip_if_changed(result) do
    stripped = strip_result(result)
    if stripped != result, do: {:changed, stripped}, else: :unchanged
  end

  defp strip_result(%{"task" => %{} = task} = r), do: %{r | "task" => Ownership.strip_wire(task)}

  defp strip_result(%{"message" => %{} = msg} = r),
    do: %{r | "message" => Ownership.strip_wire(msg)}

  defp strip_result(%{"tasks" => tasks} = r) when is_list(tasks),
    do: %{r | "tasks" => Enum.map(tasks, &Ownership.strip_wire/1)}

  defp strip_result(%{"id" => _, "status" => _} = task), do: Ownership.strip_wire(task)
  defp strip_result(other), do: other

  defp transport?(opts), do: A2ATransport.running?(opts.transport)
  defp push_enabled?(opts), do: opts.push_notifications and transport?(opts)

  defp push_opts(opts), do: TaskEvents.push_opts(opts.transport)

  defp ctx(conn, opts),
    do: %{
      agent: opts.a2a.agent,
      transport: opts.transport,
      push_opts: push_opts(opts),
      principal: Ownership.caller(conn),
      a2a_version: AshA2A.Protocol.DowngradeWire.version(conn)
    }

  defp advertise(opts) do
    # Capability facts derived from this plug's own configuration, layered over
    # the card's capabilities by AshA2A.Protocol.Plug (`:capability_overrides`):
    #   * pushNotifications is advertised only when push is actually served;
    #   * extendedAgentCard tracks the `:extended_card` provider BOTH ways, so a
    #     card never claims an extended card the plug would answer -32007 for.
    caps =
      %{extended_agent_card: opts.extended_card != nil}
      |> then(&if(push_enabled?(opts), do: Map.put(&1, :push_notifications, true), else: &1))

    %{opts.a2a | capability_overrides: Map.merge(opts.a2a.capability_overrides, caps)}
  end

  # Same 3-layer metadata merge and auth propagation as AshA2A.Protocol.Plug.
  defp resolved_metadata(conn, opts) do
    overrides = Map.get(conn.private, :a2a, %{})
    base = opts.a2a.metadata
    base = if m = Map.get(overrides, :metadata), do: Map.merge(base, m), else: base
    if auth = Map.get(overrides, :auth), do: Map.put(base, "a2a.auth", auth), else: base
  end

  # `configuration.ifGenerationMatch` (v1.1, an int64: a number or a decimal
  # string), so the streaming send enforces it like the blocking one.
  # Present-but-malformed is REFUSED (`:error`), never coerced to "no guard".
  @max_int64 9_223_372_036_854_775_807

  defp if_generation_match(%{"configuration" => %{"ifGenerationMatch" => value}}) do
    case value do
      nil -> {:ok, nil}
      n when is_integer(n) and n >= 0 and n <= @max_int64 -> {:ok, n}
      s when is_binary(s) -> parse_generation(Integer.parse(s))
      _ -> :error
    end
  end

  defp if_generation_match(_params), do: {:ok, nil}

  defp parse_generation({n, ""}) when n >= 0 and n <= @max_int64, do: {:ok, n}
  defp parse_generation(_other), do: :error

  defp call_opts(params, metadata) do
    case if_generation_match(params) do
      {:ok, generation} -> {:ok, build_call_opts(params, metadata, generation)}
      :error -> {:error, Error.invalid_params("\"ifGenerationMatch\" must be a non-negative integer")}
    end
  end

  defp build_call_opts(params, metadata, generation) do
    metadata =
      if is_map(params["metadata"]) do
        client =
          Map.drop(
            params["metadata"],
            ["a2a.auth", AshA2A.Transport.Runtime.owner_key(), "ash_a2a.tenant", "a2a.tenant"]
          )

        Map.merge(metadata, client)
      else
        metadata
      end

    []
    |> put_some(:task_id, params["id"])
    |> put_some(:context_id, params["contextId"])
    |> put_some(:if_generation_match, generation)
    |> put_some(:metadata, if(metadata == %{}, do: nil, else: metadata))
  end

  defp put_some(opts, _key, nil), do: opts
  defp put_some(opts, key, value), do: [{key, value} | opts]

  defp put_fallback(opts, key, value),
    do: if(Keyword.has_key?(opts, key), do: opts, else: put_some(opts, key, value))

  defp read_json(%{body_params: %Plug.Conn.Unfetched{}} = conn, opts) do
    case read_body(conn, length: opts.max_body_bytes) do
      {:ok, body, conn} ->
        case AshA2A.Protocol.JSONGuard.decode(body) do
          {:ok, decoded} -> {:ok, decoded, conn}
          {:error, _} -> {:error, Error.parse_error(), conn}
        end

      {:more, _partial, conn} ->
        {:error, Error.invalid_request("Body too large"), conn}

      {:error, _reason} ->
        # A client that disconnects mid-upload is a malformed request, not a
        # server fault.
        {:error, Error.parse_error(), conn}
    end
  end

  defp read_json(%{body_params: params} = conn, _opts), do: {:ok, params, conn}

  defp send_json(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(AshA2A.Protocol.DowngradeWire.body(conn, body)))
    |> halt()
  end

  defp attach_inline_push(task_id, push_config, conn, opts) do
    case PushConfigRPC.attach_inline(task_id, push_config, ctx(conn, opts)) do
      {:ok, _stored} ->
        :ok

      {:error, reason} ->
        _ = AshA2A.Transport.SafeError.internal(:push_attach_failed, reason)
        :ok
    end
  end

  defp authorize_list_tasks(tasks, conn, req, opts) do
    case opts.a2a.authorize_task do
      :allow_all ->
        {:ok, tasks}

      deny when deny in [nil, :deny] ->
        {:ok, []}

      auth ->
        params = if is_map(req.params), do: req.params, else: %{}
        context = %{metadata: resolved_metadata(conn, opts), params: params}

        Enum.reduce_while(tasks, {:ok, []}, fn task, {:ok, acc} ->
          case guarded_list_authorize(auth, :list, task, context) do
            :ok -> {:cont, {:ok, [task | acc]}}
            :deny -> {:cont, {:ok, acc}}
            {:crash, error} -> {:halt, {:error, error}}
          end
        end)
        |> case do
          {:ok, acc} -> {:ok, Enum.reverse(acc)}
          {:error, _} = err -> err
        end
    end
  end

  defp guarded_list_authorize(auth, operation, task, context) do
    outcome =
      case auth do
        fun when is_function(fun, 3) -> fun.(operation, task, context)
        fun when is_function(fun, 2) -> fun.(operation, task)
        {m, f} when is_atom(m) and is_atom(f) -> apply(m, f, [operation, task, context])
        _other -> :denied
      end

    case outcome do
      ok when ok in [:ok, true] -> :ok
      {:ok, _} -> :ok
      _deny -> :deny
    end
  rescue
    e -> {:crash, authorizer_crash_error({:authorizer_raise, e}, __STACKTRACE__)}
  catch
    :exit, reason -> {:crash, authorizer_crash_error({:authorizer_exit, reason}, __STACKTRACE__)}
    :throw, value -> {:crash, authorizer_crash_error({:authorizer_throw, value}, __STACKTRACE__)}
  end

  defp authorizer_crash_error(reason, stacktrace) do
    %{ref: ref} = AshA2A.Transport.SafeError.internal(:internal_error, reason, stacktrace)
    Error.internal_error(%{"code" => "internal_error", "ref" => ref})
  end

  # -- Genesis 0xE845..0xE847 opt-in guards -----------------------------------

  defp maybe_check_a2a_guard(conn, req, opts) do
    a2a_private = private_a2a(conn)
    meta = resolved_metadata(conn, opts)
    params = if is_map(req.params), do: req.params, else: %{}

    attestation =
      extract_opt_in_value(a2a_private, meta, params, [
        :peer_attestation,
        "peer_attestation",
        "peerAttestation",
        :a2a_guard,
        "a2a_guard"
      ])

    if opts.require_a2a_guard or not is_nil(attestation) do
      guard_opts =
        case Map.get(a2a_private, :a2a_guard_opts) do
          list when is_list(list) -> list
          _ -> []
        end

      case Ingress.check_a2a_guard(
             normalize_a2a_attestation(attestation),
             opts.min_a2a_guard_version,
             guard_opts
           ) do
        :ok ->
          :ok

        {:error, :"0xE846"} ->
          {:error,
           Error.invalid_request(%{
             "code" => "0xE846",
             "detail" => "peer attestation or protocol version refused"
           })}
      end
    else
      :ok
    end
  end

  defp maybe_check_quarantine_obs(conn, req, opts) do
    a2a_private = private_a2a(conn)
    meta = resolved_metadata(conn, opts)
    params = if is_map(req.params), do: req.params, else: %{}

    obs =
      extract_opt_in_value(a2a_private, meta, params, [
        :quarantine_obs,
        "quarantine_obs",
        "quarantineObs"
      ]) ||
        extract_send_message_obs(params)

    if opts.require_quarantine_obs or not is_nil(obs) do
      case Ingress.check_quarantine_obs(normalize_quarantine_obs(obs)) do
        :ok ->
          :ok

        {:error, :"0xE845"} ->
          {:error,
           Error.invalid_params(%{
             "code" => "0xE845",
             "detail" => "quarantine observation refused"
           })}
      end
    else
      :ok
    end
  end

  defp maybe_check_affordance(conn, req, opts, task, operation) do
    a2a_private = private_a2a(conn)
    meta = resolved_metadata(conn, opts)
    params = if is_map(req.params), do: req.params, else: %{}

    pinned_affordances =
      opts.pinned_affordances ||
        extract_opt_in_value(a2a_private, meta, params, [
          :pinned_affordances,
          "pinned_affordances",
          "pinnedAffordances"
        ])

    affordance =
      extract_opt_in_value(a2a_private, meta, params, [:affordance, "affordance"])

    state = task_state(task)

    with :ok <- check_pinned_affordances(pinned_affordances, affordance, req.method, operation, state),
         :ok <- check_explicit_affordance(affordance, pinned_affordances, req.method, state) do
      :ok
    else
      {:error, :"0xE847"} ->
        {:error,
         Error.invalid_params(%{
           "code" => "0xE847",
           "detail" => "affordance divergence or post-terminal task state"
         })}
    end
  end

  defp check_pinned_affordances(nil, _affordance, _method, _operation, _state), do: :ok

  defp check_pinned_affordances(pinned_affordances, affordance, method, operation, state) do
    action =
      case affordance_action(affordance) do
        nil ->
          cond do
            is_map(pinned_affordances) and Map.has_key?(pinned_affordances, method) -> method
            is_map(pinned_affordances) and is_atom(operation) and not is_nil(operation) and
                Map.has_key?(pinned_affordances, operation) -> operation
            true -> method
          end

        explicit_action ->
          explicit_action
      end

    Ingress.check_affordance(pinned_affordances, %{action: action, task_state: state})
  end

  defp check_explicit_affordance(nil, _pinned_affordances, _method, _state), do: :ok

  defp check_explicit_affordance(%{pinned: pinned, presented: presented}, _pa, _method, state),
    do: Ingress.check_affordance(pinned, %{presented: presented, task_state: state})

  defp check_explicit_affordance(
         %{"pinned" => pinned, "presented" => presented},
         _pa,
         _method,
         state
       ),
       do: Ingress.check_affordance(pinned, %{presented: presented, task_state: state})

  defp check_explicit_affordance(
         %{pinned_affordances: pa} = aff,
         _pinned_affordances,
         method,
         state
       ) do
    Ingress.check_affordance(pa, %{action: Map.get(aff, :action, method), task_state: state})
  end

  defp check_explicit_affordance(
         %{"pinned_affordances" => pa} = aff,
         _pinned_affordances,
         method,
         state
       ) do
    Ingress.check_affordance(pa, %{action: Map.get(aff, "action", method), task_state: state})
  end

  defp check_explicit_affordance(%{action: _}, pa, _method, _state) when not is_nil(pa), do: :ok

  defp check_explicit_affordance(%{"action" => _}, pa, _method, _state) when not is_nil(pa),
    do: :ok

  defp check_explicit_affordance({pinned, presented}, _pa, _method, state),
    do: Ingress.check_affordance(pinned, %{presented: presented, task_state: state})

  defp check_explicit_affordance(other, _pa, _method, state),
    do: Ingress.check_affordance(other, %{task_state: state})

  defp affordance_action(%{action: action}), do: action
  defp affordance_action(%{"action" => action}), do: action
  defp affordance_action(_), do: nil

  defp task_state(%{status: %{state: state}}) when is_atom(state), do: state
  defp task_state(_), do: nil

  defp private_a2a(conn) do
    case Map.get(conn.private, :a2a) do
      %{} = a2a -> a2a
      _ -> %{}
    end
  end

  defp extract_opt_in_value(a2a_private, meta, params, keys) do
    params_meta = if is_map(params["metadata"]), do: params["metadata"], else: %{}
    first_present([a2a_private, meta, params, params_meta], keys)
  end

  defp extract_send_message_obs(%{"sendMessage" => %{} = send_msg}) do
    params_meta = if is_map(send_msg["metadata"]), do: send_msg["metadata"], else: %{}
    first_present([send_msg, params_meta], ["quarantine_obs", "quarantineObs"])
  end

  defp extract_send_message_obs(_params), do: nil

  defp first_present([], _keys), do: nil

  defp first_present([source | rest], keys) do
    case fetch_any(source, keys) do
      {:ok, val} when not is_nil(val) -> val
      _ -> first_present(rest, keys)
    end
  end

  defp normalize_a2a_attestation(%{} = map) do
    %{}
    |> put_normalized_key(map, :peer_id, ["peer_id", "peerId"])
    |> put_normalized_key(map, :attested, ["attested"])
    |> put_normalized_key(map, :attestation_digest, ["attestation_digest", "attestationDigest"])
    |> put_normalized_key(map, :protocol_version, ["protocol_version", "protocolVersion"])
    |> put_normalized_key(map, :ttl_ms, ["ttl_ms", "ttlMs"])
    |> put_normalized_key(map, :expires_at_ms, ["expires_at_ms", "expiresAtMs"])
  end

  defp normalize_a2a_attestation(other), do: other

  defp normalize_quarantine_obs(%{} = map) do
    %{}
    |> put_normalized_key(map, :verified, ["verified"])
    |> put_normalized_key(map, :quarantine_status, ["quarantine_status", "quarantineStatus"])
    |> put_normalized_key(map, :digest, ["digest"])
    |> put_normalized_key(map, :payload, ["payload"])
    |> normalize_quarantine_status_field()
  end

  defp normalize_quarantine_obs(other), do: other

  defp normalize_quarantine_status_field(%{quarantine_status: "admitted"} = obs),
    do: %{obs | quarantine_status: :admitted}

  defp normalize_quarantine_status_field(obs), do: obs

  defp put_normalized_key(acc, source, atom_key, string_keys) do
    case fetch_any(source, [atom_key | string_keys]) do
      {:ok, val} -> Map.put(acc, atom_key, val)
      :error -> acc
    end
  end

  defp fetch_any(source, [key | rest]) when is_map(source) do
    case Map.fetch(source, key) do
      {:ok, val} -> {:ok, val}
      :error -> fetch_any(source, rest)
    end
  end

  defp fetch_any(_source, _keys), do: :error
end
