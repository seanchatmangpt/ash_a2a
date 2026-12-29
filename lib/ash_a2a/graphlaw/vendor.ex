# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.GraphLaw.Vendor do
  @moduledoc """
  The GraphLaw law-package vendor pipeline (RFC-SA2A-001 S21, S46, S79).

  Turns a `graphlaw` checkout (`~/graphlaw`) into a content-addressed WASI
  preview1 law package under `priv/graphlaw/`. The pipeline is a plain module
  rather than logic embedded in a Mix task, so each hop is independently
  callable and independently testable with real inputs.

  ## Hops

    1. `locate_graphlaw/1` -- resolve the graphlaw checkout (flag, then env, then
       `~/graphlaw`).
    2. `build/2` -- run `cargo build -p graphlaw-wasm --target wasm32-wasip1 --release`
       (or locate the built `graphlaw_wasm.wasm` / `priv/graphlaw.wasm`).
    3. `AshA2A.GraphLaw.WasmHost.probe/1` -- **execute** the freshly built
       artifact. An artifact that has not been run is never vendored.
    4. `install/3` -- copy the accepted artifact into `priv/graphlaw/` and
       write `MANIFEST.json`.

  ## Absent graphlaw checkout is a first-class state, not a crash

  A consumer of `ash_a2a` has the committed artifact and manifest and no
  `graphlaw` checkout whatsoever. `locate_graphlaw/1` returns
  `{:error, %{code: :graphlaw_repo_not_found}}` for them, and nothing else in
  this repository depends on the rebuild path -- `AshA2A.GraphLaw.WasmHost` and
  `mix ash_a2a.verify_graphlaw` operate purely on what is committed.
  """

  alias AshA2A.GraphLaw
  alias AshA2A.GraphLaw.Manifest
  alias AshA2A.GraphLaw.WasmHost

  @wasm_crate "wasm"
  @graphlaw_crate "."
  @default_graphlaw "~/graphlaw"
  @default_target "wasm32-wasip1"

  @doc """
  Resolves the `graphlaw` checkout directory.

  Order: `opts[:graphlaw]`, then `GRAPHLAW_ROOT`, then `~/graphlaw`. Accepted
  only if `<root>/wasm/Cargo.toml` exists.
  """
  @spec locate_graphlaw(keyword()) :: {:ok, String.t()} | {:error, map()}
  def locate_graphlaw(opts \\ []) do
    candidate = opts[:graphlaw] || env_var(opts, "GRAPHLAW_ROOT") || @default_graphlaw

    root = Path.expand(candidate)
    marker = Path.join([root, @wasm_crate, "Cargo.toml"])

    if File.exists?(marker) do
      {:ok, root}
    else
      {:error,
       %{
         code: :graphlaw_repo_not_found,
         message:
           "no graphlaw checkout at #{root} (expected #{marker}). " <>
             "Pass --graphlaw <dir> or set GRAPHLAW_ROOT. This is not fatal for " <>
             "consumers: the committed priv/graphlaw artifact and manifest " <>
             "remain usable without a graphlaw checkout."
       }}
    end
  end

  defp env_var(opts, name) do
    case Keyword.fetch(opts, :env) do
      {:ok, env} when is_map(env) -> Map.get(env, name)
      _ -> System.get_env(name)
    end
  end

  @doc """
  Runs `cargo build -p graphlaw-wasm --target wasm32-wasip1 --release` over
  the `graphlaw` workspace.

  Options: `:target` (default `"wasm32-wasip1"`), `:cargo` (executable path),
  `:target_dir` (value for `CARGO_TARGET_DIR`).

  Returns `{:ok, %{wasm_path: path, target_dir: dir, target: target, log: output}}`.
  Typed errors: `:cargo_not_found`, `:cargo_build_failed`, `:wasm_output_missing`.
  """
  @spec build(String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def build(graphlaw_root, opts \\ []) do
    target = Keyword.get(opts, :target, @default_target)
    exe = Keyword.get(opts, :cargo) || System.get_env("CARGO") || "cargo"
    target_dir = Keyword.get(opts, :target_dir)

    case System.find_executable(exe) do
      nil ->
        {:error,
         %{
           code: :cargo_not_found,
           message: "no `#{exe}` executable on PATH. Install Rust/cargo or set CARGO."
         }}

      cargo ->
        env =
          case target_dir do
            nil -> []
            dir -> [{"CARGO_TARGET_DIR", Path.expand(dir)}]
          end

        args = [
          "build",
          "--release",
          "-p",
          "graphlaw-wasm",
          "--target",
          target
        ]

        {log, code} =
          System.cmd(cargo, args,
            cd: graphlaw_root,
            env: env,
            stderr_to_stdout: true
          )

        effective_target_dir =
          if is_binary(target_dir),
            do: Path.expand(target_dir),
            else: Path.join(graphlaw_root, "target")

        built = Path.join([effective_target_dir, target, "release", "graphlaw_wasm.wasm"])

        cond do
          code != 0 ->
            {:error,
             %{
               code: :cargo_build_failed,
               message: "cargo build exited #{code} for target #{target}",
               log: log
             }}

          not File.exists?(built) ->
            {:error,
             %{
               code: :wasm_output_missing,
               message: "cargo build exited 0 but produced no #{built}",
               log: log
             }}

          true ->
            {:ok,
             %{
               wasm_path: built,
               target_dir: effective_target_dir,
               target: target,
               log: log
             }}
        end
    end
  end

  @doc """
  Copies `wasm_path` into `priv/graphlaw/` and writes `MANIFEST.json`.
  """
  @spec install(String.t(), map(), map(), keyword()) :: {:ok, map()} | {:error, map()}
  def install(wasm_path, probe, provenance, opts \\ []) do
    dest_dir = Keyword.get(opts, :dest_dir, GraphLaw.dir())
    dest = Path.join(dest_dir, GraphLaw.artifact_name())
    manifest_path = Path.join(dest_dir, "MANIFEST.json")

    with {:ok, bytes} <- read_artifact(wasm_path) do
      File.mkdir_p!(dest_dir)
      File.write!(dest, bytes)
      copied = copy_support_files(dest_dir)

      manifest = manifest(bytes, probe, provenance, opts)
      Manifest.write!(manifest, manifest_path)

      {:ok,
       %{
         artifact: dest,
         manifest: manifest_path,
         manifest_body: manifest,
         support_files: copied
       }}
    end
  end

  defp copy_support_files(dest_dir) do
    source = GraphLaw.dir()

    if Path.expand(dest_dir) == Path.expand(source) do
      []
    else
      for relative <-
            ["wasi_abi.mjs", "host/graphlaw_host.mjs" | Enum.map(fixtures(), &"fixtures/#{&1}")],
          File.exists?(Path.join(source, relative)) do
        target = Path.join(dest_dir, relative)
        File.mkdir_p!(Path.dirname(target))
        File.cp!(Path.join(source, relative), target)
        relative
      end
    end
  end

  @doc "Names of the committed conformance fixtures, in probe order."
  @spec fixtures() :: [String.t()]
  def fixtures, do: ["base.ttl", "reordered.ttl", "mutated.ttl"]

  @doc """
  Builds the manifest document for an artifact's bytes, its executed probe,
  and a provenance map.
  """
  @spec manifest(binary(), map(), map(), keyword()) :: map()
  def manifest(bytes, probe, provenance, opts \\ []) do
    %{
      "schema" => Manifest.schema(),
      "abi_version" => 1,
      "artifact" => %{
        "name" => GraphLaw.artifact_name(),
        "bytes" => byte_size(bytes),
        "sha256" => Manifest.sha256_hex(bytes),
        "sha512" => Manifest.sha512_hex(bytes)
      },
      "graphlaw_version" => probe.graphlaw_version,
      "provenance" => provenance,
      "host_abi" => host_abi(probe),
      "verification" => verification(probe, opts)
    }
  end

  @doc """
  Collects provenance from a real `graphlaw` build directory.
  """
  @spec provenance(String.t() | nil, keyword()) :: map()
  def provenance(graphlaw_root, opts \\ []) do
    cwd = tool_version_cwd(graphlaw_root, opts)

    %{
      "graphlaw_root_at_build" => graphlaw_root,
      "graphlaw_git_sha" => git(graphlaw_root, ["rev-parse", "HEAD"]),
      "graphlaw_git_describe" => git(graphlaw_root, ["describe", "--always", "--dirty", "--tags"]),
      "graphlaw_git_dirty" => git_dirty(graphlaw_root),
      "wasm_crate" => "graphlaw-wasm",
      "wasm_crate_version" => crate_version(graphlaw_root, @wasm_crate),
      "graphlaw_crate" => "graphlaw",
      "graphlaw_crate_version" => crate_version(graphlaw_root, @graphlaw_crate),
      "cargo_version" => tool_version(Keyword.get(opts, :cargo, "cargo"), cwd),
      "rustc_version" => tool_version(Keyword.get(opts, :rustc, "rustc"), cwd),
      "tool_version_cwd" => cwd,
      "rust_target" => Keyword.get(opts, :target, @default_target),
      "built_at" => Keyword.get(opts, :built_at) || DateTime.utc_now() |> DateTime.to_iso8601(),
      "vendored_by" => "mix ash_a2a.vendor_graphlaw"
    }
  end

  @doc """
  Reads the crate version out of a `Cargo.toml` without a TOML parser.
  """
  @spec crate_version(String.t() | nil, String.t()) :: String.t() | nil
  def crate_version(nil, _relative), do: nil

  def crate_version(graphlaw_root, relative) do
    path = Path.join([graphlaw_root, relative, "Cargo.toml"])

    with {:ok, body} <- File.read(path),
         [_, version] <- Regex.run(~r/^version\s*=\s*"([^"]+)"/m, body) do
      version
    else
      {:error, _reason} -> nil
      nil -> nil
    end
  end

  defp host_abi(probe) do
    %{
      "note" =>
        "WASI preview1 JSON ABI v1: gl_alloc(len) -> ptr, gl_call(ptr, len) -> (out_ptr << 32 | out_len), gl_free(out_ptr, out_len) -> ().",
      "import_module" => "wasi_snapshot_preview1",
      "imports" => probe.imports,
      "exports" => probe.exports,
      "string_abi" => %{
        "alloc" => "gl_alloc(len: i32) -> i32",
        "call" => "gl_call(ptr: i32, len: i32) -> i64 ((out_ptr << 32) | out_len)",
        "free" => "gl_free(ptr: i32, len: i32) -> ()"
      }
    }
  end

  defp verification(probe, opts) do
    %{
      "verified_at" =>
        Keyword.get(opts, :verified_at) || DateTime.utc_now() |> DateTime.to_iso8601(),
      "method" =>
        "real WebAssembly instantiation and execution via priv/graphlaw/host/graphlaw_host.mjs",
      "graphlaw_version" => probe.graphlaw_version,
      "fixtures" => %{
        "base.ttl" => probe.graph_hash_base,
        "reordered.ttl" => probe.graph_hash_reordered,
        "mutated.ttl" => probe.graph_hash_mutated
      },
      "canonical_order_invariant" => probe.canonical_order_invariant,
      "distinct_graph_distinct_hash" => probe.distinct_graph_distinct_hash
    }
  end

  defp read_artifact(path) do
    case File.read(path) do
      {:ok, bytes} ->
        {:ok, bytes}

      {:error, reason} ->
        {:error,
         %{
           code: :artifact_not_found,
           message: "cannot read built artifact #{path}: #{:file.format_error(reason)}"
         }}
    end
  end

  defp git(nil, _args), do: nil

  defp git(root, args) do
    case System.cmd("git", ["-C", root | args], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  defp git_dirty(nil), do: nil

  defp git_dirty(root) do
    case System.cmd("git", ["-C", root, "status", "--porcelain"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out) != ""
      _ -> nil
    end
  end

  @doc """
  The directory tool versions are measured in: `<graphlaw_root>/wasm` when present.
  """
  @spec tool_version_cwd(String.t() | nil, keyword()) :: String.t()
  def tool_version_cwd(graphlaw_root, opts \\ []) do
    explicit = Keyword.get(opts, :cd)

    derived =
      case graphlaw_root do
        root when is_binary(root) -> Path.join(root, @wasm_crate)
        _ -> nil
      end

    cond do
      is_binary(explicit) -> explicit
      is_binary(derived) and File.dir?(derived) -> derived
      is_binary(graphlaw_root) and File.dir?(graphlaw_root) -> graphlaw_root
      true -> File.cwd!()
    end
  end

  defp tool_version(exe, cwd) do
    case System.find_executable(exe) do
      nil ->
        nil

      path ->
        case System.cmd(path, ["--version"], cd: cwd, stderr_to_stdout: true) do
          {out, 0} -> String.trim(out)
          _ -> nil
        end
    end
  end

  @doc false
  def probe_module, do: WasmHost
end
