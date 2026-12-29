# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Bandit) do
  defmodule AshA2A.Sim.MCP.Stdio do
    @moduledoc """
    The MCP stdio transport of `AshA2A.Sim.MCP.Server`: one JSON-RPC message
    per line on standard input, one per line on the output.

    `run/2` reads until end of input, then waits for the tool calls still in
    flight and returns. `tools/call` and `resources/read` run concurrently, so
    a `ping` is answered while a long tool call runs, and a
    `notifications/cancelled` stops the call it names.

    ## Options

      * `:out_fd` - write the MCP messages to this file descriptor instead of
        standard output. `bin/a2a-sim-mcp` passes `3` after pointing
        descriptor 3 at the real standard output and descriptor 1 at standard
        error, so nothing else the VM prints can reach the MCP client.
    """

    alias AshA2A.Sim.MCP.Server

    # One JSON-RPC message per line; a longer line is refused, not decoded.
    # The cap bounds the read itself (see `read_line/0`): an over-long line is
    # never fully buffered; the excess is discarded up to the newline.
    @max_line 16_000_000

    @doc "Serves MCP on standard input and output until end of input."
    @spec run(map(), keyword()) :: :ok
    def run(info, opts \\ []) do
      writer = spawn_link(fn -> writer(open(opts[:out_fd])) end)
      write = fn message -> send(writer, {:write, Jason.encode!(message)}) end
      ctx = %{info: info, notify: write}
      reader = open_reader()

      inflight =
        try do
          loop(reader, Server.new_session(), ctx, write, %{})
        after
          close_reader(reader)
        end

      for {_id, pid} <- inflight do
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> :ok
        after
          60_000 -> :ok
        end
      end

      send(writer, {:stop, self()})

      receive do
        :stopped -> :ok
      after
        5_000 -> :ok
      end
    end

    defp open(nil), do: :stdio
    defp open(fd) when is_integer(fd), do: Port.open({:fd, fd, fd}, [:out, :binary])

    defp writer(out) do
      receive do
        {:write, line} ->
          put(out, [line, ?\n])
          writer(out)

        {:stop, from} ->
          send(from, :stopped)
      end
    end

    defp put(:stdio, data), do: IO.binwrite(:stdio, data)
    defp put(port, data) when is_port(port), do: Port.command(port, data)

    defp loop(reader, session, ctx, write, inflight) do
      case read_line(reader) do
        {:ok, line, reader} ->
          case String.trim(line) do
            "" ->
              loop(reader, session, ctx, write, inflight)

            text ->
              {session, inflight} = dispatch(Jason.decode(text), session, ctx, write, inflight)
              loop(reader, session, ctx, write, inflight)
          end

        {:too_long, reader} ->
          write.(Server.invalid_request("the line exceeds #{@max_line} bytes"))
          loop(reader, session, ctx, write, inflight)

        :eof ->
          inflight
      end
    end

    # Reads OS chunks from fd 0 via an `:fd` port so short JSON-RPC lines
    # arrive immediately without blocking, while bounding retained bytes at
    # `@max_line` before buffering an over-long line. Excess bytes up to the
    # newline are discarded directly without accumulating them.
    defp open_reader do
      port = Port.open({:fd, 0, 0}, [:in, :binary, :eof])
      %{port: port, buf: "", eof?: false}
    end

    defp close_reader(%{port: port}) do
      if Port.info(port), do: Port.close(port)
    end

    defp read_line(reader), do: read_line(reader, [], 0)

    defp read_line(%{buf: "", eof?: true}, _acc, 0), do: :eof

    defp read_line(%{buf: "", eof?: true} = _reader, acc, _size),
      do: {:ok, IO.iodata_to_binary(acc), %{port: nil, buf: "", eof?: true}}

    defp read_line(%{buf: ""} = reader, acc, size) do
      case next_chunk(reader) do
        {:data, chunk} -> read_line(%{reader | buf: chunk}, acc, size)
        :eof -> read_line(%{reader | eof?: true}, acc, size)
      end
    end

    defp read_line(%{buf: buf} = reader, acc, size) do
      case :binary.split(buf, "\n") do
        [head, rest] ->
          next = %{reader | buf: rest}

          if size + byte_size(head) > @max_line do
            {:too_long, next}
          else
            {:ok, IO.iodata_to_binary([acc, head, ?\n]), next}
          end

        [_no_newline] ->
          next_size = size + byte_size(buf)

          if next_size > @max_line do
            discard_to_newline(%{reader | buf: ""})
          else
            read_line(%{reader | buf: ""}, [acc, buf], next_size)
          end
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

    defp next_chunk(%{port: port}) do
      receive do
        {^port, {:data, chunk}} -> {:data, chunk}
        {^port, :eof} -> :eof
      end
    end

    defp dispatch({:error, _}, session, _ctx, write, inflight) do
      write.(Server.parse_error())
      {session, inflight}
    end

    defp dispatch(
           {:ok, %{"method" => "notifications/cancelled"} = message},
           session,
           _ctx,
           _write,
           inflight
         ) do
      id =
        case message["params"] do
          %{"requestId" => id} -> id
          _other -> nil
        end

      case Map.pop(inflight, id) do
        {nil, inflight} ->
          {session, inflight}

        {pid, inflight} ->
          Process.exit(pid, :kill)
          {session, inflight}
      end
    end

    defp dispatch(
           {:ok, %{"method" => method, "id" => id} = message},
           session,
           ctx,
           write,
           inflight
         )
         when method in ["tools/call", "resources/read"] do
      alive = Map.filter(inflight, fn {_id, running} -> Process.alive?(running) end)

      cond do
        Map.has_key?(alive, id) ->
          write.(
            rpc_error(
              request_id(message),
              -32_600,
              "invalid request: duplicate in-flight request id",
              "duplicate_request_id"
            )
          )

          {session, alive}

        map_size(alive) >= max_inflight() ->
          write.(
            rpc_error(
              request_id(message),
              -32_000,
              "server busy: in-flight request cap #{max_inflight()} reached",
              "inflight_cap_exceeded"
            )
          )

          {session, alive}

        true ->
          {:ok, pid} =
            Task.start(fn ->
              reply =
                try do
                  {reply, _session} = Server.handle(message, session, ctx)
                  reply
                rescue
                  e -> Server.internal_error(request_id(message), Exception.message(e))
                catch
                  kind, reason ->
                    Server.internal_error(request_id(message), "#{kind}: #{inspect(reason)}")
                end

              try do
                if reply, do: write.(reply)
              rescue
                e in [Jason.EncodeError, Protocol.UndefinedError] ->
                  write.(Server.internal_error(request_id(message), Exception.message(e)))
              end
            end)

          {session, Map.put(alive, id, pid)}
      end
    end

    defp dispatch({:ok, message}, session, ctx, write, inflight) do
      {reply, session} =
        try do
          Server.handle(message, session, ctx)
        rescue
          e -> {Server.internal_error(request_id(message), Exception.message(e)), session}
        catch
          kind, reason ->
            {Server.internal_error(request_id(message), "#{kind}: #{inspect(reason)}"), session}
        end

      if reply, do: write.(reply)
      {session, inflight}
    end

    # In-flight cap for concurrent tools/call and resources/read tasks.
    defp max_inflight do
      case Application.get_env(:ash_a2a, :sim_mcp_stdio_max_inflight, 64) do
        n when is_integer(n) and n > 0 -> n
        _other -> 64
      end
    end

    defp rpc_error(id, code, message, atom) do
      %{
        "jsonrpc" => "2.0",
        "id" => id,
        "error" => %{"code" => code, "message" => message, "data" => atom}
      }
    end

    defp request_id(%{"id" => id}) when is_binary(id) or is_integer(id), do: id
    defp request_id(_message), do: nil
  end
end
