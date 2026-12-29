# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Semantic.GraphLaw do
  @moduledoc """
  Port to the real `praxis-graphlaw` semantic engine.

  `ash_a2a` deliberately owns no SHACL/ShEx/Datalog/N3/SPARQL implementation
  and no RDF canonicalization. Those already exist, in Rust, in
  `praxis-graphlaw` (native N3, Datalog, SPARQL 1.1, SHACL, ShEx; its RDFC-1.0
  via `oxrdf` `rdfc-10` exists in the engine but is not wired to any wasm
  export). Elixir's job at this boundary is envelope, standing, refusal
  typing, authority, receipts and admission orchestration -- not validation.
  This module is the seam between the two. RFC S12 canonical graph identity
  is taken in-BEAM from the RDF.ex dependency by
  `AshA2A.Semantic.CanonicalGraph`, because the engine's wasm `graph_hash` is
  not RDFC-1.0.

  The engine is reached as a real WebAssembly module
  (`praxis_graphlaw.wasm`, wasm-bindgen bundler target). The default
  implementation is `AshA2A.Semantic.GraphLaw.WasmexHost`, the warm in-BEAM
  Wasmtime host (PERF-01: ~0.5 ms a call instead of ~100 ms for a `node`
  spawn). `AshA2A.Semantic.GraphLaw.Wasm` -- a real `node` subprocess over
  `priv/graphlaw/graphlaw_host_peer.mjs` -- remains available as the second,
  independent runtime for cross-runtime courts.

  ## Why this is a behaviour

  Cross-peer portability (the SA2A claim) is about two *runtimes* agreeing
  while running the *same* wasm. A behaviour lets two peers in one test be
  wired to two separately-configured, independently-instantiated engine
  runners over the same wasm bytes, which is precisely the shape the claim
  needs. It is not an invitation to substitute a mock: every implementation
  shipped here executes the real engine.

  ## Fail-closed

  Every call returns a typed result. When the engine cannot be reached at
  all the answer is `{:error, %{code: :graphlaw_unavailable}}` -- never a
  silent pass. A caller that cannot run admission must refuse standing, not
  assume it.
  """

  @typedoc "A typed refusal from the port itself (not a semantic verdict)."
  @type refusal :: %{required(:code) => atom(), required(:detail) => String.t()}

  @typedoc """
  The real decoded `validate_all` report. Keys are the engine's own:
  `"graph_hash"`, `"dialects"` (each with `"dialect"`/`"status"`/`"detail"`),
  `"hooks"`, `"replay"`.
  """
  @type report :: map()

  @callback version() :: {:ok, String.t()} | {:error, refusal()}
  @callback graph_hash(String.t()) :: {:ok, String.t()} | {:error, refusal()}
  @callback validate(String.t(), String.t()) :: {:ok, report()} | {:error, refusal()}
  @callback validate_many([{String.t(), String.t()}]) :: {:ok, [report()]} | {:error, refusal()}
  @optional_callbacks validate_many: 1

  @doc """
  Returns the configured engine implementation.

  Defaults to `AshA2A.Semantic.GraphLaw.WasmexHost`, the warm in-BEAM host,
  whenever it has loaded the same wasm the peer transport resolves.
  Behaviour change (PERF-01): the default was the per-call `node` runner
  `AshA2A.Semantic.GraphLaw.Wasm`; select it explicitly with
  `config :ash_a2a, :graph_law, AshA2A.Semantic.GraphLaw.Wasm`.
  """
  @spec impl(keyword()) :: module()
  def impl(opts \\ []) do
    Keyword.get(opts, :graph_law) || Application.get_env(:ash_a2a, :graph_law) || default_impl()
  end

  # The warm host is the default only while it truthfully serves the bytes
  # the peer transport is configured for: a configured
  # `AshA2A.Semantic.GraphLaw.Wasm` `:wasm_path` (or `GRAPHLAW_WASM`) naming
  # other bytes, or a host that is not loaded, selects the node runner, which
  # then answers for exactly those bytes (including its fail-closed
  # `:graphlaw_unavailable`).
  defp default_impl do
    if AshA2A.GraphLaw.WasmexHost.serves?(AshA2A.Semantic.GraphLaw.Wasm.wasm_path()),
      do: AshA2A.Semantic.GraphLaw.WasmexHost,
      else: AshA2A.Semantic.GraphLaw.Wasm
  end

  @spec version(keyword()) :: {:ok, String.t()} | {:error, refusal()}
  def version(opts \\ []), do: impl(opts).version()

  @spec graph_hash(String.t(), keyword()) :: {:ok, String.t()} | {:error, refusal()}
  def graph_hash(ttl, opts \\ []) when is_binary(ttl), do: impl(opts).graph_hash(ttl)

  @spec validate(String.t(), String.t(), keyword()) :: {:ok, report()} | {:error, refusal()}
  def validate(ttl, shapes, opts \\ []) when is_binary(ttl) and is_binary(shapes),
    do: impl(opts).validate(ttl, shapes)

  @doc """
  Validates several `{ttl, shapes}` pairs, in order (PERF-07). Uses the
  implementation's own batch (one engine round trip for the in-BEAM host)
  when it has one; otherwise calls `validate/2` per pair and stops at the
  first failure. The reports are the same as `validate/3`'s, pair by pair.
  """
  @spec validate_many([{String.t(), String.t()}], keyword()) ::
          {:ok, [report()]} | {:error, refusal()}
  def validate_many(pairs, opts \\ []) when is_list(pairs) do
    module = impl(opts)

    if Code.ensure_loaded?(module) and function_exported?(module, :validate_many, 1) do
      module.validate_many(pairs)
    else
      pairs
      |> Enum.reduce_while({:ok, []}, fn {ttl, shapes}, {:ok, acc} ->
        case module.validate(ttl, shapes) do
          {:ok, report} -> {:cont, {:ok, [report | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, reports} -> {:ok, Enum.reverse(reports)}
        error -> error
      end
    end
  end

  @doc """
  Reduces a real engine report to a single admission verdict.

  A dialect the engine reports as `"REFUSED"` refuses the whole graph.
  `"UNSUPPORTED"` and `"PROFILE_NOT_ADMITTED"` are *not* refusals and are
  *not* admissions either -- they mean that dialect was not exercised (no
  shapes supplied, no profile supplied). They are carried through to the
  caller rather than silently collapsed, because `UNSUPPORTED != REFUSED`.

  Returns `{:admitted, graph_hash}` or `{:refused, code, detail}`.

  ## Replay divergence: the token the engine really emits

  The replay branch is gated on the engine's *own* vocabulary, read out of
  the real vendored artifact rather than out of prose. `praxis_graphlaw.wasm`
  (3,249,361 bytes) carries exactly one contiguous status-enum string table:

      ADMITTEDREFUSEDUNSUPPORTEDREPLAY_MISMATCHHASH_MISMATCHPROFILE_NOT_ADMITTED

  The Rust side assigns the replay slot `Admitted` or `ReplayMismatch`, and
  the DTO serializes `SCREAMING_SNAKE_CASE`, so a real replay divergence
  arrives as `"REPLAY_MISMATCH"` -- never as `"REFUSED"`. An earlier revision
  of this function tested `replay_status == "REFUSED"`, a token the engine
  never emits for replay: the branch was unreachable and real replay
  divergence was admitted silently.

  This is now written fail-closed rather than as a list of known-bad tokens.
  `"dialects"` must be a non-empty list with every entry status in
  `["ADMITTED", "UNSUPPORTED", "PROFILE_NOT_ADMITTED"]`. For `"replay"`, only
  `"ADMITTED"` (with matching non-empty `"first_hash" == "second_hash"`) or
  `"UNSUPPORTED"` / `"PROFILE_NOT_ADMITTED"` pass. An absent `"dialects"` or
  `"replay"` section, mismatched replay hashes, `"REPLAY_MISMATCH"`,
  `"HASH_MISMATCH"`, `"REFUSED"`, or any token a future engine build
  introduces that this module has never seen refuses. A status this module
  cannot interpret is not evidence of agreement.
  """
  @replay_agreement ["ADMITTED", "UNSUPPORTED", "PROFILE_NOT_ADMITTED"]

  @spec verdict(report()) :: {:admitted, String.t()} | {:refused, atom(), String.t()}
  def verdict(%{} = report) do
    dialects = Map.get(report, "dialects")
    replay = Map.get(report, "replay")
    replay_status = if is_map(replay), do: Map.get(replay, "status")
    graph_hash = Map.get(report, "graph_hash")

    non_agreement =
      if is_list(dialects) do
        Enum.reject(dialects, fn dialect ->
          is_map(dialect) and Map.get(dialect, "status") in @replay_agreement
        end)
      else
        []
      end

    cond do
      not is_list(dialects) or dialects == [] ->
        {:refused, :semantic_shape_violation, "engine returned no dialect verdicts"}

      non_agreement != [] ->
        detail = format_non_agreement_dialects(non_agreement)
        {:refused, :semantic_shape_violation, detail}

      not replay_ok?(replay) ->
        {:refused, :semantic_replay_divergence,
         "engine replay status #{inspect(replay_status)} is not an agreement: " <>
           "#{inspect(replay)}"}

      not is_binary(graph_hash) or graph_hash == "" ->
        {:refused, :semantic_graph_unhashable, "engine returned no graph_hash"}

      true ->
        {:admitted, graph_hash}
    end
  end

  defp format_non_agreement_dialects(dialects) do
    Enum.map_join(dialects, "; ", fn
      %{} = dialect ->
        d_name = Map.get(dialect, "dialect")
        d_status = Map.get(dialect, "status")
        d_detail = Map.get(dialect, "detail")

        cond do
          d_status == "REFUSED" and is_binary(d_detail) and d_detail != "" ->
            "#{d_name}: #{d_detail}"

          is_binary(d_detail) and d_detail != "" ->
            "#{d_name} (#{d_status}): #{d_detail}"

          true ->
            "#{d_name}: #{inspect(d_status)}"
        end

      other ->
        "invalid dialect entry: #{inspect(other)}"
    end)
  end

  # Fail-closed replay agreement: absent replay sections refuse, and
  # "ADMITTED" requires matching non-empty first_hash == second_hash.
  defp replay_ok?(%{"status" => "ADMITTED", "first_hash" => first, "second_hash" => second})
       when is_binary(first) and first != "" and first == second,
       do: true

  defp replay_ok?(%{"status" => status}) when is_binary(status) and status != "ADMITTED",
    do: status in @replay_agreement

  defp replay_ok?(_other), do: false

  @doc """
  The engine status tokens this module accepts as a replay *agreement*.

  Exposed so a test can assert the accepted set against the real vendored
  wasm's own status-enum string table rather than against a comment.
  """
  @spec replay_agreement_tokens() :: [String.t()]
  def replay_agreement_tokens, do: @replay_agreement

  @doc """
  Lists the dialects the engine reported as not exercised.

  Kept separate from `verdict/1` on purpose: a caller must be able to see
  that (for example) SHEX was `UNSUPPORTED` rather than passing, so an
  admission receipt can record what was actually checked instead of implying
  the whole ladder ran.
  """
  @spec unexercised(report()) :: [%{dialect: String.t(), status: String.t()}]
  def unexercised(%{} = report) do
    report
    |> Map.get("dialects", [])
    |> Enum.filter(&(Map.get(&1, "status") in ["UNSUPPORTED", "PROFILE_NOT_ADMITTED"]))
    |> Enum.map(&%{dialect: Map.get(&1, "dialect"), status: Map.get(&1, "status")})
  end
end
