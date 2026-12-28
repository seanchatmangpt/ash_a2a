defmodule AshA2A.Courts.TaskStoreStateMachineCourtTest do
  @moduledoc """
  Court C06: one shared task state-machine sequence run against the real ETS
  and real EKV task-store backends. Final state is read back with `get/2`.

  Laws:
    1. submitted -> working -> completed stores each state.
    2. A stale (lower generation) write never replaces a newer row.
    3. A write that changes the state of a terminal task is refused with
       `{:error, _}` and `get/2` returns the byte-identical terminal task.
    4. A non-terminal rewrite is still accepted (the refusal is not blanket).
    5. Stopping the started stores leaks no ETS table.

  The Ash backend needs a data layer and domain bootstrap and is not started
  here.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Task

  @terminal_attacks [
    {"tsk-completed", :completed},
    {"tsk-failed", :failed},
    {"tsk-canceled", :canceled}
  ]

  defp task(id, state, generation) do
    %Task{
      id: id,
      context_id: "ctx-c06",
      status: %Task.Status{
        state: state,
        timestamp: DateTime.new!(Date.new!(2026, 10, 1), Time.new!(1, 0, 0)),
        message: nil
      },
      generation: generation,
      metadata: %{"keep" => "me"}
    }
  end

  defp state_of(store, ref, id) do
    {:ok, %Task{status: %Task.Status{state: state}}} = store.get(ref, id)
    state
  end

  defp start_ets do
    name = :c06_ets

    start_supervised!(
      Supervisor.child_spec({AshA2A.Protocol.TaskStore.ETS, [name: name]}, id: {:c06, name})
    )

    {AshA2A.Protocol.TaskStore.ETS, name, {:c06, name}}
  end

  defp start_ekv do
    id = System.unique_integer([:positive])
    name = :c06_ekv
    dir = Path.join(System.tmp_dir!(), "c06_ekv_#{id}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    start_supervised!(
      Supervisor.child_spec(AshA2A.TaskStore.Ekv.child_spec(name: name, data_dir: dir, shards: 1),
        id: {:c06, name}
      )
    )

    {AshA2A.TaskStore.Ekv, name, {:c06, name}}
  end

  # The shared sequence. Asserts only on state read back from the store.
  defp run_sequence(store, ref) do
    # Law 1: legal path, each state stored.
    id = "tsk-path"
    assert :ok = store.put(ref, task(id, :submitted, 1))
    assert :submitted = state_of(store, ref, id)
    assert :ok = store.put(ref, task(id, :working, 2))
    assert :working = state_of(store, ref, id)

    # Law 2: stale lower generation leaves the newer row in place.
    stale = store.put(ref, task(id, :input_required, 1))
    assert stale == :ok or match?({:error, _}, stale)
    assert {:ok, %Task{generation: 2} = kept} = store.get(ref, id)
    assert kept.status.state == :working

    # Law 4: non-terminal rewrite at a newer generation is accepted.
    assert :ok = store.put(ref, task(id, :input_required, 3))
    assert :input_required = state_of(store, ref, id)
    assert :ok = store.put(ref, task(id, :working, 4))
    assert :working = state_of(store, ref, id)

    assert :ok = store.put(ref, task(id, :completed, 5))
    assert :completed = state_of(store, ref, id)

    # Law 3: every terminal state refuses a state-changing write.
    for {tid, terminal} <- @terminal_attacks do
      assert :ok = store.put(ref, task(tid, :submitted, 1))
      assert :ok = store.put(ref, task(tid, :working, 2))
      assert :ok = store.put(ref, task(tid, terminal, 3))

      {:ok, before} = store.get(ref, tid)
      assert before.status.state == terminal

      for generation <- [4, 99] do
        assert {:error, :terminal_immutable} = store.put(ref, task(tid, :working, generation))
      end

      {:ok, after_attack} = store.get(ref, tid)
      assert :erlang.term_to_binary(after_attack, [:deterministic]) == :erlang.term_to_binary(before, [:deterministic])
    end

    # The terminal task from the legal path is also immutable.
    {:ok, done} = store.get(ref, id)
    assert {:error, :terminal_immutable} = store.put(ref, task(id, :working, 6))
    assert {:ok, same} = store.get(ref, id)
    assert :erlang.term_to_binary(same, [:deterministic]) == :erlang.term_to_binary(done, [:deterministic])
  end

  defp start_backend(:ets), do: start_ets()
  defp start_backend(:ekv), do: start_ekv()

  defp task_with(id, state, generation, metadata),
    do: %Task{task(id, state, generation) | metadata: metadata}

  defp race(store, ref, tasks) do
    tasks
    |> Elixir.Task.async_stream(fn t -> store.put(ref, t) end,
      max_concurrency: length(tasks),
      ordered: false,
      timeout: 10_000
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp bytes_at(store, ref, id) do
    {:ok, row} = store.get(ref, id)
    :erlang.term_to_binary(row, [:deterministic])
  end

  for backend <- [:ets, :ekv] do
    test "RED WITNESS: concurrent writers racing a :working write at equal and higher generations never displace a #{backend} terminal row" do
      {store, ref, _child} = start_backend(unquote(backend))
      id = "tsk-race"

      assert :ok = store.put(ref, task(id, :submitted, 1))
      assert :ok = store.put(ref, task(id, :working, 2))
      assert :ok = store.put(ref, task(id, :completed, 3))
      completed = bytes_at(store, ref, id)

      attackers =
        for generation <- [3, 4, 10, 99], copy <- 1..8 do
          task_with(id, :working, generation, %{"copy" => copy, "gen" => generation})
        end

      results = race(store, ref, attackers)
      assert length(results) == length(attackers)

      # every racer is refused; nothing is silently accepted
      assert Enum.all?(results, &match?({:error, _}, &1)), inspect(results)

      assert Enum.all?(results, fn {:error, reason} ->
               reason in [:terminal_immutable, :stale_generation]
             end)

      # the row is byte-identical to the completed one
      assert bytes_at(store, ref, id) == completed
      assert {:ok, %Task{status: %Task.Status{state: :completed}, generation: 3}} = store.get(ref, id)
    end

    test "RED WITNESS: a higher-generation write against a #{backend} terminal row is :terminal_immutable" do
      {store, ref, _child} = start_backend(unquote(backend))
      id = "tsk-terminal"

      assert :ok = store.put(ref, task(id, :submitted, 1))
      assert :ok = store.put(ref, task(id, :completed, 2))
      completed = bytes_at(store, ref, id)

      assert {:error, :terminal_immutable} = store.put(ref, task(id, :working, 3))
      assert {:error, :terminal_immutable} = store.put(ref, task(id, :failed, 50))
      assert bytes_at(store, ref, id) == completed
    end

    test "equal-generation non-identical writes against a #{backend} row are :stale_generation" do
      {store, ref, _child} = start_backend(unquote(backend))
      id = "tsk-equal"

      assert :ok = store.put(ref, task(id, :submitted, 1))
      assert :ok = store.put(ref, task(id, :working, 2))
      working = bytes_at(store, ref, id)

      assert {:error, :stale_generation} = store.put(ref, task(id, :input_required, 2))
      assert {:error, :stale_generation} = store.put(ref, task_with(id, :working, 2, %{"other" => 1}))
      assert {:error, :stale_generation} = store.put(ref, task(id, :input_required, 1))
      assert bytes_at(store, ref, id) == working

      # control: a strictly greater generation is still accepted
      assert :ok = store.put(ref, task(id, :input_required, 3))
      assert {:ok, %Task{generation: 3}} = store.get(ref, id)
    end

    test "concurrent equal-generation writers on #{backend}: exactly one wins and the row is that writer's" do
      {store, ref, _child} = start_backend(unquote(backend))
      id = "tsk-contend"

      assert :ok = store.put(ref, task(id, :submitted, 1))
      assert :ok = store.put(ref, task(id, :working, 2))

      candidates = for copy <- 1..12, do: task_with(id, :working, 3, %{"copy" => copy})
      results = race(store, ref, candidates)

      assert Enum.count(results, &(&1 == :ok)) == 1, inspect(results)
      assert Enum.all?(results, &(&1 == :ok or &1 == {:error, :stale_generation})), inspect(results)

      assert {:ok, %Task{generation: 3, metadata: %{"copy" => winner}}} = store.get(ref, id)
      assert winner in 1..12
    end

    test "RED WITNESS: terminal refusal in state machine sequence over the real #{backend} backend and no ETS table leak" do
      before_tables = length(:ets.all())

      {store, ref, child_id} =
        case unquote(backend) do
          :ets -> start_ets()
          :ekv -> start_ekv()
        end

      run_sequence(store, ref)

      :ok = stop_supervised(child_id)
      assert length(:ets.all()) - before_tables == 0
    end
  end

  describe "COURT-06/L2: HumanOracle PreCall firewall + Dossier 768B boundary (RFC-HOR-0001 Waves 1-2)" do
    alias AshA2A.ConsequenceKernel.RefusalCodes
    alias AshA2A.HumanOracle.{Dossier, PreCall}

    doctest AshA2A.HumanOracle.PreCall
    doctest AshA2A.HumanOracle.Dossier
    doctest AshA2A.Protocol.HumanOracleCard

    @base_request %{
      entity_lei: "5493001KJTIIGC8Y1R12",
      statute_oid: "urn:oid:2.999.stat.PL119_21_170f8",
      amount_minor_units: 25_000_000,
      direct_firm_fee_cents: 150_000
    }

    defp hor_req(overrides \\ %{}), do: Map.merge(@base_request, overrides)

    test "firewall admits a complete exact-integer request within the direct-firm budget at zero human cost" do
      assert {:ok, intent} = PreCall.firewall(hor_req())
      assert intent.wave == 1
      assert intent.admitted_intent == @base_request
      assert intent.budget_cap_minor_units == 500_000
      assert intent.pages_sent == 0
      assert intent.oracle_spend_minor_units == 0
      assert {:ok, :blocked_invalid} = RefusalCodes.classify(:hor_e001)
    end

    test "RED WITNESS: malformed requests refuse hor_e001 naming the field before any oracle dispatch" do
      assert {:error,
              %{
                code: :hor_e001,
                field: :statute_oid,
                reason: :missing_required_field,
                pages_sent: 0,
                oracle_spend_minor_units: 0
              }} = PreCall.firewall(Map.delete(@base_request, :statute_oid))

      assert {:error, %{code: :hor_e001, field: :direct_firm_fee_cents, reason: :float_forbidden}} =
               PreCall.firewall(hor_req(%{direct_firm_fee_cents: 150_000.0}))

      assert {:error, %{code: :hor_e001, field: :amount_minor_units, reason: :not_exact_integer}} =
               PreCall.firewall(hor_req(%{amount_minor_units: "25000000"}))

      assert {:error, %{code: :hor_e001, field: nil, reason: :request_not_a_map}} =
               PreCall.firewall("nope")
    end

    test "RED WITNESS: integer conservation breach refuses hor_e001" do
      assert {:error, %{code: :hor_e001, reason: :fee_exceeds_amount}} =
               PreCall.firewall(hor_req(%{direct_firm_fee_cents: 25_000_001}))

      assert {:error, %{code: :hor_e001, reason: :amount_not_positive}} =
               PreCall.firewall(hor_req(%{amount_minor_units: 0}))
    end

    test "RED WITNESS: over-budget direct-firm fee refuses hor_e001 at the default cap; a raised cap admits" do
      assert {:error,
              %{
                code: :hor_e001,
                field: :direct_firm_fee_cents,
                reason: :direct_firm_budget_exceeded,
                pages_sent: 0,
                oracle_spend_minor_units: 0
              }} = PreCall.firewall(hor_req(%{direct_firm_fee_cents: 900_000}))

      assert {:ok, %{budget_cap_minor_units: 1_000_000}} =
               PreCall.firewall(hor_req(%{direct_firm_fee_cents: 900_000}),
                 budget_cap_minor_units: 1_000_000
               )
    end

    test "dossier projects the admitted intent into a real 768-byte envelope with a canonical ni digest, deterministically" do
      {:ok, intent} = PreCall.firewall(hor_req())

      assert {:ok, dossier} = Dossier.project(intent.admitted_intent)
      assert dossier.byte_length == 768
      assert byte_size(dossier.envelope) == 768
      assert byte_size(dossier.dossier_digest) == 100
      assert String.starts_with?(dossier.dossier_digest, "ni:///sha-512;")
      assert dossier.byte_length == byte_size(dossier.envelope)

      assert {:ok, again} = Dossier.project(intent.admitted_intent)
      assert again.envelope == dossier.envelope
      assert again.dossier_digest == dossier.dossier_digest

      assert {:ok, :blocked_invalid} = RefusalCodes.classify(:dossier_size_not_768)
      assert {:ok, :blocked_integrity} = RefusalCodes.classify(:dossier_vault_spill)
    end

    test "RED WITNESS: 767/769 byte boundary demands and oversize payloads refuse :dossier_size_not_768" do
      {:ok, intent} = PreCall.firewall(hor_req())

      assert {:error, :dossier_size_not_768} = Dossier.project(intent.admitted_intent, byte_size: 767)
      assert {:error, :dossier_size_not_768} = Dossier.project(intent.admitted_intent, byte_size: 769)

      assert {:error, :dossier_size_not_768} =
               Dossier.project(%{bulk: String.duplicate("x", 4096)})
    end

    test "RED WITNESS: vault attachments spill and float facts refuse fail-closed" do
      {:ok, intent} = PreCall.firewall(hor_req())

      assert {:error, :dossier_vault_spill} =
               Dossier.project(Map.put(intent.admitted_intent, :attachments, ["private_ledger.csv"]))

      assert {:error, %{code: :bcr_e012, field: :amount_minor_units, reason: :float_forbidden}} =
               Dossier.project(%{entity_lei: "L", amount_minor_units: 25_000_000.0})

      assert {:ok, :blocked_invalid} = RefusalCodes.classify(:bcr_e012)
    end
  end

  # -- WB-L2 (X01 deferred integration): AshPPlan.Cron.Exclusion seam legs -----
  # Path-mode probe per docs/explanation/pplan-seams.md: the seam legs compile
  # only when the sealed ash_pplan cron surface is loadable
  # (ASH_A2A_LOCAL_DEPS=1); Hex-pin mode must stay green with a loud [SKIP].
  if Code.ensure_loaded?(AshPPlan.Cron.Lease) do
    # Real caller-wired verdict sources for the {:predicate, {m, f, a}} seam.
    # Exported on purpose: AshPPlan.Cron.Exclusion checks function_exported?/3
    # before admitting a predicate MFA (invoked as apply(m, f, [tick | args]));
    # per its moduledoc this is "a real collaborator by construction" -- the
    # court wires its own verdict source, no stubs, no mocks.
    def exclusion_seam_predicate(tick, :odd), do: rem(tick, 2) == 1
    def exclusion_seam_predicate(_tick, :never), do: false

    def exclusion_seam_non_boolean_verdict(tick, _marker), do: {:refused, tick}

    describe "COURT-06/WB-L2: AshPPlan.Cron.Exclusion seam partition + Non-Firing Attestation (RFC-CRON-0001 §3.1 / §4.4 Example A, CRON-E007)" do
      alias AshPPlan.Cron.Exclusion

      @tag :pplan_court
      test "span partition positive: bare span and {:spans, [...]} group exclude only inside ticks, inclusive on both ends, input order preserved" do
        span = {1_700_000_000, 1_700_000_600}

        assert {:ok, %{admissible: [1_699_999_999, 1_700_000_601], excluded: excluded}} =
                 Exclusion.admissible(
                   [1_699_999_999, 1_700_000_000, 1_700_000_300, 1_700_000_600, 1_700_000_601],
                   [span]
                 )

        assert excluded == [
                 %AshPPlan.Cron.Exclusion{tick: 1_700_000_000, span: span, reason: :span},
                 %AshPPlan.Cron.Exclusion{tick: 1_700_000_300, span: span, reason: :span},
                 %AshPPlan.Cron.Exclusion{tick: 1_700_000_600, span: span, reason: :span}
               ]

        # the tagged {:spans, [...]} source spelling partitions identically
        assert {:ok, %{admissible: [1_699_999_999, 1_700_000_601], excluded: tagged}} =
                 Exclusion.admissible(
                   [1_699_999_999, 1_700_000_000, 1_700_000_300, 1_700_000_600, 1_700_000_601],
                   [{:spans, [span]}]
                 )

        assert tagged == excluded
      end

      @tag :pplan_court
      test "predicate positive: a real caller-wired exported MFA excludes exactly its matched ticks" do
        assert {:ok, %{admissible: [2_000, 2_002], excluded: excluded}} =
                 Exclusion.admissible([2_000, 2_001, 2_002, 2_003], [
                   {:predicate, {__MODULE__, :exclusion_seam_predicate, [:odd]}}
                 ])

        assert excluded == [
                 %AshPPlan.Cron.Exclusion{tick: 2_001, span: nil, reason: :predicate},
                 %AshPPlan.Cron.Exclusion{tick: 2_003, span: nil, reason: :predicate}
               ]
      end

      @tag :pplan_court
      test "RED WITNESS: strict exclusion dominance -- a tick inside a span lands in :excluded with the matched span and no later source re-admits it" do
        span = {9_000, 10_000}
        later = {9_500, 9_600}

        # both spans match; the FIRST matching span is recorded and the tick is
        # excluded exactly once (strict dominance: never re-admitted, never doubled)
        assert {:ok, %{admissible: [], excluded: [dominant]}} =
                 Exclusion.admissible([9_500], [span, later])

        assert dominant == %AshPPlan.Cron.Exclusion{tick: 9_500, span: {9_000, 10_000}, reason: :span}

        # a later PREDICATE verdict source cannot re-admit the span-excluded tick
        assert {:ok, %{admissible: [], excluded: [still]}} =
                 Exclusion.admissible([9_500], [
                   span,
                   {:predicate, {__MODULE__, :exclusion_seam_predicate, [:never]}}
                 ])

        assert still == %AshPPlan.Cron.Exclusion{tick: 9_500, span: {9_000, 10_000}, reason: :span}

        # reverse composition: when the predicate source matches first, its
        # verdict is the recorded exclusion, not the later span behind it
        assert {:ok, %{admissible: [], excluded: [pred_first]}} =
                 Exclusion.admissible([9_501], [
                   {:predicate, {__MODULE__, :exclusion_seam_predicate, [:odd]}},
                   {9_501, 9_600}
                 ])

        assert pred_first == %AshPPlan.Cron.Exclusion{tick: 9_501, span: nil, reason: :predicate}
      end

      @tag :pplan_court
      test "RED WITNESS: invalid spans and predicate verdict sources refuse the whole evaluation fail-closed" do
        # inverted bounds
        assert {:error, %{reason: :invalid_exclusion_span, span: {3, 1}, detail: :inverted}} =
                 Exclusion.admissible([2], [{3, 1}])

        # IEEE 754 floating-point bounds are banned on this surface
        assert {:error, %{reason: :invalid_exclusion_span, span: {1.5, 2}, detail: :non_integer_bounds}} =
                 Exclusion.admissible([2], [{1.5, 2}])

        # a non-2-tuple is not a span at all
        assert {:error, %{reason: :invalid_exclusion_spec, exclusion: {1, 2, 3}}} =
                 Exclusion.admissible([2], [{1, 2, 3}])

        # a malformed exclusion spec refuses the WHOLE evaluation: no partial
        # admissible set leaks past a malformed source (fail closed)
        assert {:error, %{reason: :invalid_exclusion_spec, exclusion: :bogus}} =
                 Exclusion.admissible([2, 3], [:bogus, {0, 1}])

        assert {:error, %{reason: :invalid_admissible_request, ticks: :not_a_list}} =
                 Exclusion.admissible(:not_a_list, [])

        # the predicate verdict source must be an exported MFA...
        assert {:error, %{reason: :unknown_predicate, exclusion: {:predicate, refused_mfa}}} =
                 Exclusion.admissible([2], [
                   {:predicate, {__MODULE__, :missing_seam_predicate_xyz, []}}
                 ])

        assert refused_mfa == {__MODULE__, :missing_seam_predicate_xyz, []}

        # ...and it must return a boolean verdict for every candidate tick
        assert {:error, %{reason: :invalid_predicate_result, tick: 2, result: {:refused, 2}}} =
                 Exclusion.admissible([2], [
                   {:predicate, {__MODULE__, :exclusion_seam_non_boolean_verdict, [:marker]}}
                 ])
      end

      @tag :pplan_court
      test "excluded_tick_attestation/3 shape: deterministic Non-Firing Attestation content, plan_invocations: 0" do
        span = {1_700_000_000, 1_700_000_600}

        attestation = Exclusion.excluded_tick_attestation(1_700_000_300, span, :span)

        assert %{
                 tick: 1_700_000_300,
                 span: {1_700_000_000, 1_700_000_600},
                 reason: :ulysses_exclusion_dominance,
                 plan_invocations: 0,
                 rfc: "RFC-CRON-0001:3.1"
               } = attestation

        # a pure function of its inputs: term-identical across calls
        assert :erlang.term_to_binary(attestation, [:deterministic]) ==
                 :erlang.term_to_binary(
                   Exclusion.excluded_tick_attestation(1_700_000_300, span, :span),
                   [:deterministic]
                 )

        # predicate-excluded tick: matched span is nil, zero-invocation law unchanged
        assert %{span: nil, reason: :ulysses_exclusion_dominance, plan_invocations: 0, rfc: "RFC-CRON-0001:3.1"} =
                 Exclusion.excluded_tick_attestation(2_001, nil, :predicate)

        # RED WITNESS through the same public function: a non-integer tick and a
        # reason outside the span/predicate vocabulary both refuse typed
        assert {:error, %{reason: :invalid_attestation_tick, tick: "not-a-tick"}} =
                 Exclusion.excluded_tick_attestation("not-a-tick", span, :span)

        assert {:error, %{reason: :invalid_attestation_tick, tick: 1}} =
                 Exclusion.excluded_tick_attestation(1, span, :bogus)
      end
    end
  else
    IO.puts(
      "[SKIP] 06_task_store_statemachine_court_test.exs: AshPPlan.Cron.{Lease,Exclusion} not loadable (Hex-pin mode) -- Cron.Exclusion seam legs not compiled"
    )
  end
end
