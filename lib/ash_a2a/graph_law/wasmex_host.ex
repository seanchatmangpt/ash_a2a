# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.GraphLaw.WasmexHost do
  @moduledoc """
  Real Elixir host for the canonical `graphlaw.wasm` WASI preview1 package.

  RFC-SA2A-001 v26.12.29 S12 (canonical graph identity), S79 (standard
  technology baseline), S27 (projection).

  Instantiates the vendored `priv/graphlaw/graphlaw.wasm` under `wasmex`
  WASI preview1 (`gl_alloc`/`gl_call`/`gl_free` JSON ABI v1), enforcing
  `EngineLoad` digest pin + closed `wasi_snapshot_preview1` surface before
  creating any instance.

  GraphLaw derives and validates; it never authorizes and never actuates.
  """

  use GenServer

  alias AshA2A.GraphLaw.{EngineLoad, WasiAbi}

  require Logger

  @default_timeout 5_000
  @abi_timeout 1_000
  @default_fuel 10_000_000_000
  @instantiate_fuel 1_000_000_000
  @default_memory_limit 256 * 1024 * 1024
  @default_recycle_bytes 128 * 1024 * 1024
  @default_max_queue 64

  @doc false
  # RFC-SA2A-001 S42 classes for the typed transport codes this host returns.
  def __sa2a_refusal_codes__,
    do: %{
      graphlaw_call_exited: :blocked_resource,
      graphlaw_saturated: :blocked_resource,
      graphlaw_timeout: :blocked_resource,
      graphlaw_not_started: :blocked_resource,
      graphlaw_instantiation_failed: :blocked_resource,
      graphlaw_wasm_unreadable: :blocked_resource,
      graphlaw_wasm_not_vendored: :blocked_resource,
      graphlaw_unknown_function: :blocked_resource
    }

  @typedoc "Every error this module returns carries a `:code`."
  @type error :: %{required(:code) => atom(), optional(atom()) => term()}

  @typedoc """
  The encoding-guard error: the input is not valid UTF-8. `byte_offset` is
  the index of the first invalid byte.
  """
  @type encoding_error :: {:invalid_encoding, non_neg_integer()}

  # ---------------------------------------------------------------------
  # Artifact resolution
  # ---------------------------------------------------------------------

  @doc """
  Resolves the real vendored `.wasm` path: `opts[:wasm_path]`, else
  `config :ash_a2a, :graphlaw_wasm_path`, else `AshA2A.GraphLaw.wasm_path/0`
  (`priv/graphlaw/graphlaw.wasm`).
  """
  @spec wasm_path(keyword()) :: String.t()
  def wasm_path(opts \\ []) do
    AshA2A.GraphLaw.wasm_path_unchecked(opts)
  end

  @manifest_file "WASMEX_HOST_MANIFEST.json"

  @doc """
  Reads this host's real `priv/graphlaw/WASMEX_HOST_MANIFEST.json` artifact
  record (next to the resolved `.wasm`).

  This is the honest per-host artifact record; the package-level
  `priv/graphlaw/MANIFEST.json` (schema `ash_a2a.graphlaw.manifest/v1`) is
  owned by `AshA2A.GraphLaw.Manifest` and is not read here. This function
  only surfaces what was actually measured about the bytes on disk.
  """
  @spec manifest(keyword()) :: {:ok, map()} | {:error, error()}
  def manifest(opts \\ []) do
    path =
      Keyword.get(opts, :manifest_path) ||
        Path.join(Path.dirname(wasm_path(opts)), @manifest_file)

    with {:ok, raw} <- read_manifest(path),
         {:ok, decoded} <- decode_manifest(raw, path) do
      {:ok, decoded}
    end
  end

  defp read_manifest(path) do
    case File.read(path) do
      {:ok, raw} ->
        {:ok, raw}

      {:error, reason} ->
        {:error, %{code: :graphlaw_manifest_unreadable, path: path, reason: reason}}
    end
  end

  defp decode_manifest(raw, path) do
    case JSON.decode(raw) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, reason} -> {:error, %{code: :non_json_manifest, path: path, reason: reason}}
    end
  end

  # ---------------------------------------------------------------------
  # Public API -- every function returns ok/error, none raise on engine error
  # ---------------------------------------------------------------------

  @doc """
  Returns the engine's own self-reported version string, e.g. `{:ok, "26.12.29"}`.
  """
  @spec version(GenServer.server(), timeout()) :: {:ok, String.t()} | {:error, error()}
  def version(server \\ __MODULE__, timeout \\ @default_timeout) do
    with {:ok, raw} <- transact(server, "graphlaw_version", [], timeout) do
      as_plain_string(raw)
    end
  end

  @doc """
  Canonical graph identity (RFC S12): `"sha512:<128 lowercase hex>"` over RDFC-1.0 canonical N-Quads.
  """
  @spec graph_hash(String.t(), GenServer.server(), timeout()) ::
          {:ok, String.t()} | {:error, error()} | {:error, encoding_error()}
  def graph_hash(ttl, server \\ __MODULE__, timeout \\ @default_timeout) when is_binary(ttl) do
    with :ok <- ensure_utf8(ttl),
         {:ok, raw} <- transact(server, "graph_hash", [ttl], timeout) do
      as_plain_string(raw)
    end
  end

  @doc """
  Direct GraphLaw ABI v1 JSON op call (`%{"op" => ...}`), returning the decoded map.
  """
  @spec call_op(map(), GenServer.server(), timeout()) :: {:ok, map()} | {:error, error()}
  def call_op(request, server \\ __MODULE__, timeout \\ @default_timeout) when is_map(request) do
    with {:ok, target} <- route(server) do
      GenServer.call(target, {:call_op, request, timeout}, call_timeout(timeout, 1, []))
    end
  catch
    :exit, {:noproc, _} ->
      {:error, %{code: :graphlaw_not_started, server: server}}

    :exit, {:timeout, _} ->
      {:error, %{code: :graphlaw_timeout, function: Map.get(request, "op", "op"), timeout: timeout}}
  end

  @doc """
  Runs the engine's hook evaluation over a base graph and an event graph.

  Returns the decoded JSON verdict map, e.g.
  `%{"status" => "ADMITTED", "verdicts" => [], "receipts" => [], "schedule" => []}`.

  An `"ADMITTED"` status here is the engine's *derivation*, not an
  admission decision and not authority — see the NO AUTHORITY section.
  """
  @spec run_hooks(String.t(), String.t(), GenServer.server(), timeout()) ::
          {:ok, map()} | {:error, error()} | {:error, encoding_error()}
  def run_hooks(base_ttl, event_ttl, server \\ __MODULE__, timeout \\ @default_timeout)
      when is_binary(base_ttl) and is_binary(event_ttl) do
    with :ok <- ensure_utf8(base_ttl),
         :ok <- ensure_utf8(event_ttl),
         {:ok, raw} <- transact(server, "run_hooks", [base_ttl, event_ttl], timeout) do
      as_json_map(raw)
    end
  end

  @doc """
  Full multi-dialect validation pass: OWL RL, Datalog, SHACL, ShEx and N3
  denial, plus the engine's own graph hash and a self-replay check.

  All five string arguments are required positionally; pass `""` for any
  dialect you are not supplying, which the engine reports as
  `"UNSUPPORTED"`/`"PROFILE_NOT_ADMITTED"` rather than failing.

  Per-dialect verdicts are reported *inside* the returned map (a SHACL
  parse failure surfaces as that dialect's `"status" => "REFUSED"` with a
  real parser diagnostic, while the overall call still succeeds) — so a
  `{:ok, map}` here means "the engine ran", never "everything validated".
  Callers must read `map["dialects"]`.
  """
  @spec validate_all(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          GenServer.server(),
          timeout()
        ) :: {:ok, map()} | {:error, error()} | {:error, encoding_error()}
  def validate_all(
        ttl,
        profile_ttl,
        shacl_shapes,
        shex_schema,
        shex_shape_map,
        server \\ __MODULE__,
        timeout \\ @default_timeout
      )
      when is_binary(ttl) and is_binary(profile_ttl) and is_binary(shacl_shapes) and
             is_binary(shex_schema) and is_binary(shex_shape_map) do
    args = [ttl, profile_ttl, shacl_shapes, shex_schema, shex_shape_map]

    with :ok <- ensure_utf8(ttl),
         :ok <- ensure_utf8(profile_ttl),
         :ok <- ensure_utf8(shacl_shapes),
         :ok <- ensure_utf8(shex_schema),
         :ok <- ensure_utf8(shex_shape_map),
         {:ok, raw} <- transact(server, "validate_all", args, timeout) do
      as_json_map(raw)
    end
  end

  @doc """
  Whether a real, loaded engine instance is available on this node.
  """
  @spec available?(GenServer.server(), timeout()) :: boolean()
  def available?(server \\ __MODULE__, timeout \\ @default_timeout) do
    case GenServer.call(server, :status, timeout) do
      {:ok, :loaded} -> true
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  @doc """
  Returns `:ok` when `binary` is valid UTF-8, or
  `{:error, {:invalid_encoding, byte_offset}}` naming the first invalid byte.

  Every public function above that takes a string argument calls this BEFORE
  any wasm transaction -- see the module doc's "Non-UTF-8 input is refused
  BEFORE the engine, not after" section for why a single invalid byte cannot
  be allowed to reach `transact/4`. Public (not private) for the same reason
  `AshA2A.Semantic.CanonicalGraph.ensure_utf8/1` is public: any other Elixir
  caller of a wasm string export should run this first too.

  Delegates to `AshA2A.Semantic.CanonicalGraph.ensure_utf8/1`: one encoding
  guard, one typed contract, one byte-offset scanner in this repository.

      iex> AshA2A.GraphLaw.WasmexHost.ensure_utf8("ok")
      :ok

      iex> AshA2A.GraphLaw.WasmexHost.ensure_utf8(<<"ok", 0xFF>>)
      {:error, {:invalid_encoding, 2}}
  """
  @spec ensure_utf8(binary()) :: :ok | {:error, encoding_error()}
  def ensure_utf8(binary) when is_binary(binary),
    do: AshA2A.Semantic.CanonicalGraph.ensure_utf8(binary)

  @doc """
  Returns the real current size, in bytes, of the engine's linear memory.

  Exposed for verification: the regression test for the non-UTF-8
  memory-bomb defect (see the module doc) reads this before and after a
  rejected call to assert the guard actually stops the commit, not just that
  it returns a typed error. Not needed for production use of this module.
  """
  @spec memory_size(GenServer.server(), timeout()) :: {:ok, non_neg_integer()} | {:error, error()}
  def memory_size(server \\ __MODULE__, timeout \\ @default_timeout) do
    GenServer.call(server, :memory_size, timeout)
  catch
    :exit, {:noproc, _} -> {:error, %{code: :graphlaw_not_started, server: server}}
    :exit, {:timeout, _} -> {:error, %{code: :graphlaw_timeout, function: :memory_size}}
  end

  # ---------------------------------------------------------------------
  # Result shaping
  # ---------------------------------------------------------------------

  # `graph_hash`/`graphlaw_version` return a bare string on success and a JSON
  # `{"error": ...}` object on failure.
  defp as_plain_string(raw) do
    case engine_error(raw) do
      {:error, _} = err -> err
      :none -> {:ok, raw}
    end
  end

  defp as_json_map(raw) do
    case engine_error(raw) do
      {:error, _} = err ->
        err

      :none ->
        case JSON.decode(raw) do
          {:ok, decoded} when is_map(decoded) ->
            {:ok, decoded}

          {:ok, other} ->
            {:error, %{code: :unexpected_engine_output, output: other}}

          {:error, reason} ->
            {:error, %{code: :non_json_output, reason: reason, output: raw}}
        end
    end
  end

  defp engine_error(raw) do
    case JSON.decode(raw) do
      {:ok, %{"error" => detail}} -> {:error, %{code: :graphlaw_error, detail: detail}}
      _ -> :none
    end
  end

  # ---------------------------------------------------------------------
  # GenServer
  # ---------------------------------------------------------------------

  @doc """
  Starts the supervised engine instance.

  Options: `:name` (default `#{inspect(__MODULE__)}`; `nil` for an unnamed
  pool member), `:wasm_path`, `:expected_sha256` (`:unpinned` opts out of the
  MANIFEST pin), `:fuel`, `:memory_limit_bytes`, `:recycle_bytes`,
  `:registry` (a duplicate-key `Registry` the host joins under `:members`).
  Never fails to start because of a missing or unloadable artifact — that
  becomes a typed error on every call instead (see the module doc).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name, __MODULE__) do
      {nil, opts} ->
        GenServer.start_link(__MODULE__, opts)

      {name, opts} ->
        GenServer.start_link(__MODULE__, [{:registered_as, name} | opts], name: name)
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = wasm_path(opts)

    case Keyword.get(opts, :registry) do
      nil -> :ok
      registry -> {:ok, _} = Registry.register(registry, :members, nil)
    end

    case load(path, opts) do
      {:ok, state} ->
        state = Map.put(state, :default?, Keyword.get(opts, :registered_as) == __MODULE__)
        publish(state)
        {:ok, state}

      {:error, reason} ->
        if Keyword.get(opts, :registered_as) == __MODULE__,
          do: :persistent_term.erase({__MODULE__, :loaded})

        Logger.warning(
          "AshA2A.GraphLaw.WasmexHost: engine unavailable (#{inspect(reason)}). " <>
            "GraphLaw-backed calls will return typed errors; nothing else is affected."
        )

        {:ok, %{status: {:unavailable, reason}}}
    end
  end

  defp load(path, opts) do
    load_opts = [fuel?: true, expected_sha256: EngineLoad.expected_sha256(opts)]

    with true <- File.exists?(path) or {:error, %{code: :graphlaw_wasm_not_vendored, path: path}},
         {:ok, bytes} <- read_wasm(path),
         {:ok, entry} <- EngineLoad.load("BEAM/WasmexHost", bytes, load_opts),
         base = %{
           status: :loaded,
           path: path,
           entry: entry,
           wasm_sha256: entry.wasm_sha256,
           fuel: config(opts, :fuel, :graphlaw_fuel_per_call, @default_fuel),
           memory_limit:
             config(
               opts,
               :memory_limit_bytes,
               :graphlaw_memory_limit_bytes,
               @default_memory_limit
             ),
           recycle_bytes:
             config(opts, :recycle_bytes, :graphlaw_memory_recycle_bytes, @default_recycle_bytes),
           recycles: 0
         },
         {:ok, state} <- instantiate(base) do
      {:ok, state}
    else
      {:error, _} = err -> err
    end
  end

  defp config(opts, key, env_key, default),
    do: Keyword.get(opts, key) || Application.get_env(:ash_a2a, env_key, default)

  # One fresh WASI store + instance over the cached compiled module.
  defp instantiate(%{entry: entry} = state) do
    limits = %Wasmex.StoreLimits{memory_size: state.memory_limit}

    with {:ok, store} <- Wasmex.Store.new_wasi(WasiAbi.wasi_options(), limits, entry.engine),
         :ok <- Wasmex.StoreOrCaller.set_fuel(store, max(state.fuel, @instantiate_fuel)),
         {:ok, pid} <- Wasmex.start_link(%{store: store, module: entry.module}),
         :ok <- WasiAbi.maybe_initialize(pid, Map.get(entry, :export_names)),
         {:ok, store} <- Wasmex.store(pid),
         {:ok, memory} <- Wasmex.memory(pid) do
      {:ok, Map.merge(state, %{pid: pid, store: store, memory: memory})}
    else
      {:error, _} = err -> err
      other -> {:error, %{code: :graphlaw_instantiation_failed, detail: other}}
    end
  end

  # Replaces the instance in-process (the mailbox survives). The old instance
  # is unlinked and killed first so its exit cannot race the new one.
  defp recycle(%{pid: old} = state, reason) do
    Process.unlink(old)
    Process.exit(old, :kill)

    :telemetry.execute(
      [:ash_a2a, :graphlaw, :host, :recycle],
      %{system_time: System.system_time()},
      %{wasm_sha256: state.wasm_sha256, reason: reason}
    )

    case instantiate(state) do
      {:ok, fresh} ->
        %{fresh | recycles: state.recycles + 1}

      {:error, error} ->
        unavailable = %{
          status: {:unavailable, %{code: :graphlaw_instantiation_failed, detail: error}},
          default?: state.default?
        }

        publish(unavailable)
        unavailable
    end
  end

  defp read_wasm(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, %{code: :graphlaw_wasm_unreadable, path: path, reason: reason}}
    end
  end

  defp transact(server, fun, args, timeout) do
    with {:ok, target} <- route(server) do
      GenServer.call(target, {:transact, fun, args, timeout}, call_timeout(timeout, 1, args))
    end
  catch
    :exit, {:noproc, _} ->
      {:error, %{code: :graphlaw_not_started, server: server}}

    :exit, {:timeout, _} ->
      {:error, %{code: :graphlaw_timeout, function: fun, timeout: timeout}}
  end

  @doc """
  Runs several raw engine calls in ONE host transaction sequence (one
  `handle_call/3`, no interleaving), returning the raw result strings in
  order: `[{"graph_hash", [ttl]}, {"graphlaw_version", []}]` ->
  `{:ok, [hash, version]}`. The first failure stops the batch.

  Raw means undecoded: an engine error comes back as its `{"error": ...}`
  JSON string, exactly as the node shims return it, so callers keep one
  decoding path across hosts.
  """
  @spec raw_many([{String.t(), [String.t()]}], GenServer.server(), timeout()) ::
          {:ok, [String.t()]} | {:error, error()} | {:error, encoding_error()}
  def raw_many(calls, server \\ __MODULE__, timeout \\ @default_timeout) when is_list(calls) do
    args = Enum.flat_map(calls, fn {_fun, call_args} -> call_args end)

    with :ok <- Enum.reduce_while(args, :ok, &utf8_step/2),
         {:ok, target} <- route(server) do
      GenServer.call(
        target,
        {:transact_many, calls, timeout},
        call_timeout(timeout, length(calls), args)
      )
    end
  catch
    :exit, {:noproc, _} ->
      {:error, %{code: :graphlaw_not_started, server: server}}

    :exit, {:timeout, _} ->
      {:error, %{code: :graphlaw_timeout, function: :raw_many, timeout: timeout}}
  end

  defp utf8_step(arg, :ok) do
    case ensure_utf8(arg) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  @doc """
  `%{wasm_sha256: digest, path: path, recycles: n}` for a loaded host, or the
  typed unavailability reason.
  """
  @spec info(GenServer.server(), timeout()) :: {:ok, map()} | {:error, error()}
  def info(server \\ __MODULE__, timeout \\ @default_timeout) do
    GenServer.call(server, :info, timeout)
  catch
    :exit, {:noproc, _} -> {:error, %{code: :graphlaw_not_started, server: server}}
    :exit, {:timeout, _} -> {:error, %{code: :graphlaw_timeout, function: :info}}
  end

  # The default name routes to the least-loaded member of a running
  # `AshA2A.GraphLaw.WasmexPool`; any explicit server is used as given. Either
  # way a target whose mailbox is already at the shedding bound is refused.
  defp route(__MODULE__ = server) do
    target = AshA2A.GraphLaw.WasmexPool.pick() || server
    shed(target)
  end

  defp route(server), do: shed(server)

  @doc "Per-member mailbox shed ceiling: `config :ash_a2a, :graphlaw_max_queue` (default `64`)."
  def max_queue, do: Application.get_env(:ash_a2a, :graphlaw_max_queue, @default_max_queue)

  defp shed(target) do
    max = max_queue()

    case GenServer.whereis(target) do
      pid when is_pid(pid) ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, len} when len >= max ->
            {:error, %{code: :graphlaw_saturated, queue: len, max_queue: max}}

          _ ->
            {:ok, pid}
        end

      _ ->
        {:ok, target}
    end
  end

  # The caller must outlive every inner step it is waiting on: the real call
  # (`timeout` + 1 s reply margin) plus, per engine call, the ABI helper steps
  # (claim, one malloc per argument, free, release), each bounded by
  # `@abi_timeout` + 1 s. Strictly greater than their sum, so a slow engine
  # call surfaces as the host's typed error, never as a caller timeout while
  # the instance is still mid-transaction.
  defp call_timeout(:infinity, _calls, _args), do: :infinity

  defp call_timeout(timeout, calls, args) when is_integer(timeout) do
    steps = calls * 3 + length(args)
    calls * (timeout + 1_000) + steps * (@abi_timeout + 1_000) + 1_000
  end

  @impl true
  def handle_call(:status, _from, %{status: :loaded} = state) do
    {:reply, {:ok, :loaded}, state}
  end

  def handle_call(:status, _from, %{status: {:unavailable, reason}} = state) do
    {:reply, {:error, reason}, state}
  end

  def handle_call(:info, _from, %{status: :loaded} = state) do
    {:reply, {:ok, Map.take(state, [:wasm_sha256, :path, :recycles])}, state}
  end

  def handle_call(:info, _from, %{status: {:unavailable, reason}} = state) do
    {:reply, {:error, reason}, state}
  end

  def handle_call({:call_op, _, _}, _from, %{status: {:unavailable, reason}} = state) do
    {:reply, {:error, reason}, state}
  end

  def handle_call({:transact, _, _, _}, _from, %{status: {:unavailable, reason}} = state) do
    {:reply, {:error, reason}, state}
  end

  def handle_call({:transact_many, _, _}, _from, %{status: {:unavailable, reason}} = state) do
    {:reply, {:error, reason}, state}
  end

  def handle_call({:call_op, request, timeout}, _from, %{status: :loaded} = state) do
    :ok = Wasmex.StoreOrCaller.set_fuel(state.store, state.fuel)
    result = WasiAbi.call_op(state, request, timeout)
    AshA2A.GraphLaw.EngineTelemetry.emit("BEAM/WasmexHost", state.wasm_sha256, Map.get(request, "op", "op"), result)
    {:reply, result, maybe_recycle(state, result)}
  end

  def handle_call({:transact, fun, args, timeout}, _from, %{status: :loaded} = state) do
    {result, state} = run_transaction(state, fun, args, timeout)
    {:reply, result, state}
  end

  def handle_call({:transact_many, calls, timeout}, _from, %{status: :loaded} = state) do
    {results, state} =
      Enum.reduce_while(calls, {[], state}, fn {fun, args}, {acc, st} ->
        case run_transaction(st, fun, args, timeout) do
          {{:ok, raw}, st} when st.status == :loaded -> {:cont, {[raw | acc], st}}
          {{:ok, _raw}, st} -> {:halt, {{:error, st.status}, st}}
          {{:error, _} = err, st} -> {:halt, {err, st}}
        end
      end)

    reply =
      case results do
        list when is_list(list) -> {:ok, Enum.reverse(list)}
        {:error, _} = err -> err
      end

    {:reply, reply, state}
  end

  def handle_call(
        :memory_size,
        _from,
        %{status: :loaded, store: store, memory: memory} = state
      ) do
    {:reply, {:ok, Wasmex.Memory.size(store, memory)}, state}
  end

  def handle_call(:memory_size, _from, %{status: {:unavailable, reason}} = state) do
    {:reply, {:error, reason}, state}
  end

  @impl true
  def terminate(_reason, state) do
    if Map.get(state, :default?), do: :persistent_term.erase({__MODULE__, :loaded})
    :ok
  end

  # The default-named host publishes its loaded digest so routing
  # (`loaded_sha256/0`) never has to queue a `:status` call behind a running
  # transaction. Only written on a load/unload edge, never per call.
  defp publish(%{default?: true, status: :loaded, wasm_sha256: sha, path: path}),
    do: :persistent_term.put({__MODULE__, :loaded}, {sha, Path.expand(path)})

  defp publish(%{default?: true}), do: :persistent_term.erase({__MODULE__, :loaded})
  defp publish(_state), do: :ok

  @doc """
  The pinned SHA-256 the default-named host has loaded, or `nil` when it is
  not running or not loaded. Lock-free: no call to the host.
  """
  @spec loaded_sha256() :: String.t() | nil
  def loaded_sha256 do
    case loaded() do
      {sha, _path} -> sha
      nil -> nil
    end
  end

  @doc """
  `{sha256, expanded_wasm_path}` of the default-named host's loaded engine,
  or `nil`. Transports use the path to decide whether the warm host is a
  truthful answer: only when THEIR resolved wasm path is the one it loaded.
  """
  @spec loaded() :: {String.t(), String.t()} | nil
  def loaded do
    with {sha, path} <- :persistent_term.get({__MODULE__, :loaded}, nil),
         pid when is_pid(pid) <- Process.whereis(__MODULE__) do
      {sha, path}
    else
      nil -> nil
    end
  end

  @doc "Whether the default host has loaded exactly the wasm at `path`."
  @spec serves?(String.t()) :: boolean()
  def serves?(path) when is_binary(path) do
    case loaded() do
      {_sha, loaded_path} -> loaded_path == Path.expand(path)
      nil -> false
    end
  end

  # The instance died outside a call (it is linked and this host traps exits):
  # replace it rather than dying with it.
  @impl true
  def handle_info({:EXIT, pid, reason}, %{status: :loaded, pid: pid} = state) do
    {:noreply, recycle(state, {:instance_exit, inspect(reason, limit: 5)})}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(_msg, state), do: {:noreply, state}

  @recycle_codes [:graphlaw_call_failed, :graphlaw_call_exited, :graphlaw_abi_failure]

  defp run_transaction(state, fun, args, timeout) do
    :ok = Wasmex.StoreOrCaller.set_fuel(state.store, state.fuel)
    result = do_transact(state, fun, args, timeout)
    AshA2A.GraphLaw.EngineTelemetry.emit("BEAM/WasmexHost", state.wasm_sha256, fun, result)
    {result, maybe_recycle(state, result)}
  end

  defp maybe_recycle(state, {:error, %{code: code}}) when code in @recycle_codes,
    do: recycle(state, code)

  defp maybe_recycle(%{store: store, memory: memory} = state, _result) do
    if Wasmex.Memory.size(store, memory) > state.recycle_bytes,
      do: recycle(state, :memory_high_water),
      else: state
  end

  defp do_transact(state, fun, args, timeout) do
    WasiAbi.call_named(state, fun, args, timeout)
  end





  # A direct call into the Wasmex GenServer so the native interrupt deadline
  # and the caller deadline differ: the native epoch interrupt fires first and
  # comes back as `{:error, _}`, and the caller waits 1 s longer. Any exit
  # (the instance crashed, or the reply still lost the race) is caught and
  # typed here -- it must never propagate into this host's `handle_call/3`.
end
