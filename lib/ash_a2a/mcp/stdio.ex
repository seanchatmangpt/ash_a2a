# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Mcp.Stdio do
  @moduledoc """
  Newline-delimited JSON-RPC MCP transport for `AshA2A.Mcp.Server`.

  `run/2` reads until end of input, reaps the `tools/call` tasks still in
  flight, releases its writer and returns `:ok`. Each `tools/call` runs in its
  own task under a `Task.Supervisor`, tracked by request id, so a
  `notifications/cancelled` stops exactly that call and a `ping` is answered
  while a call runs. The Logger level is `:none` for the run, so nothing
  but MCP frames reaches the output.

  ## Options

    * `:in` - an IO device to read lines from; default is file descriptor 0
    * `:out_fd` - write frames to this file descriptor instead of stdout
    * `:out` - a byte-exact IO device (opened without an encoding) for frames
    * `:principal` - the transport identity (never taken from MCP params)
    * `:auth` - verified auth map forwarded as `"a2a.auth"` metadata
    * `:agent` - agent process/name for `AshA2A.Protocol.call/3`
    * `:max_line` - longest accepted line in bytes, default `16_777_216`
  """

  require Logger

  alias AshA2A.Genesis.Ingress
  alias AshA2A.Mcp.Server
  alias AshA2A.Protocol.JSONGuard
  alias AshA2A.Transport.SafeError

  @default_max_line 16_777_216
  @max_inflight 64
  @reap_deadline_ms 60_000
  @optional_ctx_keys [
    :require_mcp_pin,
    :require_ni_pin,
    :pinned_tools,
    :delegation_edges,
    :max_delegation_depth
  ]
  @ambient_session_keys ["session_id", "session_state", "session", "ambient_session"]

  @doc "Serves MCP for `domain` until end of input."
  @spec run(module() | [module()], keyword()) :: :ok
  def run(domain, opts \\ []) do
    previous_level = Logger.level()
    Logger.configure(level: :none)

    try do
      serve(domain, opts)
    after
      Logger.configure(level: previous_level)
    end
  end

  @doc "Task-based child spec (restart `:transient`); `arg` is `{domain, opts}` or opts with `:domain`."
  @spec child_spec({module() | [module()], keyword()} | keyword()) :: Supervisor.child_spec()
  def child_spec({domain, opts}) when is_list(opts) do
    %{
      id: __MODULE__,
      start: {Task, :start_link, [fn -> run(domain, opts) end]},
      restart: :transient
    }
  end

  def child_spec(opts) when is_list(opts) do
    {domain, rest} = Keyword.pop!(opts, :domain)
    child_spec({domain, rest})
  end

  defp serve(domain, opts) do
    max_line = Keyword.get(opts, :max_line, @default_max_line)
    {:ok, sup} = Task.Supervisor.start_link()
    writer = spawn_link(fn -> writer(open(opts)) end)
    write = fn message -> send(writer, {:write, encode(message)}) end

    ctx =
      %{
        domain: domain,
        principal: opts[:principal],
        agent: opts[:agent],
        auth: opts[:auth],
        notify: write
      }
      |> Map.merge(Map.new(Keyword.take(opts, @optional_ctx_keys)))

    reader = open_reader(opts[:in])

    inflight =
      try do
        loop(reader, Server.new_session(), ctx, write, %{}, sup, max_line)
      after
        close_reader(reader)
      end

    deadline = System.monotonic_time(:millisecond) + @reap_deadline_ms

    for {_id, {pid, _message}} <- inflight do
      ref = Process.monitor(pid)
      left = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      after
        left ->
          Process.demonitor(ref, [:flush])
          Task.Supervisor.terminate_child(sup, pid)
      end
    end

    send(writer, {:stop, self()})

    receive do
      :stopped -> :ok
    after
      5_000 -> :ok
    end

    Supervisor.stop(sup)
    :ok
  end

  # -- writer ---------------------------------------------------------------

  # Frames are already UTF-8 binaries and must reach the wire unchanged.
  # `IO.binwrite(:stdio, ...)` hands the bytes to the io server as latin1
  # chars, which re-encodes every byte >= 0x80 (double UTF-8) when the device
  # is in unicode mode. A raw fd port has no encoding layer, so stdout is
  # written through `{:fd, 1, 1}`. `:out` is a device opened without
  # `:utf8`/encoding (byte-exact `IO.binwrite`), used by tests.
  defp open(opts) do
    cond do
      opts[:out] -> {:device, opts[:out]}
      is_integer(opts[:out_fd]) -> open_fd(opts[:out_fd])
      true -> open_fd(1)
    end
  end

  defp open_fd(fd), do: Port.open({:fd, fd, fd}, [:out, :binary])

  defp writer(out) do
    receive do
      {:write, line} ->
        put(out, [line, ?\n])
        writer(out)

      {:stop, from} ->
        send(from, :stopped)
    end
  end

  defp put({:device, device}, data) do
    IO.binwrite(device, data)
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp put(port, data) when is_port(port) do
    Port.command(port, data)
  rescue
    _ -> :error
  end

  # Encodes one frame; a term Jason cannot encode becomes a JSON-RPC internal
  # error for the same id, so the client always gets a response.
  defp encode(message) do
    case Jason.encode(message) do
      {:ok, json} -> json
      {:error, _} -> encode_failure(message)
    end
  rescue
    _ -> encode_failure(message)
  end

  defp encode_failure(message) do
    id = if is_map(message), do: request_id(message)
    reply = Server.internal_error(id, "the reply is not JSON-encodable")

    case Jason.encode(reply) do
      {:ok, json} -> json
      _ -> ~s({"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"internal error"}})
    end
  end

  # -- reader ---------------------------------------------------------------

  defp open_reader(nil) do
    port = Port.open({:fd, 0, 0}, [:in, :binary, :eof])
    %{tag: port, buf: "", eof?: false}
  end

  defp open_reader(device) do
    parent = self()
    pid = spawn_link(fn -> pump(device, parent) end)
    %{tag: pid, buf: "", eof?: false}
  end

  defp pump(device, parent) do
    case IO.binread(device, :line) do
      data when is_binary(data) ->
        send(parent, {self(), {:data, data}})
        pump(device, parent)

      _eof_or_error ->
        send(parent, {self(), :eof})
    end
  end

  defp close_reader(%{tag: port}) when is_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  end

  defp close_reader(%{tag: pid}) when is_pid(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    :ok
  end

  defp next_chunk(%{tag: tag}) do
    receive do
      {^tag, {:data, chunk}} -> {:data, chunk}
      {^tag, :eof} -> :eof
    end
  end

  defp read_line(reader, max), do: read_line(reader, [], 0, max)

  defp read_line(%{buf: "", eof?: true}, _acc, 0, _max), do: :eof

  defp read_line(%{buf: "", eof?: true} = reader, acc, _size, _max),
    do: {:ok, IO.iodata_to_binary(acc), reader}

  defp read_line(%{buf: ""} = reader, acc, size, max) do
    case next_chunk(reader) do
      {:data, chunk} -> read_line(%{reader | buf: chunk}, acc, size, max)
      :eof -> read_line(%{reader | eof?: true}, acc, size, max)
    end
  end

  defp read_line(%{buf: buf} = reader, acc, size, max) do
    case :binary.split(buf, "\n") do
      [head, rest] ->
        next = %{reader | buf: rest}

        if size + byte_size(head) + 1 > max,
          do: {:too_long, next},
          else: {:ok, IO.iodata_to_binary([acc, head, ?\n]), next}

      [_no_newline] ->
        next_size = size + byte_size(buf)

        if next_size > max,
          do: discard_to_newline(%{reader | buf: ""}),
          else: read_line(%{reader | buf: ""}, [acc, buf], next_size, max)
    end
  end

  defp discard_to_newline(%{buf: "", eof?: true} = reader), do: {:too_long, reader}

  defp discard_to_newline(%{buf: ""} = reader) do
    case next_chunk(reader) do
      {:data, chunk} -> discard_to_newline(%{reader | buf: chunk})
      :eof -> {:too_long, %{reader | eof?: true}}
    end
  end

  defp discard_to_newline(%{buf: buf} = reader) do
    case :binary.split(buf, "\n") do
      [_drop, rest] -> {:too_long, %{reader | buf: rest}}
      [_no_newline] -> discard_to_newline(%{reader | buf: ""})
    end
  end

  # -- loop -----------------------------------------------------------------

  defp loop(reader, session, ctx, write, inflight, sup, max) do
    case read_line(reader, max) do
      {:ok, line, reader} ->
        case String.trim(line) do
          "" ->
            loop(reader, session, ctx, write, inflight, sup, max)

          text ->
            {session, inflight} =
              dispatch(JSONGuard.decode(text), session, ctx, write, inflight, sup)

            loop(reader, session, ctx, write, inflight, sup, max)
        end

      {:too_long, reader} ->
        write.(Server.invalid_request("the line exceeds #{max} bytes"))
        loop(reader, session, ctx, write, inflight, sup, max)

      :eof ->
        inflight
    end
  end

  defp dispatch({:error, _}, session, _ctx, write, inflight, _sup) do
    write.(Server.parse_error())
    {session, inflight}
  end

  defp dispatch(
         {:ok, %{"jsonrpc" => "2.0", "method" => "notifications/cancelled"} = message},
         session,
         ctx,
         _write,
         inflight,
         sup
       )
       when not is_map_key(message, "id") do
    id =
      case message["params"] do
        %{"requestId" => id} when is_binary(id) or is_integer(id) -> id
        _ -> nil
      end

    case id && Map.pop(inflight, id) do
      {{pid, call}, inflight} ->
        Task.Supervisor.terminate_child(sup, pid)
        # Best effort and off the reader loop: stop the A2A task work too.
        case Task.Supervisor.start_child(sup, fn ->
               case Server.cancel_call(call, ctx) do
                 :ok ->
                   :ok

                 :skip ->
                   :skip

                 {:error, :"0xE842"} ->
                   Logger.warning(
                     "0xE842: cancel_call refused task transition for request #{inspect(id)}"
                   )
               end
             end) do
          {:ok, _task_pid} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "ash_a2a mcp cancel_call task failed to start for request #{inspect(id)}: #{inspect(reason)}"
            )
        end

        {session, inflight}

      _none ->
        {session, inflight}
    end
  end

  defp dispatch(
         {:ok, %{"jsonrpc" => "2.0", "method" => "tools/call", "id" => id} = message},
         session,
         ctx,
         write,
         inflight,
         sup
       )
       when is_binary(id) or is_integer(id) do
    alive = Map.filter(inflight, fn {_id, {pid, _message}} -> Process.alive?(pid) end)

    cond do
      Map.has_key?(alive, id) ->
        write.(rpc_error(id, -32_600, "duplicate in-flight request id"))
        {session, alive}

      map_size(alive) >= @max_inflight ->
        write.(rpc_error(id, -32_000, "server busy: in-flight cap reached"))
        {session, alive}

      check_stateless_mcp_call(message) == {:error, :"0xE841"} ->
        write.(rpc_error(id, -32_600, "0xE841: ambient session state forbidden in stateless MCP"))
        {session, alive}

      true ->
        {:ok, pid} =
          Task.Supervisor.start_child(sup, fn ->
            {reply, _session} = safe_handle(message, session, ctx)
            if reply, do: write.(reply)
          end)

        {session, Map.put(alive, id, {pid, message})}
    end
  end

  defp dispatch({:ok, message}, session, ctx, write, inflight, _sup) do
    {reply, session} = safe_handle(message, session, ctx)
    if reply, do: write.(reply)
    {session, inflight}
  end

  defp check_stateless_mcp_call(message) do
    params = message["params"]
    meta = if is_map(params), do: params["_meta"], else: nil

    if is_map(meta) and Map.get(meta, "io.modelcontextprotocol/protocolVersion") != nil do
      envelope =
        %{stateless: true}
        |> Map.merge(Map.take(params, @ambient_session_keys))
        |> Map.merge(Map.take(meta, @ambient_session_keys))

      Ingress.check_mcp_stateless(envelope)
    else
      :ok
    end
  end

  defp safe_handle(message, session, ctx) do
    Server.handle(message, session, ctx)
  rescue
    e ->
      {safe_internal_error(message, :mcp_handler_raised, e, __STACKTRACE__), session}
  catch
    kind, reason ->
      code =
        case kind do
          :exit -> :mcp_handler_exit
          :throw -> :mcp_handler_throw
          _ -> :mcp_handler_error
        end

      {safe_internal_error(message, code, {kind, reason}, __STACKTRACE__), session}
  end

  defp safe_internal_error(message, code, reason, stacktrace) do
    %{ref: ref} = SafeError.internal(code, reason, stacktrace)
    Server.internal_error(request_id(message), "ref=" <> ref)
  end

  defp rpc_error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  defp request_id(%{"id" => id}) when is_binary(id) or is_integer(id), do: id
  defp request_id(_), do: nil
end
