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
    name = :"c06_ets_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec({AshA2A.Protocol.TaskStore.ETS, [name: name]}, id: {:c06, name})
    )

    {AshA2A.Protocol.TaskStore.ETS, name, {:c06, name}}
  end

  defp start_ekv do
    id = System.unique_integer([:positive])
    name = :"c06_ekv_#{id}"
    dir = Path.join(System.tmp_dir!(), "c06_ekv_#{id}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    start_supervised!(
      Supervisor.child_spec(AshA2A.TaskStore.Ekv.child_spec(name: name, data_dir: dir),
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
        assert {:error, _} = store.put(ref, task(tid, :working, generation))
      end

      {:ok, after_attack} = store.get(ref, tid)
      assert :erlang.term_to_binary(after_attack) == :erlang.term_to_binary(before)
    end

    # The terminal task from the legal path is also immutable.
    {:ok, done} = store.get(ref, id)
    assert {:error, _} = store.put(ref, task(id, :working, 6))
    assert {:ok, same} = store.get(ref, id)
    assert :erlang.term_to_binary(same) == :erlang.term_to_binary(done)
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
    :erlang.term_to_binary(row)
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
end
