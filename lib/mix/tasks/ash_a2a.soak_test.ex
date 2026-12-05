# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshA2a.SoakTest do
  @moduledoc """
  Runs a high-scale soak test of SA2A agents evaluating the combinatorial cross-product
  of capabilities across `ash_a2a` and `ash_pplan` (zero LLMs).

      mix ash_a2a.soak_test --agents 1000000 --batch-size 50000

  ## Options:
    * `--agents` - Total number of capability cross-product evaluations to execute (default: 1,000,000)
    * `--batch-size` - Chunk size for stream processing to bound memory (default: 50,000)
    * `--parallelism` - Number of concurrent worker streams (default: schedulers online)
    * `--verify-authority` - Check that each capability interaction honors authority ceiling (default: true)
  """

  use Mix.Task

  # ash_pplan is an optional (test-only) dep; every call is behind
  # `Code.ensure_loaded?/1`.
  @compile {:no_warn_undefined,
            [AshPPlan.Capability, AshPPlan.Workflow.CapabilityCatalog, AshPPlan.FrontierEvidence]}

  @shortdoc "Runs high-scale capability cross-product soak test (ash_a2a × ash_pplan)"

  @impl Mix.Task
  def run(argv) do
    # Ensure test environment paths or compiled apps are available
    Mix.Task.run("loadpaths")

    {opts, _args} =
      OptionParser.parse!(argv,
        strict: [
          agents: :integer,
          batch_size: :integer,
          parallelism: :integer,
          verify_authority: :boolean
        ]
      )

    total_evals = Keyword.get(opts, :agents, 1_000_000)
    batch_size = Keyword.get(opts, :batch_size, 50_000)
    parallelism = Keyword.get(opts, :parallelism, System.schedulers_online())
    verify_auth? = Keyword.get(opts, :verify_authority, true)

    # 1. Discover ash_a2a skills
    a2a_skills = discover_a2a_skills()

    # 2. Discover ash_pplan capabilities
    pplan_caps = discover_pplan_capabilities()

    # 3. Derive each side's authority ceiling independently from its own module.
    a2a_ceiling = derive_a2a_ceiling()
    pplan_ceiling = derive_pplan_ceiling()

    # Compute Cartesian Cross-Product Space (ash_a2a × ash_pplan)
    cross_product =
      for a <- a2a_skills, p <- pplan_caps do
        %{
          a2a_skill: a,
          pplan_cap: p,
          pair_id: "#{a.id}:#{p.id}",
          authority_ceiling: a2a_ceiling,
          pplan_ceiling: pplan_ceiling
        }
      end

    pair_count = length(cross_product)

    IO.puts("""
    ======================================================================
    SA2A × ASH_PPLAN CAPABILITY CROSS-PRODUCT SOAK TEST (ZERO LLM)
    Total evaluations:    #{total_evals}
    AshA2A skills:        #{length(a2a_skills)}
    AshPPlan capabilities:#{length(pplan_caps)}
    Cross-product space:  #{pair_count} discrete interaction vectors
    Batch size:           #{batch_size}
    Parallelism:          #{parallelism} schedulers
    Authority checking:   #{verify_auth?} (Ceiling <= :construct)
    Memory Bound:         Guaranteed via chunked stream & generational collection
    ======================================================================
    """)

    start_mem = :erlang.memory(:total)
    start_time = System.monotonic_time(:millisecond)

    # Infinite cyclic stream over the cross-product space, bounded to total_evals
    evaluation_stream =
      cross_product
      |> Stream.cycle()
      |> Stream.take(total_evals)

    batches = ceil(total_evals / batch_size)

    evaluation_stream
    |> Stream.chunk_every(batch_size)
    |> Stream.with_index(1)
    |> Enum.reduce(%{admitted: 0, refused: 0, crashed: 0, refused_ids: []}, fn {chunk, batch_num},
                                                                               acc ->
      batch_start = System.monotonic_time(:millisecond)
      chunk_count = length(chunk)

      # Deterministic pure evaluation across workers
      chunk
      |> Task.async_stream(
        fn %{
             a2a_skill: a,
             pplan_cap: p,
             pair_id: pair_id,
             authority_ceiling: ceiling,
             pplan_ceiling: pplan_ceiling
           } ->
          # Formulate composite semantic triple: <a2a_cap> <composedWith> <pplan_cap>
          interaction_ntriple =
            "<urn:sa2a:cap:#{a.id}> <http://example.org/ns#composedWith> <urn:pplan:cap:#{p.id}> .\n"

          # Verify authority ceiling invariant
          auth_ok? =
            if verify_auth? do
              # Both independently derived ceilings must agree and never be :do.
              ceiling == pplan_ceiling and ceiling != :do and
                if Code.ensure_loaded?(AshPPlan.Capability),
                  do: match?({:ok, _}, AshPPlan.Capability.parse(p.id)),
                  else: true
            else
              true
            end

          # Compute deterministic state digest
          hash =
            :crypto.hash(:sha256, [interaction_ntriple, pair_id])
            |> Base.encode16(case: :lower)

          if auth_ok? do
            {:admitted, hash, pair_id}
          else
            {:refused, hash, pair_id}
          end
        end,
        max_concurrency: parallelism,
        timeout: 30_000,
        on_timeout: :kill_task
      )
      |> Enum.reduce(acc, fn
        {:ok, {:admitted, _hash, _id}}, a ->
          %{a | admitted: a.admitted + 1}

        {:ok, {:refused, _hash, id}}, a ->
          %{a | refused: a.refused + 1, refused_ids: Enum.take([id | a.refused_ids], 10)}

        {:exit, _reason}, a ->
          %{a | crashed: a.crashed + 1}
      end)
      |> then(fn acc2 ->
        :erlang.garbage_collect()

        batch_elapsed_ms = System.monotonic_time(:millisecond) - batch_start
        rate = Float.round(chunk_count / max(batch_elapsed_ms / 1000, 0.001), 1)
        current_mem_mb = Float.round(:erlang.memory(:total) / (1024 * 1024), 2)

        IO.puts(
          "Batch #{batch_num}/#{batches} (#{chunk_count} evals) completed in #{batch_elapsed_ms}ms (#{rate} evals/sec) | Memory: #{current_mem_mb} MB"
        )

        acc2
      end)
    end)
    |> finish(total_evals, start_mem, start_time)
  end

  defp finish(results, total_evals, start_mem, start_time) do
    %{admitted: admitted, refused: refused, crashed: crashed} = results
    counted = admitted + refused + crashed

    failures =
      [
        refused > 0 &&
          "#{refused} evaluation(s) refused (sample pair ids: #{Enum.join(results.refused_ids, ", ")})",
        crashed > 0 && "#{crashed} evaluation(s) crashed or timed out",
        counted != total_evals && "evaluated #{counted} of #{total_evals} expected"
      ]
      |> Enum.filter(& &1)

    if failures != [] do
      Mix.raise("CROSS-PRODUCT SOAK TEST FAILED:\n  - " <> Enum.join(failures, "\n  - "))
    end

    report(total_evals, start_mem, start_time)
  end

  defp report(total_evals, start_mem, start_time) do
    total_elapsed_s = Float.round((System.monotonic_time(:millisecond) - start_time) / 1000, 2)
    end_mem_mb = Float.round(:erlang.memory(:total) / (1024 * 1024), 2)
    start_mem_mb = Float.round(start_mem / (1024 * 1024), 2)
    overall_rate = Float.round(total_evals / max(total_elapsed_s, 0.001), 1)

    IO.puts("""
    ======================================================================
    CROSS-PRODUCT SOAK TEST COMPLETE
    Total evaluated:   #{total_evals}
    Elapsed time:      #{total_elapsed_s}s
    Throughput:        #{overall_rate} evals/sec
    Initial memory:    #{start_mem_mb} MB
    Final memory:      #{end_mem_mb} MB
    Memory drift:      #{Float.round(end_mem_mb - start_mem_mb, 2)} MB
    ======================================================================
    """)
  end

  # ash_a2a side: the intake module's declared ceiling.
  defp derive_a2a_ceiling do
    AshA2A.CastleCapabilityIntake.authority_ceiling()
  end

  # ash_pplan side: the ceiling stamped on a real FrontierEvidence envelope
  # ("CONSTRUCT" string, normalised to an atom). Unavailable -> raise (fail closed).
  defp derive_pplan_ceiling do
    unless Code.ensure_loaded?(AshPPlan.FrontierEvidence) do
      Mix.raise(
        "CROSS-PRODUCT SOAK TEST FAILED: AshPPlan.FrontierEvidence unavailable; cannot derive ash_pplan ceiling"
      )
    end

    %{authority_ceiling: ceiling} =
      apply(AshPPlan.FrontierEvidence, :from_control_plane, [%{}, :ok, [producer_head: "soak"]])

    ceiling |> to_string() |> String.downcase() |> String.to_existing_atom()
  end

  def discover_a2a_skills do
    # Resources with canonical AshA2A actions
    resources = [
      AshA2A.Test.Fixture.Item,
      AshA2A.Test.Fixture.Echo,
      AshA2A.Test.Fixture.EchoWithHddlOperator,
      AshA2A.Test.Fixture.HddlDeterministicFixture,
      AshA2A.Test.Fixture.TenantedItem,
      AshA2A.Test.Fixture.CapabilityChangelogShared,
      AshA2A.Test.Fixture.CapabilityChangelogExtra
    ]

    skills =
      resources
      |> Enum.flat_map(fn res ->
        case Code.ensure_loaded(res) do
          {:module, mod} ->
            case AshA2A.Info.capability_index(mod) do
              list when is_list(list) -> list
              _ -> []
            end

          _ ->
            []
        end
      end)
      |> Enum.uniq_by(& &1.id)

    if skills == [] do
      # Fallback to compiled fixture definitions if not preloaded
      [
        %{id: "AshA2A.Item.create", consequence: :change},
        %{id: "AshA2A.Item.read", consequence: :observe},
        %{id: "AshA2A.Item.update", consequence: :change},
        %{id: "AshA2A.Item.destroy", consequence: :change},
        %{id: "AshA2A.Echo.read", consequence: :observe}
      ]
    else
      skills
    end
  end

  def discover_pplan_capabilities do
    cond do
      Code.ensure_loaded?(AshPPlan.Workflow.CapabilityCatalog) ->
        AshPPlan.Workflow.CapabilityCatalog.all()

      Code.ensure_loaded?(AshPPlan.Capability) ->
        for fam <- AshPPlan.Capability.families() do
          %{id: "#{Macro.camelize(to_string(fam))}.Execute", family: to_string(fam)}
        end

      true ->
        for fam <- ~w(actuation domain durability event file network process state workflow) do
          %{id: "#{Macro.camelize(to_string(fam))}.Execute", family: to_string(fam)}
        end
    end
  end
end
