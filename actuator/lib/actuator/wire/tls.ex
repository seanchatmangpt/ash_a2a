defmodule Actuator.Wire.TLS do
  @moduledoc """
  mTLS listener: TLS 1.3 only, `verify_peer` with `fail_if_no_peer_cert`, so a client
  without a certificate chaining to the pinned CA never reaches `Actuator.Wire`. Fails
  closed at start when cert, key or CA material is not configured.
  """
  use GenServer
  alias Actuator.Wire

  # Bounded concurrent connections: a connection over the cap is closed before any handshake
  # work is spent on it (the peer sees its TLS handshake fail on an established TCP
  # connection). The listen backlog is sized well above the cap, so a burst of connects reaches
  # the acceptor and is decided by the cap, never dropped by the kernel accept queue.
  @max_conns 64
  @backlog 4 * @max_conns
  def max_conns, do: @max_conns
  def backlog, do: @backlog

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "SSL options for the listener, or {:error, :mtls_config_incomplete}."
  def ssl_options(opts) do
    files = for k <- [:certfile, :keyfile, :cacertfile], do: opts[k]

    if Enum.all?(files, &regular_file?/1) do
      {:ok,
       [
         :binary,
         {:packet, 4},
         {:packet_size, Wire.max_frame()},
         {:active, false},
         {:reuseaddr, true},
         {:backlog, @backlog},
         {:ip, Keyword.get(opts, :ip, {127, 0, 0, 1})},
         {:versions, [:"tlsv1.3"]},
         {:supported_groups, [:secp384r1, :secp256r1]},
         {:certfile, String.to_charlist(opts[:certfile])},
         {:keyfile, String.to_charlist(opts[:keyfile])},
         {:cacertfile, String.to_charlist(opts[:cacertfile])},
         {:verify, :verify_peer},
         {:fail_if_no_peer_cert, true}
       ]}
    else
      {:error, :mtls_config_incomplete}
    end
  end

  defp regular_file?(path) when is_binary(path) and path != "" do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp regular_file?(_), do: false

  @impl true
  def init(opts) do
    with {:ok, ssl} <- ssl_options(opts),
         {:ok, lsock} <- :ssl.listen(Keyword.get(opts, :port, 0), ssl) do
      store = Keyword.fetch!(opts, :store)
      ctx_fun = Keyword.fetch!(opts, :ctx_fun)
      conns = :counters.new(1, [])
      spawn_link(fn -> accept(lsock, store, ctx_fun, conns) end)
      {:ok, %{lsock: lsock}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  def port(pid), do: GenServer.call(pid, :port)

  @impl true
  def handle_call(:port, _, %{lsock: l} = st) do
    {:ok, {_, p}} = :ssl.sockname(l)
    {:reply, p, st}
  end

  defp accept(lsock, store, ctx_fun, conns) do
    case :ssl.transport_accept(lsock) do
      {:ok, t} ->
        if :counters.get(conns, 1) >= @max_conns do
          reject(t)
        else
          :counters.add(conns, 1, 1)

          spawn(fn ->
            try do
              case :ssl.handshake(t, 10_000) do
                {:ok, sock} -> serve(sock, store, ctx_fun)
                _ -> :ok
              end
            after
              :counters.sub(conns, 1, 1)
            end
          end)
        end

        accept(lsock, store, ctx_fun, conns)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        accept(lsock, store, ctx_fun, conns)
    end
  end

  # `:ssl.close/1` refuses a transport-accepted socket (`notsup_on_transport_accept_socket`)
  # and would leave the TCP connection open. A zero-timeout handshake is the supported way to
  # drop it: it fails at once and closes the connection without spending handshake work.
  defp reject(t) do
    case :ssl.handshake(t, 0) do
      {:ok, sock} -> :ssl.close(sock)
      _ -> :ok
    end
  end

  defp serve(sock, store, ctx_fun) do
    case :ssl.recv(sock, 0, 10_000) do
      {:ok, frame} ->
        _ = :ssl.send(sock, Wire.handle(store, ctx_fun, frame))
        serve(sock, store, ctx_fun)

      _ ->
        :ssl.close(sock)
    end
  end
end
