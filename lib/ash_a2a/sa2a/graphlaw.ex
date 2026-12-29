# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SA2A.Graphlaw do
  @moduledoc """
  Real subprocess invocation of the real praxis-graphlaw wasm over the real SA2A
  conformance corpus.

  Mirrors `AshA2A.Planning.HddlSolver`'s established pattern exactly: shell out
  to a real OS subprocess via `AshA2A.SafeExec` (closed allowlist, argv only), decode its real stdout JSON with
  the built-in `JSON` module (this repo's convention, never `Jason` at a native
  boundary), and return `{:error, %{code: ...}}` for every real failure mode
  rather than raising. Nothing here simulates, stubs, or hand-constructs an
  engine result: every `{:ok, measured}` this returns came out of the real
  GraphLaw wasm executing.

  ## Why a Node subprocess and not an in-BEAM wasm runtime

  Measured, and the reason this is a subprocess rather than a NIF: the prebuilt
  `praxis_graphlaw_wasm_bg.wasm` ships with wasm-bindgen glue targeted at a
  BUNDLER, so its `.js` shim does not load under plain Node ESM, let alone from
  the BEAM. `priv/sa2a_graphlaw/verify.mjs` therefore instantiates the wasm
  directly and implements the wasm-bindgen ABI by hand. That driver is host
  agnostic -- an in-BEAM runtime (`wasmex`, which wraps Wasmtime) can implement
  the identical ABI against the identical artifact, and doing so is the natural
  next step. This module is the boundary that step would replace; the corpus and
  its expectations do not change when it does.

  ## Availability

  `available?/1` reports whether a real `node` binary and the real pinned wasm
  are both present. Callers degrade to a **named, visible skip**, never to a
  stubbed result: a fabricated engine answer would defeat the entire point of a
  portability corpus.
  """

  alias AshA2A.GraphLaw.EngineLoad

  @wasm_env_var "SA2A_GRAPHLAW_WASM"

  @doc """
  Resolves the pinned wasm path: `opts[:wasm_path]`, else the
  `SA2A_GRAPHLAW_WASM` environment variable, else
  `Application.get_env(:ash_a2a, :sa2a_graphlaw_wasm)`, else the vendored,
  git-tracked, MANIFEST-pinned artifact `AshA2A.GraphLaw.wasm_path/0`
  (`priv/graphlaw/praxis_graphlaw.wasm`).

  The default is the vendored copy, not a path under a developer home: that
  artifact is present in every checkout and in the published package, so the
  engine is reachable without a sibling `praxis` workspace.
  """
  @spec wasm_path(keyword()) :: String.t()
  def wasm_path(opts \\ []) do
    [
      Keyword.get(opts, :wasm_path),
      System.get_env(@wasm_env_var),
      Application.get_env(:ash_a2a, :sa2a_graphlaw_wasm)
    ]
    |> Enum.find(&(is_binary(&1) and &1 != "")) ||
      AshA2A.GraphLaw.wasm_path()
  end

  @doc "Path to the committed Node driver that implements the wasm-bindgen ABI."
  @spec driver_path() :: String.t()
  def driver_path do
    case :code.priv_dir(:ash_a2a) do
      {:error, :bad_name} ->
        Path.expand("../../../priv/sa2a_graphlaw/verify.mjs", __DIR__)

      priv ->
        Path.join([to_string(priv), "sa2a_graphlaw", "verify.mjs"])
    end
  end

  @doc """
  Whether a real run is possible here: a real `node` on PATH, the real driver on
  disk, and the real pinned wasm on disk.

  Returns `:ok` or `{:unavailable, reason}` -- a reason, not a bare boolean, so a
  skip says which of the three is missing.
  """
  @spec available?(keyword()) :: :ok | {:unavailable, atom()}
  def available?(opts \\ []) do
    cond do
      System.find_executable("node") == nil -> {:unavailable, :node_not_installed}
      not regular_file?(driver_path()) -> {:unavailable, :driver_missing}
      not regular_file?(wasm_path(opts)) -> {:unavailable, :wasm_not_built}
      true -> :ok
    end
  end

  defp regular_file?(path) when is_binary(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> true
      _ -> false
    end
  end

  defp regular_file?(_), do: false

  @doc """
  Really runs the real wasm over the real corpus directory and returns the
  decoded measurements.

  Returns `{:ok, map}` iff the subprocess exits `0`, its stdout decodes as JSON,
  and that JSON carries no `"error"` key. Every other real outcome is
  `{:error, map}` with a `:code`:

    * `:sa2a_graphlaw_unavailable` -- node, driver or wasm missing
    * `:sa2a_graphlaw_nonzero_exit`
    * `:sa2a_graphlaw_non_json_stdout`
    * `:sa2a_graphlaw_driver_error`
    * `:graphlaw_wasm_digest_mismatch` -- wasm bytes or Node-reported digest differ from the pin
    * `:graphlaw_wasm_unpinned_refused` -- `:unpinned` requested without `:graphlaw_allow_unpinned`
  """
  @spec measure(String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def measure(corpus_dir, opts \\ []) when is_binary(corpus_dir) do
    case available?(opts) do
      {:unavailable, reason} ->
        {:error, %{code: :sa2a_graphlaw_unavailable, detail: reason}}

      :ok ->
        run(corpus_dir, opts)
    end
  end

  defp run(corpus_dir, opts) do
    wasm = wasm_path(opts)

    with :ok <- check_pin(wasm, opts),
         {:ok, %{output: stdout, exit: exit_code}} <- exec_node(corpus_dir, wasm),
         {:ok, decoded} <- decode(stdout, exit_code),
         :ok <- check_reported_digest(decoded, opts) do
      {:ok, decoded}
    end
  end

  defp exec_node(corpus_dir, wasm) do
    case AshA2A.SafeExec.run(
           :node,
           [{:path, driver_path()}, {:path, corpus_dir}, {:path, wasm}]
         ) do
      {:ok, result} ->
        {:ok, result}

      {:error, %{code: code} = detail} ->
        {:error, %{code: :sa2a_graphlaw_unavailable, detail: code, safe_exec: detail}}
    end
  end

  defp check_pin(wasm, opts) do
    expected = EngineLoad.expected_sha256(opts)

    case File.read(wasm) do
      {:ok, bytes} ->
        digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
        EngineLoad.check_digest(digest, expected)

      {:error, reason} ->
        {:error, %{code: :sa2a_graphlaw_unavailable, detail: {:wasm_unreadable, reason}}}
    end
  end

  defp check_reported_digest(decoded, opts) do
    expected = EngineLoad.expected_sha256(opts)

    case {Map.get(decoded, "wasm_sha256"), expected} do
      {reported, _} when is_binary(reported) ->
        EngineLoad.check_digest(reported, expected)

      {_missing, :unpinned} ->
        EngineLoad.check_digest("", :unpinned)

      {missing, expected} ->
        {:error, %{code: :graphlaw_wasm_digest_mismatch, expected: expected, actual: missing}}
    end
  end

  defp decode(stdout, exit_code) do
    # Decode BEFORE consulting the exit code: the driver reports every fault it
    # can name as a JSON `{"error": ...}` on stdout AND a non-zero exit, and the
    # named message is strictly more useful than the number.
    case JSON.decode(stdout) do
      {:ok, %{"error" => message}} ->
        {:error, %{code: :sa2a_graphlaw_driver_error, detail: message, exit: exit_code}}

      {:ok, decoded} when is_map(decoded) and exit_code == 0 ->
        {:ok, decoded}

      {:ok, _decoded} ->
        {:error, %{code: :sa2a_graphlaw_nonzero_exit, detail: %{exit: exit_code}}}

      _ ->
        {:error,
         %{
           code: :sa2a_graphlaw_non_json_stdout,
           detail: %{exit: exit_code, stdout: String.slice(stdout, 0, 500)}
         }}
    end
  end
end
