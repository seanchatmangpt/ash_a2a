# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Security.DLPFilter.Plug do
  @moduledoc """
  Bidirectional inline DLP for the A2A HTTP transport.

  Wraps any inner transport plug and runs `AshA2A.Security.DLPFilter` in
  both directions:

    * **inbound** -- reads the JSON-RPC request body, redacts `params`, and
      serves the inner plug the rewritten body through a `Plug.Conn.Adapter`
      shim, so inner body parsing sees pseudonym tokens, never plaintext;
    * **outbound** -- a before-send hook redacts the JSON response body
      (results, artifacts) before it leaves the process.

  Chunked/SSE and `send_file` responses cannot be redacted (the before-send
  hook only sees complete bodies), so they are refused fail-closed with a
  501 `dlp_streaming_refused` error. Query strings are redacted and DELETE
  bodies are inspected like POST bodies.

  ## Usage

      forward "/a2a", AshA2A.Security.DLPFilter.Plug,
        inner: AshA2A.A2ATransport.Plug,
        agent: MyAgent,
        dlp: [key: secret]

  All options except `:inner` and `:dlp` are forwarded to the inner plug.
  `:dlp` opts are `AshA2A.Security.DLPFilter` opts (`:key`, `:phi_patterns`,
  `:entropy_floor`, `:enabled`).
  """

  @behaviour Plug

  import Plug.Conn

  alias AshA2A.Security.DLPFilter
  alias AshA2A.Security.DLPFilter.Plug.Adapter

  @max_nodes 1_000_000
  @max_depth 64
  @read_deadline_ms 30_000

  defmodule Adapter do
    @moduledoc false

    @behaviour Plug.Conn.Adapter

    defmodule StreamingRefused do
      @moduledoc false
      defexception message: "dlp_streaming_refused"
    end

    @doc false
    def init({mod, state}, body), do: {__MODULE__, {mod, state, body, false}}

    @doc false
    def read_req_body({mod, state, :passthrough, sent}, opts) do
      case mod.read_req_body(state, opts) do
        {:ok, data, state} -> {:ok, data, {mod, state, :passthrough, sent}}
        {:more, data, state} -> {:more, data, {mod, state, :passthrough, sent}}
        other -> other
      end
    end

    def read_req_body({mod, state, body, sent} = payload, opts) do
      max_length = Keyword.get(opts, :length, 8_000_000)
      body = IO.iodata_to_binary(body)

      cond do
        sent ->
          {:ok, "", payload}

        body == "" ->
          {:ok, "", {mod, state, "", true}}

        byte_size(body) <= max_length ->
          {:ok, body, {mod, state, "", true}}

        true ->
          part = binary_part(body, 0, max_length)
          rest = binary_part(body, max_length, byte_size(body) - max_length)
          {:more, part, {mod, state, rest, false}}
      end
    end

    @doc false
    def send_resp({mod, state, pending, sent}, status, headers, body) do
      case mod.send_resp(state, status, headers, body) do
        {:ok, sent_body, state2} -> {:ok, sent_body, {mod, state2, pending, sent}}
        other -> other
      end
    end

    @doc false
    def send_file(_payload, _status, _headers, _path, _offset, _length),
      do: raise(StreamingRefused)

    @doc false
    def send_chunked(_payload, _status, _headers), do: raise(StreamingRefused)

    @doc false
    def chunk(_payload, _body), do: raise(StreamingRefused)

    @doc false
    def inform({mod, state, _, _}, status, headers), do: mod.inform(state, status, headers)

    @doc false
    def upgrade(_payload, _protocol, _opts), do: raise(StreamingRefused)

    @doc false
    def push({mod, state, _, _}, path, headers), do: mod.push(state, path, headers)

    @doc false
    def get_peer_data({mod, state, _, _}), do: mod.get_peer_data(state)

    @doc false
    def get_sock_data({mod, state, _, _}), do: mod.get_sock_data(state)

    @doc false
    def get_ssl_data({mod, state, _, _}), do: mod.get_ssl_data(state)

    @doc false
    def get_http_protocol({mod, state, _, _}), do: mod.get_http_protocol(state)
  end

  @impl Plug
  @spec init(keyword()) :: %{inner: {module(), term()}, dlp: keyword()}
  def init(opts) do
    inner = Keyword.fetch!(opts, :inner)
    dlp = Keyword.get(opts, :dlp, [])
    rest = opts |> Keyword.delete(:inner) |> Keyword.delete(:dlp)
    %{inner: {inner, inner.init(rest)}, dlp: dlp}
  end

  @impl Plug
  @spec call(Plug.Conn.t(), %{inner: {module(), term()}, dlp: keyword()}) :: Plug.Conn.t()
  def call(conn, %{inner: {inner_mod, inner_state}, dlp: dlp_opts}) do
    case rewrite_request(conn, dlp_opts) do
      {:ok, rewritten} ->
        try do
          rewritten
          |> register_before_send(fn c -> filter_response(c, dlp_opts) end)
          |> inner_mod.call(inner_state)
        rescue
          # Streaming/file responses bypass the before-send hook; the adapter
          # guard raises before any byte is sent, so refuse fail-closed.
          Adapter.StreamingRefused -> refuse(conn, :dlp_streaming_refused)
        end

      # Fail closed: a body that could not be fully inspected never reaches
      # the inner plug.
      {:error, reason} ->
        refuse(conn, reason)
    end
  end

  # -- inbound ---------------------------------------------------------------

  defp rewrite_request(conn, dlp_opts) do
    conn
    |> rewrite_query(dlp_opts)
    |> rewrite_body(dlp_opts)
  end

  defp rewrite_query(%{query_string: ""} = conn, _dlp_opts), do: conn

  defp rewrite_query(%{query_string: qs} = conn, dlp_opts) do
    redacted_qs =
      try do
        qs
        |> URI.query_decoder()
        |> Enum.map(fn {k, v} ->
          {rk, _} = DLPFilter.redact(k, dlp_opts)
          {rv, _} = DLPFilter.redact(v, dlp_opts)
          {rk, rv}
        end)
        |> URI.encode_query()
      rescue
        ArgumentError ->
          {redacted, _} = DLPFilter.redact_string(qs, dlp_opts)
          redacted
      end

    %{
      conn
      | query_string: redacted_qs,
        query_params: %Plug.Conn.Unfetched{aspect: :query_params},
        params: %Plug.Conn.Unfetched{aspect: :params}
    }
  end

  defp rewrite_body(conn, dlp_opts) do
    case collect_body(conn) do
      {:ok, [], conn} ->
        if match?(%Plug.Conn.Unfetched{}, conn.body_params) do
          {:ok, wrap(conn, "")}
        else
          case encode_body(redact_rpc(conn.body_params, dlp_opts)) do
            {:ok, encoded} -> {:ok, wrap(conn, encoded)}
            {:error, reason} -> {:error, reason}
          end
        end

      {:ok, iodata, conn} ->
        body = IO.iodata_to_binary(iodata)

        with :ok <- prescan_depth(body),
             {:ok, json} <- decode(body),
             :ok <- check_complexity(json),
             {:ok, encoded} <- encode_body(redact_rpc(json, dlp_opts)) do
          {:ok, wrap(conn, encoded)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Fail closed: an unencodable body cannot be safely rewritten.
  defp encode_body(term) do
    {:ok, Jason.encode_to_iodata!(term)}
  rescue
    Jason.EncodeError -> {:error, :dlp_body_not_json}
    Protocol.UndefinedError -> {:error, :dlp_body_not_json}
    ArgumentError -> {:error, :dlp_body_not_json}
  end

  # Fail closed: an undecodable body cannot be inspected.
  defp decode(body) do
    case Jason.decode(body) do
      {:ok, _} = ok -> ok
      _ -> {:error, :dlp_body_not_json}
    end
  end

  # Cheap pre-decode bound: bracket nesting depth outside string literals.
  defp prescan_depth(body), do: scan(body, 0, false)

  defp scan(<<>>, _depth, _in_str), do: :ok
  defp scan(<<?\\, _, rest::binary>>, depth, true), do: scan(rest, depth, true)
  defp scan(<<?", rest::binary>>, depth, in_str), do: scan(rest, depth, not in_str)
  defp scan(<<_, rest::binary>>, depth, true), do: scan(rest, depth, true)

  defp scan(<<c, rest::binary>>, depth, false) when c in [?[, ?{] do
    if depth + 1 > @max_depth,
      do: {:error, :dlp_body_too_complex},
      else: scan(rest, depth + 1, false)
  end

  defp scan(<<c, rest::binary>>, depth, false) when c in [?], ?}],
    do: scan(rest, max(depth - 1, 0), false)

  defp scan(<<_, rest::binary>>, depth, false), do: scan(rest, depth, false)

  # JSON-RPC `params` may be by-name (object), by-position (array) or a bare
  # scalar; `id` and `method` strings are redacted too. A top-level array is a
  # batch, each element handled as its own request.
  defp redact_rpc(batch, dlp_opts) when is_list(batch),
    do: Enum.map(batch, &redact_rpc(&1, dlp_opts))

  # Every top-level string/map/list value is redacted, not just the JSON-RPC
  # envelope fields.
  defp redact_rpc(%{} = json, dlp_opts),
    do: Map.new(json, fn {k, v} -> {k, redact_value(v, dlp_opts)} end)

  defp redact_rpc(json, dlp_opts), do: redact_value(json, dlp_opts)

  defp redact_value(v, dlp_opts) when is_binary(v) do
    {redacted, _} = DLPFilter.redact_string(v, dlp_opts)
    redacted
  end

  defp redact_value(v, dlp_opts) when is_map(v) or is_list(v) do
    {redacted, _} = DLPFilter.redact(v, dlp_opts)
    redacted
  end

  defp redact_value(v, _dlp_opts), do: v

  defp refuse(conn, reason) do
    {status, code} =
      case reason do
        :dlp_body_too_large -> {413, "dlp_body_too_large"}
        :dlp_body_not_json -> {400, "dlp_body_not_json"}
        :dlp_body_too_complex -> {413, "dlp_body_too_complex"}
        :dlp_body_timeout -> {408, "dlp_body_timeout"}
        :dlp_streaming_refused -> {501, "dlp_streaming_refused"}
        _ -> {400, "dlp_body_unreadable"}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{"error" => code}))
    |> halt()
  end

  # Accumulates chunks as reversed iodata (no binary concatenation).
  defp collect_body(conn) do
    deadline = System.monotonic_time(:millisecond) + @read_deadline_ms
    collect_body(conn, [], 0, deadline)
  end

  defp collect_body(conn, acc, size, deadline) do
    case Plug.Conn.read_body(conn, length: 1_000_000, read_length: 64_000) do
      {:ok, chunk, conn} ->
        if size + byte_size(chunk) > 64_000_000 do
          {:error, :dlp_body_too_large}
        else
          {:ok, Enum.reverse([chunk | acc]) |> drop_empty(), conn}
        end

      {:more, chunk, conn} ->
        cond do
          size + byte_size(chunk) > 64_000_000 ->
            # Fail closed for oversized bodies: never let uninspected bytes
            # reach the inner plug.
            {:error, :dlp_body_too_large}

          System.monotonic_time(:millisecond) > deadline ->
            {:error, :dlp_body_timeout}

          true ->
            collect_body(conn, [chunk | acc], size + byte_size(chunk), deadline)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drop_empty(chunks), do: Enum.reject(chunks, &(&1 == ""))

  # Single-pass bound on the decoded term: node count and nesting depth.
  defp check_complexity(term) do
    if measure(term, 0, 0) > @max_nodes do
      {:error, :dlp_body_too_complex}
    else
      :ok
    end
  catch
    :throw, :dlp_body_too_complex -> {:error, :dlp_body_too_complex}
  end

  defp measure(_term, count, depth) when depth > @max_depth or count > @max_nodes,
    do: throw(:dlp_body_too_complex)

  defp measure(list, count, depth) when is_list(list),
    do: Enum.reduce(list, count + 1, fn el, c -> measure(el, c, depth + 1) end)

  defp measure(map, count, depth) when is_map(map),
    do: Enum.reduce(map, count + 1, fn {_k, v}, c -> measure(v, c + 1, depth + 1) end)

  defp measure(_scalar, count, _depth) do
    if count + 1 > @max_nodes, do: throw(:dlp_body_too_complex), else: count + 1
  end

  defp wrap(conn, body) do
    %{
      conn
      | adapter: Adapter.init(conn.adapter, body),
        body_params: %Plug.Conn.Unfetched{aspect: :body_params},
        params: %Plug.Conn.Unfetched{aspect: :params}
    }
  end

  # -- outbound --------------------------------------------------------------

  defp filter_response(conn, dlp_opts) do
    body =
      case conn.resp_body do
        nil -> ""
        b when is_binary(b) -> b
        b -> IO.iodata_to_binary(b)
      end

    if body == "" do
      conn
    else
      json? =
        conn
        |> get_resp_header("content-type")
        |> List.first("")
        |> String.downcase()
        |> String.contains?("json")

      new_body =
        case json? && Jason.decode(body) do
          {:ok, decoded} ->
            {redacted, _findings} = DLPFilter.redact(decoded, dlp_opts)
            Jason.encode!(redacted)

          # Non-JSON or undecodable: redact textually, never pass through.
          _ ->
            {redacted, _findings} = DLPFilter.redact_string(body, dlp_opts)
            redacted
        end

      conn
      |> put_resp_header("content-length", Integer.to_string(byte_size(new_body)))
      |> Map.put(:resp_body, new_body)
    end
  end
end
