# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.GraphLaw do
  @moduledoc """
  Locations of the vendored GraphLaw semantic law package.

  GraphLaw (`praxis-graphlaw`) is the user's own prior Rust work -- a native
  N3 / Datalog / SPARQL 1.1 / SHACL / ShEx law-state engine. This repository
  **reuses** it as a content-addressed WebAssembly artifact; it deliberately
  does not reimplement any of that validation logic in Elixir.

  The Elixir side owns only: envelope, standing, refusal typing, authority,
  receipts, admission orchestration, and the A2A boundary. Every graph-shaped
  judgement (canonical graph identity, SHACL/ShEx validation, hook evaluation)
  is delegated to the vendored module.

  Nothing in this module (or under `AshA2A.GraphLaw.*`) carries authority.
  A digest, a validation verdict, and a `graph_hash` are all *observations*;
  any real consequence still has to pass `AshA2A.CommandBus`.

  See `docs/explanation/graphlaw-wasm-integration.md`.
  """

  @artifact "graphlaw.wasm"
  @manifest "MANIFEST.json"
  @host "host/graphlaw_host.mjs"

  @doc """
  Absolute path of the vendored law-package directory.

  Resolves via `:code.priv_dir/1` when this app is a compiled dependency, and
  falls back to a path relative to this source file when it is not (for
  example during a bare `mix format`/doc build in a fresh checkout).
  """
  @spec dir() :: String.t()
  def dir do
    case :code.priv_dir(:ash_a2a) do
      {:error, :bad_name} -> Path.expand("../../priv/graphlaw", __DIR__)
      priv -> Path.join(List.to_string(priv), "graphlaw")
    end
  end

  @doc "Absolute path of the vendored `.wasm` artifact."
  @spec wasm_path() :: String.t()
  def wasm_path, do: Path.join(dir(), @artifact)

  @env_var "GRAPHLAW_WASM"

  @doc """
  The one wasm path resolver. Order: `opts[:wasm_path]`, then
  `config :ash_a2a, :graphlaw_wasm_path`, then the single env var
  `GRAPHLAW_WASM`, then the vendored artifact. Blank values are
  skipped; the file's existence is checked:
  `{:error, %{code: :graphlaw_wasm_missing, path: path}}` if absent.
  """
  @spec resolve_wasm_path(keyword()) :: {:ok, String.t()} | {:error, map()}
  def resolve_wasm_path(opts \\ []) do
    path = wasm_path_unchecked(opts)

    if File.regular?(path),
      do: {:ok, path},
      else: {:error, %{code: :graphlaw_wasm_missing, path: path}}
  end

  @doc "Same resolution as `resolve_wasm_path/1`, without the existence check."
  @spec wasm_path_unchecked(keyword()) :: String.t()
  def wasm_path_unchecked(opts \\ []) do
    [
      Keyword.get(opts, :wasm_path),
      Application.get_env(:ash_a2a, :graphlaw_wasm_path),
      System.get_env(@env_var)
    ]
    |> Enum.find(&(is_binary(&1) and &1 != "")) || wasm_path()
  end

  @doc "Absolute path of the vendored `MANIFEST.json`."
  @spec manifest_path() :: String.t()
  def manifest_path, do: Path.join(dir(), @manifest)

  @doc "Absolute path of the dependency-free JS host used to execute the artifact."
  @spec host_path() :: String.t()
  def host_path, do: Path.join(dir(), @host)

  @doc "Absolute path of a named conformance fixture, e.g. `fixture_path(\"base.ttl\")`."
  @spec fixture_path(String.t()) :: String.t()
  def fixture_path(name) when is_binary(name), do: Path.join([dir(), "fixtures", name])

  @doc "Basename of the vendored artifact, as recorded in the manifest."
  @spec artifact_name() :: String.t()
  def artifact_name, do: @artifact

  @doc """
  Corpus fence for wasm export names.

  Admits only function names that appear as `"fn"` in the vendored
  `priv/graphlaw/conformance_vectors.json` suite (the finite set with a
  recorded passing expectation against this artifact). Anything else is
  refused as `:graphlaw_out_of_corpus` with the admitted corpus listed for
  diagnosis. Used by `AshA2A.SA2A.Conformance.fenced_call/4`.
  """
  @spec fence(String.t()) :: :ok | {:error, map()}
  def fence(fun) when is_binary(fun) do
    with {:ok, corpus} <- load_corpus() do
      if fun in corpus do
        :ok
      else
        {:error, %{code: :graphlaw_out_of_corpus, function: fun, corpus: corpus}}
      end
    end
  end

  @doc false
  @spec corpus() :: [String.t()]
  def corpus do
    case load_corpus() do
      {:ok, corpus} -> corpus
      {:error, _} -> []
    end
  end

  @spec load_corpus() :: {:ok, [String.t()]} | {:error, map()}
  defp load_corpus do
    with {:ok, vectors} <- AshA2A.GraphLaw.ConformanceVectors.vectors() do
      corpus =
        vectors
        |> Enum.map(& &1["fn"])
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.sort()

      {:ok, corpus}
    end
  end
end
