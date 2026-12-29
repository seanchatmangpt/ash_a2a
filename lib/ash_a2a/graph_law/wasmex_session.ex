# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.GraphLaw.WasmexSession do
  @moduledoc """
  Runtime A of the SA2A conformance court: the **in-BEAM** WebAssembly host.

  Loads `graphlaw.wasm` into a real `:wasmex` WASI preview1 instance
  (Wasmtime engine, reached through a Rustler NIF) running inside this BEAM
  node, and calls GraphLaw operations over `gl_alloc`/`gl_call`/`gl_free`.
  """

  @behaviour AshA2A.GraphLaw.Runtime

  alias AshA2A.GraphLaw.{EngineLoad, EngineTelemetry, Runtime, WasiAbi}

  @arity %{
    graphlaw_version: 0,
    validate_all: 5,
    graph_hash: 1,
    run_hooks: 2
  }

  @doc false
  def __sa2a_refusal_codes__,
    do: %{graphlaw_call_trapped: :blocked_resource, graphlaw_call_exited: :blocked_resource}

  @impl true
  def host_id, do: "BEAM/Wasmex"

  @impl true
  def engine_id, do: "wasmtime"

  @impl true
  def available?(opts \\ []) do
    path = Runtime.wasm_path(opts)

    cond do
      not Code.ensure_loaded?(Wasmex) ->
        {:error,
         %{
           code: :wasmex_unavailable,
           message: "the :wasmex dependency is not loaded in this runtime"
         }}

      not File.exists?(path) ->
        {:error,
         %{
           code: :graphlaw_wasm_not_found,
           path: path,
           message:
             "GraphLaw wasm not found at #{path}. Copy graphlaw.wasm or set :graphlaw_wasm_path / GRAPHLAW_WASM."
         }}

      true ->
        :ok
    end
  end

  @impl true
  def open(opts \\ []) do
    with :ok <- available?(opts),
         path = Runtime.wasm_path(opts),
         {:ok, bytes} <- read_wasm(path) do
      case start_instance(bytes, path, opts) do
        {:ok, pid, digest, import_names} ->
          {:ok, store} = Wasmex.store(pid)
          {:ok, memory} = Wasmex.memory(pid)

          {:ok,
           %{
             session: %{
               pid: pid,
               store: store,
               memory: memory,
               wasm_path: path,
               bounded?: bounded?(opts),
               call_timeout_ms: Keyword.get(opts, :call_timeout_ms, 5_000),
               module_imports: import_names,
               wasm_sha256: digest
             },
             wasm_digest: digest
           }}

        {:error, %{code: code} = refused}
        when code in [
               :graphlaw_import_surface_mismatch,
               :graphlaw_wasm_invalid,
               :graphlaw_wasm_digest_mismatch
             ] ->
          {:error, Map.put(refused, :path, path)}

        {:error, reason} ->
          {:error, %{code: :wasmex_instantiate_failed, reason: inspect(reason), path: path}}
      end
    end
  end

  defp read_wasm(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, posix} -> {:error, %{code: :wasm_unreadable, reason: posix, path: path}}
    end
  end

  defp bounded?(opts),
    do: Enum.any?([:fuel, :memory_limit_bytes], &Keyword.has_key?(opts, &1))

  defp start_instance(bytes, path, opts) do
    fuel? = bounded?(opts)
    load_opts = [fuel?: fuel?, expected_sha256: expected_sha256(path, opts)]

    with {:ok, entry} <- EngineLoad.load(host_id(), bytes, load_opts),
         {:ok, store} <- new_store(entry.engine, fuel?, opts),
         {:ok, pid} <- Wasmex.start_link(%{store: store, module: entry.module}),
         :ok <- WasiAbi.maybe_initialize(pid, Map.get(entry, :export_names)) do
      names = if fuel?, do: entry.import_names, else: nil
      {:ok, pid, entry.wasm_sha256, names}
    end
  end

  defp new_store(engine, false, _opts), do: Wasmex.Store.new_wasi(WasiAbi.wasi_options(), nil, engine)

  defp new_store(engine, true, opts) do
    limits = %Wasmex.StoreLimits{memory_size: Keyword.get(opts, :memory_limit_bytes)}

    with {:ok, store} <- Wasmex.Store.new_wasi(WasiAbi.wasi_options(), limits, engine),
         :ok <- Wasmex.StoreOrCaller.set_fuel(store, Keyword.get(opts, :fuel, 0)),
         do: {:ok, store}
  end

  defp expected_sha256(path, opts) do
    cond do
      Keyword.has_key?(opts, :expected_sha256) ->
        Keyword.fetch!(opts, :expected_sha256)

      Keyword.has_key?(opts, :wasm_path) and
          Path.expand(path) != Path.expand(AshA2A.GraphLaw.wasm_path()) ->
        :unpinned

      true ->
        EngineLoad.expected_sha256(opts)
    end
  end

  @doc "The pinned WASI preview1 host-import surface, as sorted `\"module::name\"` strings."
  @spec pinned_imports() :: [String.t()]
  def pinned_imports, do: EngineLoad.pinned_imports()

  @doc "Fuel left in a bounded session's store (`nil` for an unbounded one)."
  @spec fuel_remaining(map()) :: non_neg_integer() | nil
  def fuel_remaining(%{bounded?: true, store: store}) do
    case Wasmex.StoreOrCaller.get_fuel(store) do
      {:ok, fuel} -> fuel
      _ -> nil
    end
  end

  def fuel_remaining(_session), do: nil

  @doc "Current linear-memory size in bytes."
  @spec memory_bytes(map()) :: non_neg_integer() | nil
  def memory_bytes(%{store: store, memory: memory}), do: Wasmex.Memory.size(store, memory)

  @doc """
  Verifies `binary` is valid UTF-8 before it crosses the WASM ABI boundary.
  """
  @spec ensure_utf8(binary()) :: :ok | {:error, {:invalid_encoding, non_neg_integer()}}
  def ensure_utf8(binary) when is_binary(binary),
    do: AshA2A.Semantic.CanonicalGraph.ensure_utf8(binary)

  @impl true
  def call(session, fun, args) when is_atom(fun) and is_list(args) do
    case Map.fetch(@arity, fun) do
      :error ->
        {:error, %{code: :graphlaw_unknown_function, function: fun}}

      {:ok, expected} ->
        if length(args) != expected do
          {:error,
           %{code: :graphlaw_arity_mismatch, function: fun, expected: expected, got: length(args)}}
        else
          case Enum.reduce_while(args, :ok, &utf8_step/2) do
            :ok ->
              name = Atom.to_string(fun)
              timeout = Map.get(session, :call_timeout_ms, 5_000)
              result = WasiAbi.call_named(session, name, args, timeout)
              EngineTelemetry.emit(host_id(), Map.get(session, :wasm_sha256), name, result)
              result

            {:error, {:invalid_encoding, offset}} ->
              {:error, %{code: :invalid_encoding, function: fun, byte_offset: offset}}
          end
        end
    end
  end

  defp utf8_step(arg, :ok) when is_binary(arg) do
    case ensure_utf8(arg) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp utf8_step(_arg, :ok), do: {:cont, :ok}

  @impl true
  def close(%{pid: pid}) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end
end
