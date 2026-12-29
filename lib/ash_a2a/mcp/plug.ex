# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Plug) do
  defmodule AshA2A.Mcp.Plug do
    @moduledoc """
    Minimal Streamable-HTTP MCP endpoint: `POST /mcp` answers one JSON-RPC
    message with one JSON body; notifications and client responses answer
    `202`. Batches are refused (-32600).

    The principal is `conn.private[:a2a][:auth][:identity]` only; MCP params
    never contribute identity. Mount behind the auth plug that sets
    `conn.private[:a2a][:auth]`.

    HTTP keeps no in-flight table, so `notifications/cancelled` cancels the A2A
    task only when `params` carries `name` and `taskId`; a bare `requestId`
    is accepted (202) and cancels nothing.

    `Mcp-Session-Id` is stateless (a version pin, not a signed token): `initialize` answers a
    `Mcp-Session-Id: ashmcp.<protocolVersion>` header and a later request
    carrying it resumes as an initialized session at that version.

    ## Options

      * `:domain` (required) - domain module or list
      * `:agent` - agent process/name (default: first per-agent mount of the domain)
      * `:allow_anonymous` - boolean; explicit opt-in to unauthenticated requests (default: `false`)
    """

    @behaviour Plug
    import Plug.Conn

    alias AshA2A.Genesis.Ingress
    alias AshA2A.Mcp.Server
    alias AshA2A.Protocol.JSONGuard
    alias AshA2A.Transport.SafeError

    @prefix "ashmcp."
    @default_max_body_bytes 1_000_000
    @default_max_json_depth 64

    @impl Plug
    def init(opts), do: Keyword.fetch!(opts, :domain) && opts

    @impl Plug
    def call(%Plug.Conn{method: "POST", path_info: path} = conn, opts)
        when path in [["mcp"], []] do
      if caller_allowed?(conn, opts) do
        handle_post(conn, opts)
      else
        refuse_unauthenticated(conn)
      end
    end

    def call(%Plug.Conn{path_info: path} = conn, _opts) when path in [["mcp"], []],
      do: conn |> put_resp_header("allow", "POST") |> send_resp(405, "") |> halt()

    def call(conn, _opts), do: conn |> send_resp(404, "") |> halt()

    @doc "The principal for a conn: the verified auth identity, or `nil`."
    @spec principal(Plug.Conn.t()) :: term()
    def principal(conn) do
      case auth(conn) do
        %{identity: identity} -> identity
        _ -> nil
      end
    end

    defp handle_post(conn, opts) do
      max_bytes = Keyword.get(opts, :max_body_bytes, @default_max_body_bytes)
      max_depth = Keyword.get(opts, :max_json_depth, @default_max_json_depth)

      case Plug.Conn.read_body(conn, length: max_bytes) do
        {:ok, body, conn} ->
          case JSONGuard.decode(body, max_depth) do
            {:ok, message} -> respond(conn, message, opts)
            {:error, _} -> json(conn, 400, Server.parse_error())
          end

        {:more, _partial, conn} ->
          json(conn, 413, Server.invalid_request("the request body exceeds the read limit"))

        {:error, _reason} ->
          json(conn, 400, Server.invalid_request("the request body could not be read"))
      end
    end

    defp caller_allowed?(conn, opts) do
      Keyword.get(opts, :allow_anonymous, false) === true or auth_present?(conn)
    end

    defp auth(conn), do: a2a_private(conn, :auth)

    defp a2a_private(conn, key) do
      case Map.get(conn.private, :a2a) do
        %{} = a2a -> Map.get(a2a, key)
        a2a when is_list(a2a) -> Keyword.get(a2a, key)
        _ -> nil
      end
    end

    defp auth_present?(conn) do
      case auth(conn) do
        %{identity: id} when not is_nil(id) -> true
        _ -> false
      end
    end

    defp refuse_unauthenticated(conn) do
      conn
      |> put_resp_header("www-authenticate", ~s(Bearer realm="a2a"))
      |> put_resp_content_type("application/json")
      |> send_resp(401, AshA2A.Protocol.Plug.Auth.unauthenticated_body(:jsonrpc))
      |> halt()
    end

    @optional_ctx_opts [
      :require_mcp_pin,
      :require_ni_pin,
      :pinned_tools,
      :delegation_edges,
      :max_delegation_depth
    ]

    defp respond(conn, message, opts) do
      case check_stateless_session(conn, message) do
        {:error, :"0xE841"} ->
          json(
            conn,
            400,
            Server.invalid_request("0xE841: ambient Mcp-Session-Id forbidden in stateless request")
          )

        :ok ->
          session = session(conn)
          ctx = build_ctx(conn, opts)

          {reply, session} =
            try do
              Server.handle(message, session, ctx)
            rescue
              e ->
                %{ref: ref} = SafeError.internal(:mcp_handler_error, e, __STACKTRACE__)
                {Server.internal_error(request_id(message), "ref=" <> ref), session}
            catch
              kind, reason ->
                %{ref: ref} = SafeError.internal(:mcp_handler_error, {kind, reason}, __STACKTRACE__)
                {Server.internal_error(request_id(message), "ref=" <> ref), session}
            end

          case reply do
            nil ->
              case cancel_task(message, ctx) do
                {:error, :"0xE842"} ->
                  json(
                    conn,
                    400,
                    Server.invalid_request("0xE842: illegal task state transition on cancel")
                  )

                result when result in [:ok, :skip] ->
                  conn |> send_resp(202, "") |> halt()
              end

            reply ->
              conn
              |> put_mcp_session(message, reply, session)
              |> json(200, reply)
          end
      end
    end

    defp check_stateless_session(conn, message) do
      if stateless_meta_request?(message) do
        case get_req_header(conn, "mcp-session-id") do
          [raw | _] -> Ingress.check_mcp_stateless(%{"session_id" => raw, stateless: true})
          [] -> :ok
        end
      else
        :ok
      end
    end

    defp stateless_meta_request?(%{
           "params" => %{"_meta" => %{"io.modelcontextprotocol/protocolVersion" => version}}
         })
         when version not in [nil, false],
         do: true

    defp stateless_meta_request?(_message), do: false

    defp build_ctx(conn, opts) do
      base = %{
        domain: Keyword.fetch!(opts, :domain),
        principal: principal(conn),
        auth: auth(conn),
        agent: Keyword.get(opts, :agent),
        notify: fn _ -> :ok end
      }

      ctx =
        Enum.reduce(@optional_ctx_opts, base, fn key, acc ->
          case Keyword.get(opts, key) do
            nil -> acc
            val -> Map.put(acc, key, val)
          end
        end)

      case a2a_private(conn, :delegation_edges) do
        nil -> ctx
        edges -> Map.put(ctx, :delegation_edges, edges)
      end
    end

    # HTTP is stateless: no request id maps to an in-flight call, so a
    # `notifications/cancelled` cancels only when it names the call
    # (`params.name` + `params.taskId`, the shape `Server.cancel_call/2` reads).
    defp cancel_task(
           %{
             "jsonrpc" => "2.0",
             "method" => "notifications/cancelled",
             "params" => %{"name" => name, "taskId" => task_id}
           } = message,
           ctx
         )
         when not is_map_key(message, "id") and is_binary(name) and is_binary(task_id) and
                task_id != "" do
      Server.cancel_call(
        %{"params" => %{"name" => name, "arguments" => %{"taskId" => task_id}}},
        ctx
      )
    end

    defp cancel_task(_message, _ctx), do: :ok

    defp session(conn) do
      with [@prefix <> version | _] <- get_req_header(conn, "mcp-session-id"),
           true <- version in Server.supported_versions() do
        %{initialized: true, ready: true, protocol_version: version}
      else
        [] -> Server.new_session()
        [_header | _] -> Server.new_session()
        false -> Server.new_session()
      end
    end

    defp put_mcp_session(
           conn,
           %{"method" => "initialize"},
           %{"result" => %{}} = reply,
           %{protocol_version: v}
         )
         when is_binary(v) and not is_map_key(reply, "error"),
         do: put_resp_header(conn, "mcp-session-id", @prefix <> v)

    defp put_mcp_session(conn, _message, _reply, _session), do: conn

    defp json(conn, status, body) do
      {status, payload} = encode(status, body)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, payload)
      |> halt()
    end

    # Never raises: an unencodable reply becomes a 500 JSON-RPC internal error.
    defp encode(status, body) do
      case Jason.encode(body) do
        {:ok, json} -> {status, json}
        {:error, _} -> encode_failure(body)
      end
    rescue
      _ -> encode_failure(body)
    end

    defp encode_failure(body) do
      id = if is_map(body), do: request_id(body)
      {500, Jason.encode!(Server.internal_error(id, "the reply is not JSON-encodable"))}
    end

    defp request_id(%{"id" => id}) when is_binary(id) or is_integer(id), do: id
    defp request_id(_), do: nil
  end
end
