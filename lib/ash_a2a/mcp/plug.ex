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
    """

    @behaviour Plug
    import Plug.Conn

    alias AshA2A.Mcp.Server

    @prefix "ashmcp."

    @impl Plug
    def init(opts), do: Keyword.fetch!(opts, :domain) && opts

    @impl Plug
    def call(%Plug.Conn{method: "POST", path_info: path} = conn, opts)
        when path in [["mcp"], []] do
      case read_body(conn) do
        {:ok, body, conn} ->
          case Jason.decode(body) do
            {:ok, message} -> respond(conn, message, opts)
            {:error, _} -> json(conn, 400, Server.parse_error())
          end

        {:more, _partial, conn} ->
          json(conn, 413, Server.invalid_request("the request body exceeds the read limit"))

        {:error, _reason} ->
          json(conn, 400, Server.invalid_request("the request body could not be read"))
      end
    end

    def call(%Plug.Conn{path_info: path} = conn, _opts) when path in [["mcp"], []],
      do: conn |> put_resp_header("allow", "POST") |> send_resp(405, "") |> halt()

    def call(conn, _opts), do: conn |> send_resp(404, "") |> halt()

    @doc "The principal for a conn: the verified auth identity, or `nil`."
    @spec principal(Plug.Conn.t()) :: term()
    def principal(conn) do
      case conn.private |> Map.get(:a2a, %{}) |> Map.get(:auth) do
        %{identity: identity} -> identity
        _ -> nil
      end
    end

    defp respond(conn, message, opts) do
      session = session(conn)

      ctx = %{
        domain: Keyword.fetch!(opts, :domain),
        principal: principal(conn),
        auth: conn.private |> Map.get(:a2a, %{}) |> Map.get(:auth),
        agent: Keyword.get(opts, :agent),
        notify: fn _ -> :ok end
      }

      {reply, session} =
        try do
          Server.handle(message, session, ctx)
        rescue
          e -> {Server.internal_error(request_id(message), Exception.message(e)), session}
        catch
          kind, reason ->
            {Server.internal_error(request_id(message), "#{kind}: #{inspect(reason)}"), session}
        end

      cancel_task(message, ctx)

      conn = if reply, do: put_mcp_session(conn, message, session), else: conn

      case reply do
        nil -> conn |> send_resp(202, "") |> halt()
        reply -> json(conn, 200, reply)
      end
    end

    # HTTP is stateless: no request id maps to an in-flight call, so a
    # `notifications/cancelled` cancels only when it names the call
    # (`params.name` + `params.taskId`, the shape `Server.cancel_call/2` reads).
    defp cancel_task(%{"method" => "notifications/cancelled", "params" => %{"name" => name, "taskId" => task_id}}, ctx)
         when is_binary(name) and is_binary(task_id) do
      Server.cancel_call(
        %{"params" => %{"name" => name, "arguments" => %{"taskId" => task_id}}},
        ctx
      )

      :ok
    end

    defp cancel_task(_message, _ctx), do: :ok

    defp session(conn) do
      with [@prefix <> version | _] <- get_req_header(conn, "mcp-session-id"),
           true <- version in Server.supported_versions() do
        %{initialized: true, ready: true, protocol_version: version}
      else
        _ -> Server.new_session()
      end
    end

    defp put_mcp_session(conn, %{"method" => "initialize"}, %{protocol_version: v}) when is_binary(v),
      do: put_resp_header(conn, "mcp-session-id", @prefix <> v)

    defp put_mcp_session(conn, _message, _session), do: conn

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
