# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Mcp.Server do
  @moduledoc """
  Pure MCP (JSON-RPC 2.0) server over the AshA2A capability index. No I/O:
  transports (`AshA2A.Mcp.Stdio`, `AshA2A.Mcp.Plug`) carry the bytes.

  Negotiates `2025-11-25`, `2025-06-18` and `2025-03-26`.

  `tools/call` calls `AshA2A.Protocol.call/3` on the agent process, the same
  call `AshA2A.Transport.Plug` makes, with the skill named in message metadata
  and the arguments as one data part. An optional `taskId` argument resumes a
  task (for example one in `input-required`). Identity comes from `ctx` only;
  the keys `a2a.auth`, `a2a.owner`, `a2a.tenant`, `ash_a2a.owner`,
  `ash_a2a.tenant` are stripped from client arguments. A refusal or error is a
  result with `isError: true` carrying the refusal code; JSON-RPC errors are
  for protocol faults.

  ## Context

    * `:domain` - domain module or list of domains
    * `:agent` - agent process/name; default is the first per-agent mount of the domain
    * `:principal` - transport-verified identity (`nil` is anonymous)
    * `:auth` - transport-verified auth map, forwarded as `"a2a.auth"` metadata
    * `:notify` - `(map -> :ok)` for server-to-client notifications
  """

  alias AshA2A.CommandBus
  alias AshA2A.Genesis.Ingress
  alias AshA2A.Mcp.Schema
  alias AshA2A.Protocol
  alias AshA2A.Protocol.{Message, Part}
  alias AshA2A.Semantic.Refusal
  alias AshA2A.Transport.{Principal, SafeError}

  @latest "2025-11-25"
  @supported [@latest, "2025-06-18", "2025-03-26"]
  @stateless "2026-07-28"
  @pv "io.modelcontextprotocol/protocolVersion"
  @caps "io.modelcontextprotocol/clientCapabilities"
  @server_info "io.modelcontextprotocol/serverInfo"
  @page_size 50
  @forbidden_keys ["a2a.auth", "a2a.owner", "a2a.tenant", "ash_a2a.owner", "ash_a2a.tenant"]
  @ambient_session_keys ["session_id", "session_state", "session", "ambient_session"]
  @zero_sha256_hex String.duplicate("0", 64)

  @type session :: %{
          initialized: boolean(),
          ready: boolean(),
          protocol_version: String.t() | nil
        }
  @type ctx :: %{
          required(:domain) => module() | [module()],
          optional(:principal) => term(),
          optional(:agent) => GenServer.server(),
          optional(:auth) => map(),
          optional(:notify) => (map() -> :ok)
        }

  @doc "The latest MCP revision implemented."
  @spec protocol_version() :: String.t()
  def protocol_version, do: @latest

  @doc "The MCP revisions negotiated."
  @spec supported_versions() :: [String.t()]
  def supported_versions, do: @supported

  @doc "Revisions accepted per request via `_meta` (stateless era plus the legacy set)."
  @spec stateless_versions() :: [String.t()]
  def stateless_versions, do: [@stateless | @supported]

  @doc "A session that has not been initialized."
  @spec new_session() :: session()
  def new_session, do: %{initialized: false, ready: false, protocol_version: nil}

  @doc "Reply to bytes that are not JSON (-32700)."
  @spec parse_error() :: map()
  def parse_error, do: error(nil, -32_700, "the message is not JSON")

  @doc "Reply to a message refused before `handle/3` (-32600)."
  @spec invalid_request(String.t()) :: map()
  def invalid_request(reason), do: error(nil, -32_600, reason)

  @doc "Reply to a request whose handler crashed (-32603)."
  @spec internal_error(String.t() | integer() | nil, String.t()) :: map()
  def internal_error(id, reason), do: error(id, -32_603, "internal error: " <> reason)

  @doc """
  Handles one decoded JSON-RPC message. Answers `{reply, session}`; `reply` is
  `nil` for notifications.
  """
  @spec handle(term(), session(), ctx()) :: {map() | nil, session()}
  def handle(batch, session, _ctx) when is_list(batch),
    do: {error(nil, -32_600, "JSON-RPC batches are not supported"), session}

  def handle(%{"jsonrpc" => "2.0", "method" => method} = message, session, ctx)
      when is_binary(method) do
    params =
      case Map.fetch(message, "params") do
        :error -> %{}
        {:ok, nil} -> %{}
        {:ok, v} -> v
      end

    case Map.fetch(message, "id") do
      {:ok, id} when is_binary(id) or is_integer(id) ->
        if is_map(params),
          do: request(method, params, id, session, ctx),
          else: {error(id, -32_602, "params must be an object"), session}

      {:ok, _other} ->
        {error(nil, -32_600, "the request id must be a string or an integer"), session}

      :error ->
        {nil, notification(method, session)}
    end
  end

  def handle(%{"jsonrpc" => "2.0", "id" => _} = message, session, _ctx)
      when is_map_key(message, "result") or is_map_key(message, "error"),
      do: {nil, session}

  def handle(message, session, _ctx) do
    id = if is_map(message), do: Map.get(message, "id")
    id = if is_binary(id) or is_integer(id), do: id
    {error(id, -32_600, "not a JSON-RPC 2.0 request"), session}
  end

  defp notification("notifications/initialized", %{initialized: true} = session),
    do: %{session | ready: true}

  defp notification(_method, session), do: session

  defp request("initialize", params, id, session, ctx) do
    meta = if is_map(params["_meta"]), do: params["_meta"], else: %{}

    cond do
      meta[@pv] == @stateless ->
        {error(id, -32_600, "0xE841: initialize forbidden in stateless MCP"), session}

      Ingress.check_mcp_stateless(stateless_envelope(params, meta, ctx)) != :ok ->
        {error(id, -32_600, "0xE841: ambient session state forbidden in stateless MCP"), session}

      true ->
        case params["protocolVersion"] do
          requested when is_binary(requested) ->
            version = if requested in @supported, do: requested, else: @latest

            result = %{
              "protocolVersion" => version,
              "capabilities" => %{"tools" => %{"listChanged" => false}},
              "serverInfo" => %{
                "name" => "ash_a2a",
                "version" => to_string(Application.spec(:ash_a2a, :vsn) || "0.0.0")
              }
            }

            {result(id, result), %{session | initialized: true, protocol_version: version}}

          _ ->
            {error(id, -32_602, "initialize needs params.protocolVersion"), session}
        end
    end
  end

  # 2026-07-28 stateless era: a request carrying `_meta[@pv]` is self-describing
  # and needs no session. Requests without it fall through to the legacy clauses.
  defp request(method, %{"_meta" => %{@pv => version} = meta} = params, id, session, ctx)
       when method != "initialize" do
    cond do
      version not in stateless_versions() ->
        data = %{"supported" => stateless_versions(), "requested" => version}
        {error(id, -32_022, "unsupported protocol version", data), session}

      not is_map(meta[@caps]) ->
        {error(id, -32_602, "_meta needs #{@caps}"), session}

      true ->
        case Ingress.check_mcp_stateless(stateless_envelope(params, meta, ctx)) do
          :ok ->
            {stateless(method, Map.put(params, "_meta", Map.delete(meta, @pv)), id, version, ctx),
             session}

          {:error, :"0xE841"} ->
            {error(id, -32_600, "0xE841: ambient session state forbidden in stateless MCP"),
             session}
        end
    end
  end

  defp request("ping", _params, id, session, _ctx), do: {result(id, %{}), session}

  defp request(method, _params, id, %{initialized: false} = session, _ctx),
    do: {error(id, -32_600, "#{method} arrived before initialize"), session}

  defp request("tools/list", params, id, session, ctx) do
    tools = ctx.domain |> Schema.tools() |> Enum.map(&Schema.wire/1)

    case page(tools, params["cursor"]) do
      {:ok, items, next} ->
        body = %{"tools" => items}
        body = if next, do: Map.put(body, "nextCursor", next), else: body
        {result(id, body), session}

      :error ->
        {error(id, -32_602, "invalid cursor"), session}
    end
  end

  defp request("tools/call", params, id, session, ctx) do
    name = params["name"]
    arguments =
      case Map.fetch(params, "arguments") do
        :error -> %{}
        {:ok, nil} -> %{}
        {:ok, v} -> v
      end

    cond do
      not is_binary(name) ->
        {error(id, -32_602, "tools/call needs params.name"), session}

      not is_map(arguments) ->
        {error(id, -32_602, "params.arguments must be an object"), session}

      true ->
        case Schema.lookup(ctx.domain, name) do
          {:ok, tool} ->
            {total_reply(id, call_tool(tool, arguments, params, ctx)), session}

          :error ->
            {error(id, -32_602, "Unknown tool: #{name}"), session}
        end
    end
  end

  defp request(method, _params, id, session, _ctx),
    do: {error(id, -32_601, "Method not found: #{method}"), session}

  defp stateless("server/discover", _params, id, _version, _ctx) do
    result(id, %{
      "resultType" => "complete",
      "supportedVersions" => stateless_versions(),
      "capabilities" => %{"tools" => %{}},
      "ttlMs" => 0,
      "cacheScope" => "private",
      "_meta" => %{
        @server_info => %{
          "name" => "ash_a2a",
          "version" => to_string(Application.spec(:ash_a2a, :vsn) || "0.0.0")
        }
      }
    })
  end

  defp stateless(method, params, id, version, ctx) do
    session = %{initialized: true, ready: true, protocol_version: version}
    {reply, _} = request(method, params, id, session, ctx)

    case reply do
      %{"result" => %{} = res} ->
        extra =
          case method do
            "tools/list" -> %{"resultType" => "complete", "ttlMs" => 0, "cacheScope" => "private"}
            "tools/call" -> %{"resultType" => "complete"}
            _ -> %{}
          end

        %{reply | "result" => Map.merge(extra, res)}

      other ->
        other
    end
  end

  # -- tools/call -----------------------------------------------------------

  # The same call `AshA2A.Transport.Plug.call_agent/3` makes:
  # `AshA2A.Protocol.call(agent, message, opts)`. The agent resolves the skill
  # from `message.metadata[:skill]`; observe skills take its fast path and
  # change/external_do reach `CommandBus` through `Agent.__dispatch__/4`.
  defp call_tool(tool, arguments, params, ctx) do
    {task_id, arguments} = Map.pop(arguments, "taskId")
    input = Map.drop(arguments, @forbidden_keys)
    task_id = if is_binary(task_id) and task_id != "", do: task_id
    meta = if is_map(params["_meta"]), do: params["_meta"], else: %{}

    message =
      struct!(Message.new_user([Part.Data.new(input)]),
        task_id: task_id,
        metadata: %{skill: tool.skill_id}
      )

    outcome =
      with :ok <- enforce_mcp_pin(tool, params, meta, ctx),
           :ok <- enforce_delegation(meta, ctx) do
        dispatch_outcome =
          try do
            Protocol.call(agent(ctx, tool), message, call_opts(ctx, task_id))
          rescue
            e -> {:error, %{code: :internal_error, message: Exception.message(e)}}
          catch
            kind, reason ->
              {:error, SafeError.internal(:internal_error, {kind, reason}, __STACKTRACE__)}
          end

        enforce_task_transition(dispatch_outcome, task_id, ctx)
      end

    outcome
    |> render(tool, ctx)
    |> attach_command_receipt(outcome, tool, message)
  end

  defp stateless_envelope(params, meta, ctx) do
    %{stateless: true}
    |> Map.merge(Map.take(params, @ambient_session_keys))
    |> Map.merge(Map.take(meta, @ambient_session_keys))
    |> put_ctx_ambient_session(ctx)
  end

  defp put_ctx_ambient_session(envelope, ctx) when is_map(ctx) do
    envelope =
      if Map.get(ctx, :ambient_session) do
        Map.put(envelope, :ambient_session, true)
      else
        envelope
      end

    case Map.get(ctx, :ambient_session_id) do
      nil -> envelope
      session_id -> Map.put(envelope, :session_id, session_id)
    end
  end

  defp put_ctx_ambient_session(envelope, _ctx), do: envelope

  defp enforce_mcp_pin(tool, params, meta, ctx) do
    name = tool[:name] || params["name"]

    pinned =
      case Map.get(ctx, :pinned_tools) do
        %{} = pinned_tools -> Map.get(pinned_tools, name)
        _ -> nil
      end || tool[:d_disc]

    client_d_disc = meta["d_disc"]

    if pinned != nil and client_d_disc != nil and client_d_disc != pinned do
      {:error, :"0xE840"}
    else
      d_disc = pinned || client_d_disc

      if d_disc != nil or ctx[:require_mcp_pin] == true or Map.has_key?(meta, "d_exec") do
        d_exec =
          tool[:d_exec] ||
            :crypto.hash(:sha512, :erlang.term_to_binary(Schema.wire(tool), [:deterministic]))
            |> Base.encode16(case: :lower)

        descriptor = %{d_disc: d_disc, d_exec: d_exec}

        if ctx[:require_ni_pin] == true do
          Ingress.check_mcp_pin_ni(descriptor)
        else
          Ingress.check_mcp_pin(descriptor)
        end
      else
        :ok
      end
    end
  end

  defp enforce_delegation(meta, ctx) do
    ctx_edges = ctx[:delegation_edges]
    meta_edges = meta["delegatesTo"]

    cond do
      Map.has_key?(meta, "delegatesTo") and not is_list(meta_edges) ->
        {:error, :"0xE843"}

      not is_nil(ctx_edges) and not is_list(ctx_edges) ->
        {:error, :"0xE843"}

      true ->
        edges =
          ((ctx_edges || []) ++ (meta_edges || []))
          |> normalize_delegation_edges()

        opts =
          case Map.get(ctx, :max_delegation_depth) do
            nil -> []
            max_depth -> [max_depth: max_depth]
          end

        Ingress.check_delegation(edges, opts)
    end
  end

  defp normalize_delegation_edges(edges) when is_list(edges) do
    Enum.map(edges, fn
      {from, to} -> {from, to}
      [from, to] -> {from, to}
      %{"from" => from, "to" => to} -> {from, to}
      other -> other
    end)
  end

  defp normalize_delegation_edges(other), do: other

  defp enforce_task_transition(
         {:ok, %AshA2A.Protocol.Task{status: %{state: to_state}}} = outcome,
         task_id,
         ctx
       ) do
    from_state = Map.get(ctx, :from_state) || if(is_nil(task_id), do: :submitted, else: nil)

    if is_nil(from_state) do
      outcome
    else
      case Ingress.check_task_transition(from_state, to_state) do
        :ok -> outcome
        {:error, :"0xE842"} = refusal -> refusal
      end
    end
  end

  defp enforce_task_transition(outcome, _task_id, _ctx), do: outcome

  # `Agent.__dispatch__/4` routes :change/:external_do through CommandBus, which
  # files the committed `AshA2A.Receipt` in the configured store under
  # `command_id = message.message_id`. The reply carries no receipt, so the
  # evidence is read back from the store: id and fingerprint only, never bytes.
  # An existing "receipt" key (the blob digest) is left untouched.
  defp attach_command_receipt(%{"structuredContent" => %{} = structured} = result, {:ok, _}, tool, message) do
    with true <- Map.get(tool, :consequence) in [:change, :external_do],
         false <- Map.has_key?(structured, "receipt"),
         {:ok, %AshA2A.Receipt{} = receipt} <- fetch_command_receipt(message.message_id) do
      evidence =
        %{"id" => receipt_ref(receipt.receipt_id), "fingerprint" => receipt_ref(receipt.fingerprint)}
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      Map.put(result, "structuredContent", Map.put(structured, "receipt", AshA2A.Json.safe(evidence)))
    else
      false -> result
      true -> result
      :error -> result
    end
  end

  defp attach_command_receipt(result, _outcome, _tool, _message), do: result

  defp fetch_command_receipt(message_id) do
    store = AshA2A.CommandBus.default_store()
    store.fetch(AshA2A.Identity.command(message_id), [])
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp receipt_ref(%AshA2A.Identity{} = identity), do: AshA2A.Identity.external(identity)
  defp receipt_ref(value) when is_binary(value), do: value
  defp receipt_ref(_), do: nil

  # Encoding is total: a reply Jason cannot encode becomes -32603 for this id.
  defp total_reply(id, tool_result) do
    reply = result(id, tool_result)

    case Jason.encode(reply) do
      {:ok, _json} -> reply
      {:error, _} -> internal_error(id, "the reply is not JSON-encodable")
    end
  rescue
    _ -> internal_error(id, "the reply is not JSON-encodable")
  end

  # Options as `Transport.Plug.call_opts/3` builds them: principal and task id
  # from the transport/message only; the verified auth rides as "a2a.auth".
  defp call_opts(ctx, task_id) do
    principal = Map.get(ctx, :principal)
    auth = Map.get(ctx, :auth)

    []
    |> put_opt(:task_id, task_id)
    |> put_opt(:metadata, auth && %{"a2a.auth" => auth})
    |> put_opt(:principal, principal && Principal.scope(Principal.key(principal), nil))
  end

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, key, value), do: [{key, value} | opts]

  # The agent process: `ctx.agent`, else the first per-agent mount of the
  # tool's domain (`AshA2A.Domain.Info.mounts/1`), else the domain itself.
  defp agent(%{agent: agent}, _tool) when not is_nil(agent), do: agent

  defp agent(_ctx, %{domain: domain}) do
    domain
    |> AshA2A.Domain.Info.mounts()
    |> Enum.find_value(domain, &(&1.agent))
  end

  defp render({:ok, %Message{} = reply}, _tool, _ctx) do
    text = Message.text(reply) || ""
    structured = %{"message" => text, "messageId" => reply.message_id}
    ok_result(text, structured)
  end

  defp render({:ok, %AshA2A.Protocol.Task{} = task}, _tool, ctx) do
    state = wire_state(task.status && task.status.state)
    prompt = status_text(task)
    artifacts = artifact_values(task)

    structured = %{"taskId" => task.id, "state" => state}

    structured =
      if artifacts == [],
        do: structured,
        else: Map.put(structured, "artifacts", AshA2A.Json.safe(artifacts))

    blobs = blob_entries(task)

    cond do
      blobs != [] and state not in ["failed", "rejected"] ->
        blob_result(blobs, structured, ctx)

      state == "input-required" ->
        ok_result(prompt, structured)

      state in ["failed", "rejected"] ->
        # Blob metadata only (no bytes) so failed tasks still surface what was produced.
        structured =
          if blobs == [],
            do: structured,
            else: Map.put(structured, "blobs", Enum.map(blobs, &blob_meta/1))

        %{
          "content" => [%{"type" => "text", "text" => safe_json(Map.put(structured, "message", prompt))}],
          "structuredContent" => AshA2A.Json.safe(structured),
          "isError" => true
        }

      true ->
        ok_result(safe_json(Map.put(structured, "message", prompt)), structured)
    end
  end

  defp render({:error, reason}, _tool, _ctx), do: render_error(reason)

  defp render(other, _tool, _ctx),
    do: render_error(SafeError.internal(:unexpected_result, other, []))

  # -- blobs ----------------------------------------------------------------

  # Every inline-bytes file part of the task's artifacts: {bytes, mime, name}.
  defp blob_entries(%{artifacts: artifacts}) when is_list(artifacts) do
    for artifact <- artifacts,
        %Part.File{file: %{bytes: bytes} = file} <- Map.get(artifact, :parts, []) || [],
        is_binary(bytes) do
      {bytes, file.mime_type || "application/octet-stream", file.name}
    end
  end

  defp blob_entries(_), do: []

  defp blob_meta({bytes, mime, name}) do
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    %{
      "uri" => "ash-a2a://blob/" <> sha,
      "mimeType" => mime,
      "size" => byte_size(bytes),
      "sha256" => sha,
      "name" => name
    }
  end

  # Bytes become base64 exactly once, here, inside an MCP embedded-resource
  # block. structuredContent carries metadata and the receipt, never the bytes.
  # `:max_inline_blob_bytes` (default 8 MiB) caps one blob and
  # `:max_inline_total_bytes` (default 16 MiB) one reply; ctx keys override
  # the `:ash_a2a` application env. Over the cap: `resource_link` + truncated.
  defp blob_result(blobs, structured, ctx) do
    per = limit(ctx, :max_inline_blob_bytes, 8 * 1_048_576)
    total_cap = limit(ctx, :max_inline_total_bytes, 16 * 1_048_576)

    {items, metas, _inlined} =
      Enum.reduce(blobs, {[], [], 0}, fn {bytes, mime, name}, {items, metas, used} ->
        size = byte_size(bytes)
        sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
        uri = "ash-a2a://blob/" <> sha
        meta = %{"uri" => uri, "mimeType" => mime, "size" => size, "sha256" => sha, "name" => name}

        cond do
          size > per -> :per_blob_cap
          used + size > total_cap -> :total_cap
          true -> nil
        end
        |> case do
          nil ->
            item = %{
              "type" => "resource",
              "resource" => %{"uri" => uri, "mimeType" => mime, "blob" => Base.encode64(bytes)}
            }

            {[item | items], [meta | metas], used + size}

          reason ->
            item = %{
              "type" => "resource_link",
              "uri" => uri,
              "mimeType" => mime,
              "name" => name || sha
            }

            meta =
              meta
              |> Map.put("truncated", true)
              |> Map.put("truncated_reason", Atom.to_string(reason))

            {[item | items], [meta | metas], used}
        end
      end)

    items = Enum.reverse(items)
    metas = Enum.reverse(metas)
    [first | _] = blobs
    receipt = :crypto.hash(:sha256, elem(first, 0)) |> Base.encode16(case: :lower)

    summary = %{
      "count" => length(metas),
      "total_bytes" => Enum.sum(Enum.map(metas, & &1["size"])),
      "sha256s" => Enum.map(metas, & &1["sha256"])
    }

    structured =
      structured
      |> Map.put("blobs", metas)
      |> Map.put("receipt", receipt)
      |> then(fn s ->
        case loup_receipt(elem(first, 2)) do
          nil -> s
          hex -> Map.put(s, "_receipt", hex)
        end
      end)
      |> then(fn s ->
        if Enum.any?(metas, & &1["truncated"]) do
          s
          |> Map.put("truncated", true)
          |> Map.put(
            "truncated_reason",
            "inline cap exceeded; resource_link URIs (ash-a2a://blob/<sha256>) are not resolvable in v1, bytes are not retrievable"
          )
        else
          s
        end
      end)

    %{
      "content" => [%{"type" => "text", "text" => safe_json(summary)} | items],
      "structuredContent" => AshA2A.Json.safe(structured),
      "isError" => false
    }
  end

  defp limit(ctx, key, default) do
    case Map.get(ctx, key, Application.get_env(:ash_a2a, key, default)) do
      n when is_integer(n) and n >= 0 -> n
      _ -> default
    end
  end

  defp loup_receipt("loup-receipt:" <> hex) when byte_size(hex) == 64 do
    if hex != @zero_sha256_hex and Regex.match?(~r/\A[0-9a-f]{64}\z/, hex), do: hex
  end
  defp loup_receipt(_), do: nil

  defp ok_result(text, structured) do
    %{
      "content" => [%{"type" => "text", "text" => text}],
      "structuredContent" => AshA2A.Json.safe(structured),
      "isError" => false
    }
  end

  defp wire_state(nil), do: "unknown"
  defp wire_state(state), do: state |> to_string() |> String.replace("_", "-")

  defp status_text(%{status: %{message: %Message{} = m}}), do: Message.text(m) || ""
  defp status_text(_task), do: ""

  defp artifact_values(%{artifacts: artifacts}) when is_list(artifacts) do
    for artifact <- artifacts,
        part <- Map.get(artifact, :parts, []),
        value = part_value(part),
        value != nil,
        do: value
  end

  defp artifact_values(_), do: []

  defp part_value(%Part.Text{text: text}), do: text
  defp part_value(%Part.Data{data: data}), do: data
  defp part_value(_), do: nil

  defp safe_json(term) do
    case term |> AshA2A.Json.safe() |> Jason.encode() do
      {:ok, json} ->
        json

      {:error, reason} ->
        %{ref: ref} = SafeError.internal(:json_encode_failed, reason, [])
        Jason.encode!(%{"error" => "json_encode_failed", "ref" => ref})
    end
  end

  defp render_error(reason) do
    code = refusal_code(reason)
    classes = CommandBus.__sa2a_refusal_codes__()
    atom = atom_code(reason)

    body = %{"code" => code, "detail" => safe_detail(reason, code)}

    class =
      case Map.fetch(classes, atom) do
        {:ok, class} ->
          class

        :error ->
          if is_atom(atom) and not is_nil(atom) do
            case Refusal.classify(atom) do
              :blocked_unknown -> nil
              classified -> classified
            end
          end
      end

    body = if class, do: Map.put(body, "class", to_string(class)), else: body

    %{"content" => [%{"type" => "text", "text" => safe_json(body)}], "isError" => true}
  end

  defp safe_detail(reason, code) do
    case SafeError.redact(reason) do
      detail when is_atom(detail) ->
        Atom.to_string(detail)

      detail when is_binary(detail) ->
        detail

      %{code: c, ref: ref} when (is_atom(c) or is_binary(c)) and is_binary(ref) ->
        "#{c} (ref=#{ref})"

      %{code: c} when is_atom(c) or is_binary(c) ->
        to_string(c)

      {tag, sub} when is_atom(tag) and is_atom(sub) ->
        "#{tag}: #{sub}"

      tuple when is_tuple(tuple) and tuple_size(tuple) > 0 and is_atom(elem(tuple, 0)) ->
        Atom.to_string(elem(tuple, 0))

      _other ->
        code
    end
  end

  @doc """
  Best-effort cancel of the A2A task behind an in-flight `tools/call` message.
  Verifies caller ownership via `{:ash_a2a_get_task, principal, task_id}` and
  enforces `Ingress.check_task_transition(task.status.state, :canceled)` before
  forwarding `{:cancel, task_id}` to the agent. Answers `:skip` when the call
  carries no task id (a new task's id is unknown until it replies). Never raises.
  """
  @spec cancel_call(term(), ctx()) :: :ok | :skip | {:error, term()}
  def cancel_call(%{"params" => %{"name" => name, "arguments" => %{"taskId" => task_id}}}, ctx)
      when is_binary(name) and is_binary(task_id) and task_id != "" and is_map(ctx) do
    principal = Principal.key(Map.get(ctx, :principal))

    with {:ok, tool} <- Schema.lookup(ctx.domain, name),
         target_agent = agent(ctx, tool),
         {:ok, %{status: %{state: task_state}}} <-
           Protocol.safe_call(target_agent, {:ash_a2a_get_task, principal, task_id}, 5_000),
         :ok <- Ingress.check_task_transition(task_state, :canceled) do
      Protocol.safe_call(target_agent, {:cancel, task_id}, 5_000)
    else
      :error -> :skip
      {:ok, _malformed_task} -> {:error, :"0xE842"}
      {:error, _reason} = error -> error
    end
  catch
    _kind, _reason -> :skip
  end

  def cancel_call(_message, _ctx), do: :skip

  defp atom_code(%{code: code}) when is_atom(code), do: code
  defp atom_code(code) when is_atom(code), do: code
  defp atom_code(_), do: nil

  defp refusal_code(%{code: code}) when is_atom(code) or is_binary(code), do: to_string(code)
  defp refusal_code(code) when is_atom(code), do: to_string(code)
  defp refusal_code(_), do: "error"

  # -- paging ---------------------------------------------------------------

  defp page(items, nil), do: slice(items, 0)

  defp page(items, cursor) when is_binary(cursor) do
    with {:ok, bin} <- Base.url_decode64(cursor, padding: false),
         {offset, ""} when offset >= 0 <- Integer.parse(bin) do
      slice(items, offset)
    else
      :error ->
        :error

      {offset, rest}
      when is_integer(offset) and is_binary(rest) and (offset < 0 or rest != "") ->
        :error
    end
  end

  defp page(_items, _cursor), do: :error

  defp slice(items, offset) do
    chunk = items |> Enum.drop(offset) |> Enum.take(@page_size)
    next = offset + @page_size

    cursor =
      if next < length(items), do: Base.url_encode64(Integer.to_string(next), padding: false)

    {:ok, chunk, cursor}
  end

  defp result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp error(id, code, message, data \\ nil) do
    err = %{"code" => code, "message" => message}
    err = if data, do: Map.put(err, "data", data), else: err
    %{"jsonrpc" => "2.0", "id" => id, "error" => err}
  end
end
