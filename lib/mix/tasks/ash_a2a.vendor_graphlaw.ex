# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshA2a.VendorGraphlaw do
  @shortdoc "Rebuilds, executes, and vendors the GraphLaw WASI wasm law package into priv/graphlaw"

  @moduledoc """
  Vendors the GraphLaw semantic law package (RFC-SA2A-001 S21, S46, S79).

  ## What it does

      1. locate the graphlaw checkout    (--graphlaw, else $GRAPHLAW_ROOT, else ~/graphlaw)
      2. cargo build -p graphlaw-wasm --target wasm32-wasip1 --release
      3. EXECUTE the freshly built wasm  (never vendor an unexecuted artifact)
      4. copy into priv/graphlaw/ + write MANIFEST.json with real digests

  ## Usage

      mix ash_a2a.vendor_graphlaw
      mix ash_a2a.vendor_graphlaw --graphlaw /path/to/graphlaw --target wasm32-wasip1
      mix ash_a2a.vendor_graphlaw --dry-run

  ## Options

    * `--graphlaw PATH`   -- graphlaw checkout. Default `$GRAPHLAW_ROOT`, else `~/graphlaw`.
    * `--target TARGET`   -- Rust target triple. Default `wasm32-wasip1`.
    * `--target-dir PATH` -- value for `CARGO_TARGET_DIR`.
    * `--dest PATH`       -- destination law-package dir. Default `priv/graphlaw`.
    * `--dry-run`         -- build and execute, but write nothing.
  """

  use Mix.Task

  alias AshA2A.GraphLaw
  alias AshA2A.GraphLaw.Vendor
  alias AshA2A.GraphLaw.WasmHost

  @switches [
    graphlaw: :string,
    target: :string,
    target_dir: :string,
    dest: :string,
    dry_run: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)
    dest_dir = opts[:dest] || GraphLaw.dir()

    case vendor(opts, dest_dir) do
      {:ok, report} -> report_success(report, opts, dest_dir)
      {:error, error} -> report_failure(error)
    end
  end

  defp vendor(opts, dest_dir) do
    with {:ok, graphlaw} <- locate(opts),
         {:ok, build} <- build(graphlaw, opts),
         {:ok, probe} <- execute(build.wasm_path),
         :ok <- accept(probe) do
      finish(graphlaw, build, probe, opts, dest_dir)
    end
  end

  defp locate(opts) do
    case Vendor.locate_graphlaw(graphlaw: opts[:graphlaw]) do
      {:ok, graphlaw} ->
        Mix.shell().info("graphlaw checkout: #{graphlaw}")
        {:ok, graphlaw}

      error ->
        error
    end
  end

  defp build(graphlaw, opts) do
    target = opts[:target] || "wasm32-wasip1"
    Mix.shell().info("cargo build --release -p graphlaw-wasm --target #{target}")

    Vendor.build(graphlaw,
      target: target,
      target_dir: opts[:target_dir]
    )
  end

  defp execute(wasm_path) do
    Mix.shell().info("executing freshly built artifact: #{wasm_path}")
    WasmHost.probe(wasm_path: wasm_path)
  end

  defp accept(probe) do
    case WasmHost.probe_failures(probe) do
      [] ->
        Mix.shell().info("  graphlaw_version()       = #{probe.graphlaw_version}")
        Mix.shell().info("  graph_hash(base.ttl)     = #{probe.graph_hash_base}")
        Mix.shell().info("  canonical order invariant: PASS")
        Mix.shell().info("  distinct graph distinct  : PASS")
        :ok

      failures ->
        {:error,
         %{
           code: :artifact_rejected,
           message:
             "freshly built artifact failed acceptance and was NOT vendored:\n  - " <>
               Enum.join(failures, "\n  - ")
         }}
    end
  end

  defp finish(graphlaw, build, probe, opts, dest_dir) do
    provenance = Vendor.provenance(graphlaw, target: build.target)

    if opts[:dry_run] do
      {:ok, %{dry_run: true, probe: probe, provenance: provenance}}
    else
      case Vendor.install(build.wasm_path, probe, provenance, dest_dir: dest_dir) do
        {:ok, installed} -> {:ok, Map.put(installed, :dry_run, false)}
        error -> error
      end
    end
  end

  defp report_success(%{dry_run: true}, _opts, _dest) do
    Mix.shell().info("--dry-run: artifact built and executed successfully; nothing written.")
  end

  defp report_success(report, _opts, dest_dir) do
    artifact = report.manifest_body["artifact"]

    Mix.shell().info("""
    vendored GraphLaw law package -> #{dest_dir}
      artifact : #{report.artifact}
      bytes    : #{artifact["bytes"]}
      sha256   : #{artifact["sha256"]}
      sha512   : #{artifact["sha512"] || "(absent)"}
      manifest : #{report.manifest}
    Verify at any time (no graphlaw checkout needed): mix ash_a2a.verify_graphlaw
    """)
  end

  # Intentional `no_return`: this helper's only exit is `Mix.raise/1`.
  @spec report_failure(map()) :: no_return()
  defp report_failure(%{code: code} = error) do
    detail =
      case Map.get(error, :log) do
        nil -> ""
        log -> "\n\n--- real tool output (tail) ---\n" <> tail(log, 4000)
      end

    Mix.raise("[#{code}] #{error.message}#{detail}")
  end

  defp tail(text, n) do
    len = String.length(text)
    if len <= n, do: text, else: String.slice(text, (len - n)..(len - 1))
  end
end
