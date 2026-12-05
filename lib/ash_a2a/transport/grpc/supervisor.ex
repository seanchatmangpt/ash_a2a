defmodule AshA2A.Transport.GRPC.Supervisor do
  @moduledoc """
  Supervised owner of the A2A gRPC listener (`AshA2A.Transport.GRPC.Server`).

  A host (or `AshA2A.Application`, for a domain with a `:grpc` mount) adds it
  to a supervision tree:

      children = [
        {AshA2A.Transport.GRPC.Supervisor,
         port: 50051,
         handler: MyApp.A2APlug,
         ctx: %{agent: MyAgent, opts: []}}
      ]

  Options:

    * `:port` - listen port; `0` picks an ephemeral port (see `port/1`).
      Default `50051`.
    * `:endpoint` - `GRPC.Endpoint` module, default
      `AshA2A.Transport.GRPC.Server.Endpoint`.
    * `:handler` / `:ctx` / `:versions` / `:extensions` - written into the
      `AshA2A.Transport.GRPC.Server` application env (see its moduledoc).
    * `:endpoint_config` - `[versions: ..., extensions: ...]` that apply to this
      listener's endpoint only (written under the env's `:endpoints` map, keyed
      by `:endpoint`), for a second listener whose A2A-Version or
      A2A-Extensions gate differs from the server-wide one.
    * `:auth` - `{module, opts}` interceptor, written into the endpoint env for
      the listener's lifetime.
    * `:allow_anonymous` - boolean written into the endpoint env for the
      listener's lifetime; a start without it deletes any stale value.

  The prior values of `:auth` and `:allow_anonymous` are recorded at start and
  restored on stop and on a failed start (the key is deleted if it was unset).
    * `:cred` - `GRPC.Credential.new(ssl: [...])` for TLS; plain HTTP/2 when
      absent.
    * `:ip` - the address to bind, for example `{127, 0, 0, 1}`; every
      interface when absent.
    * `:name` - registered name of this process.

  The listener starts in `init/1` and is stopped when the process terminates,
  so a crash or shutdown releases the port. `start_link/1` returns
  `{:error, reason}` when the listener cannot bind.
  """

  use GenServer

  @default_port 50_051

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      # Stopping the listener waits for its open connections (ranch gives each
      # up to 5 s); a shorter shutdown here kills this process mid-stop and
      # leaves the listener half removed for the next start.
      shutdown: 15_000
    }
  end

  def start_link(opts) do
    gen_opts = if name = opts[:name], do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "The bound port (useful when started with `port: 0`)."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(server), do: GenServer.call(server, :port)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    endpoint = Keyword.get(opts, :endpoint, AshA2A.Transport.GRPC.Server.Endpoint)
    port = Keyword.get(opts, :port, @default_port)

    put_server_env(opts)
    ref = make_ref()
    register_listener(ref, endpoint, opts)

    start_opts = listener_start_opts(opts)

    # A raise or exit between registration and a finished start would never
    # reach terminate/2 (init has not returned), leaking the registry entry
    # and the env it derives; release it before re-raising.
    try do
      case start_endpoint(endpoint, port, start_opts) do
        {:ok, _pid, bound} ->
          bind_listener(ref, bound)

          # An RPC the service does not have answers UNIMPLEMENTED in gRPC
          # trailers instead of the adapter's bare HTTP 404.
          case AshA2A.Transport.GRPC.UnknownMethod.install(endpoint) do
            :ok ->
              :ok

            {:error, reason} ->
              require Logger

              Logger.warning(
                "AshA2A gRPC: unknown methods keep the adapter's HTTP 404 (#{inspect(reason)})"
              )
          end

          {:ok, %{endpoint: endpoint, port: bound, ref: ref}}

        {:error, reason} ->
          unregister_listener(ref)
          {:stop, reason}
      end
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        _ = stop_endpoint(endpoint)
        unregister_listener(ref)
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  # A listener of this endpoint that is still being stopped (its connections
  # are draining) is registered but not running: ranch answers
  # `:already_present`. Finishing that stop and starting again is the only
  # correct outcome, so do that once instead of failing the start.
  defp start_endpoint(endpoint, port, start_opts, retry? \\ true) do
    case GRPC.Server.start_endpoint(endpoint, port, start_opts) do
      {:error, reason} = error when retry? ->
        if listener_half_stopped?(reason) do
          _ = stop_endpoint(endpoint)
          start_endpoint(endpoint, port, start_opts, false)
        else
          error
        end

      other ->
        other
    end
  end

  # The OTP supervisor's own answer for a child spec that is registered but
  # not running (ranch's listener between its terminate and its delete). It
  # is a supervisor state, not a refusal this library returns to anyone.
  defp listener_half_stopped?(reason), do: reason == :already_present

  defp stop_endpoint(endpoint) do
    GRPC.Server.stop_endpoint(endpoint)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  @impl true
  # The listener stops first: its draining connections still read the auth
  # env. Only then is this listener's registry entry removed; the last one to
  # leave restores the env that existed before any listener registered.
  def terminate(_reason, %{endpoint: endpoint} = state) do
    try do
      GRPC.Server.stop_endpoint(endpoint)
    catch
      :exit, _ -> :ok
    end

    case Map.get(state, :ref) do
      nil -> restore_env(Map.get(state, :prior_env) || %{})
      ref -> unregister_listener(ref)
    end

    :ok
  end

  def terminate(_reason, _state), do: :ok

  @default_max_message_bytes 4 * 1024 * 1024

  @doc false
  # Listener start options for `GRPC.Server.start_endpoint/3`. The cowboy
  # adapter reads the request body cap from the top-level `:max_body_size`
  # (deps/grpc_server cowboy/handler.ex), default 4 MiB. Source: the
  # `:max_message_bytes` option, then `config :ash_a2a, :grpc_max_message_bytes`.
  @spec listener_start_opts(keyword()) :: keyword()
  def listener_start_opts(opts) do
    base = if cred = opts[:cred], do: [cred: cred], else: []
    base = if ip = opts[:ip], do: Keyword.put(base, :adapter_opts, ip: ip), else: base

    max =
      case opts[:max_message_bytes] ||
             Application.get_env(:ash_a2a, :grpc_max_message_bytes, @default_max_message_bytes) do
        n when is_integer(n) and n > 0 -> n
        _ -> @default_max_message_bytes
      end

    Keyword.put(base, :max_body_size, max)
  end

  @registry_key :grpc_listener_registry

  @doc false
  # Registry of live listeners: `%{base: prior_env | nil, entries: [{ref, entry}]}`
  # in the app env. Server.ex reads one global key, so the effective global
  # values are derived from the registry (fail-closed: anonymous only when every
  # live listener asked for it; the newest `:auth` wins). Per-listener values are
  # also kept under `:listeners` keyed `{endpoint, port}` for a reader that can
  # resolve the listener. The last listener to leave restores `base`.
  @spec register_listener(reference(), module(), keyword()) :: :ok
  def register_listener(ref, endpoint, opts) do
    entry = %{
      endpoint: endpoint,
      port: nil,
      auth: opts[:auth],
      allow_anonymous: opts[:allow_anonymous],
      owner: self()
    }

    locked(fn ->
      reg = prune_dead(registry())
      base = if reg.entries == [], do: snapshot_env(), else: reg.base
      write_registry(%{base: base, entries: reg.entries ++ [{ref, entry}]})
    end)
  end

  # An owner killed without running terminate/2 (brutal kill) would leave its
  # entry, and the auth/anonymous values derived from it, in the registry for
  # good. Entries whose owner is dead are dropped at the next registration;
  # when none survive, the pre-listener env is restored first so the new
  # snapshot is the true base, not a dead listener's values.
  defp prune_dead(%{entries: entries} = reg) do
    live = Enum.filter(entries, fn {_ref, e} -> alive_owner?(Map.get(e, :owner)) end)

    cond do
      length(live) == length(entries) ->
        reg

      live == [] ->
        restore_env(reg.base || %{})
        clear_per_listener()
        %{base: nil, entries: []}

      true ->
        %{reg | entries: live}
    end
  end

  defp alive_owner?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp alive_owner?(_), do: true

  @doc false
  @spec bind_listener(reference(), :inet.port_number()) :: :ok
  def bind_listener(ref, port) do
    locked(fn ->
      reg = registry()

      entries =
        Enum.map(reg.entries, fn
          {^ref, e} -> {ref, %{e | port: port}}
          other -> other
        end)

      write_registry(%{reg | entries: entries})
    end)
  end

  @doc false
  @spec unregister_listener(reference() | nil) :: :ok
  def unregister_listener(nil), do: :ok

  def unregister_listener(ref) do
    locked(fn ->
      reg = registry()
      entries = List.keyfind(reg.entries, ref, 0) && List.keydelete(reg.entries, ref, 0)

      cond do
        entries == nil ->
          :ok

        entries == [] ->
          restore_env(reg.base || %{})
          clear_per_listener()
          Application.delete_env(:ash_a2a, @registry_key)

        true ->
          write_registry(%{reg | entries: entries})
      end
    end)
  end

  @doc false
  @spec live_listeners() :: non_neg_integer()
  def live_listeners, do: length(registry().entries)

  defp registry do
    case Application.get_env(:ash_a2a, @registry_key) do
      %{entries: _} = reg -> reg
      _ -> %{base: nil, entries: []}
    end
  end

  defp locked(fun) do
    :global.trans({{__MODULE__, :registry}, self()}, fun, [node()], :infinity)
    :ok
  end

  defp write_registry(%{entries: entries} = reg) do
    # `reg` is also read for `:base` below.
    Application.put_env(:ash_a2a, @registry_key, reg)
    key = AshA2A.Transport.GRPC.Server.Endpoint
    env = endpoint_env()
    values = Enum.map(entries, fn {_ref, e} -> e end)

    flags = Enum.map(values, & &1.allow_anonymous)

    env =
      cond do
        Enum.all?(flags, &is_nil/1) -> Keyword.delete(env, :allow_anonymous)
        Enum.all?(flags, &(&1 == true)) -> Keyword.put(env, :allow_anonymous, true)
        true -> Keyword.put(env, :allow_anonymous, false)
      end

    env =
      case values |> Enum.map(& &1.auth) |> Enum.reject(&is_nil/1) |> List.last() do
        # No live listener asked for auth: the env's auth is whatever existed
        # before any listener registered (a host-configured interceptor stays).
        nil ->
          case Map.get(Map.get(reg, :base) || %{}, :auth, :unset) do
            {:set, v} -> Keyword.put(env, :auth, v)
            _ -> Keyword.delete(env, :auth)
          end

        auth ->
          Keyword.put(env, :auth, auth)
      end

    listeners =
      for e <- values, e.port != nil, into: %{} do
        {{e.endpoint, e.port}, %{auth: e.auth, allow_anonymous: e.allow_anonymous}}
      end

    Application.put_env(:ash_a2a, key, Keyword.put(env, :listeners, listeners))
  end

  defp clear_per_listener do
    key = AshA2A.Transport.GRPC.Server.Endpoint
    Application.put_env(:ash_a2a, key, Keyword.delete(endpoint_env(), :listeners))
  end

  @env_keys [:allow_anonymous, :auth]

  @doc false
  # The shared endpoint env's prior value (or `:unset`) for each key this
  # supervisor writes.
  @spec snapshot_env() :: %{atom() => {:set, term()} | :unset}
  def snapshot_env do
    env = endpoint_env()

    Map.new(@env_keys, fn k ->
      case Keyword.fetch(env, k) do
        {:ok, v} -> {k, {:set, v}}
        :error -> {k, :unset}
      end
    end)
  end

  @doc false
  # Puts each snapshotted key back; deletes the key when it was unset.
  @spec restore_env(%{atom() => {:set, term()} | :unset}) :: :ok
  def restore_env(prior) when prior == %{}, do: :ok

  def restore_env(prior) do
    key = AshA2A.Transport.GRPC.Server.Endpoint

    env =
      Enum.reduce(prior, endpoint_env(), fn
        {k, {:set, v}}, acc -> Keyword.put(acc, k, v)
        {k, :unset}, acc -> Keyword.delete(acc, k)
      end)

    Application.put_env(:ash_a2a, key, env)
  end

  defp endpoint_env do
    case Application.get_env(:ash_a2a, AshA2A.Transport.GRPC.Server.Endpoint, []) do
      kw when is_list(kw) -> kw
      _ -> []
    end
  end

  defp put_server_env(opts) do
    kw =
      for key <- [:handler, :ctx, :versions, :extensions],
          Keyword.has_key?(opts, key),
          do: {key, opts[key]}

    if kw != [] do
      existing = Application.get_env(:ash_a2a, AshA2A.Transport.GRPC.Server, [])
      Application.put_env(:ash_a2a, AshA2A.Transport.GRPC.Server, Keyword.merge(existing, kw))
    end

    if own = opts[:endpoint_config] do
      endpoint = Keyword.get(opts, :endpoint, AshA2A.Transport.GRPC.Server.Endpoint)
      existing = Application.get_env(:ash_a2a, AshA2A.Transport.GRPC.Server, [])
      endpoints = existing |> Keyword.get(:endpoints, %{}) |> Map.put(endpoint, own)

      Application.put_env(
        :ash_a2a,
        AshA2A.Transport.GRPC.Server,
        Keyword.put(existing, :endpoints, endpoints)
      )
    end
  end

  @doc false
  @spec put_allow_anonymous(boolean() | nil) :: :ok
  def put_allow_anonymous(nil), do: clear_allow_anonymous()

  def put_allow_anonymous(flag) do
    key = AshA2A.Transport.GRPC.Server.Endpoint
    existing = Application.get_env(:ash_a2a, key, [])
    Application.put_env(:ash_a2a, key, Keyword.put(existing, :allow_anonymous, flag))
  end

  @doc false
  @spec clear_allow_anonymous() :: :ok
  def clear_allow_anonymous do
    key = AshA2A.Transport.GRPC.Server.Endpoint

    case Application.get_env(:ash_a2a, key, []) do
      kw when is_list(kw) ->
        Application.put_env(:ash_a2a, key, Keyword.delete(kw, :allow_anonymous))

      _other ->
        :ok
    end
  end
end
