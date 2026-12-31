# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.ChaosLetItCrashCourtTest do
  @moduledoc """
  Court C11: let-it-crash under real concurrency.

  A real supervisor owns the real ETS `TaskStore`, the real in-memory receipt
  store and the real in-memory authority broker. Permanent worker processes
  drive tasks through `working -> completed` and hold a broker lease while
  they do. While a concurrent `CommandBus.run/4` workload is in flight, two
  workers are `:kill`ed at a deterministic mid-flight point (they block on a
  message from this test, so no timing is involved).

  Asserted on final state only:

    * the supervisor restarts each killed worker (monitor DOWN, then a new pid)
      and the restarted incarnation finishes the interrupted task;
    * concurrent writers racing on one task leave a legal, uncorrupted task;
    * a concurrent terminal overwrite of a settled task is refused (RED
      WITNESS), with an uncapped-generation control proving the refusal comes
      from terminal immutability and not from the generation guard;
    * after `stop_supervised/1` the `:ets.all/0` table set is back to its
      baseline and the broker holds no granted lease.
  """

  use ExUnit.Case, async: false

  import AshA2A.Test.MessageHelpers

  alias AshA2A.{Authority, Command, CommandBus, Identity}
  alias AshA2A.Authority.Broker.InMemory
  alias AshA2A.Chicago.Collaborators.MockScan
  alias AshA2A.Chicago.Mutation
  alias AshA2A.Chicago.Ocel.Validator
  alias AshA2A.Chicago.Release.CompositionLock
  alias AshA2A.Courts.Fixtures.C11
  alias AshA2A.Protocol.TaskStore.ETS, as: Store
  alias AshA2A.Test.Fixture.{Item, ItemDomain}

  @workers 6
  @worker_names {:chaos_w0, :chaos_w1, :chaos_w2, :chaos_w3, :chaos_w4, :chaos_w5}
  @workload 24
  @terminals [:completed, :failed, :canceled]
  @capability "AshA2A.Test.Fixture.Item.create"

  defmodule Worker do
    @moduledoc false
    use GenServer

    alias AshA2A.Authority
    alias AshA2A.Authority.Broker.InMemory
    alias AshA2A.Protocol.Task, as: A2ATask
    alias AshA2A.Protocol.Task.Status
    alias AshA2A.Protocol.TaskStore.ETS, as: Store

    def child_spec(opts) do
      %{
        id: {__MODULE__, opts.index},
        start: {__MODULE__, :start_link, [opts]},
        restart: :permanent
      }
    end

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts.name)

    @impl GenServer
    def init(opts), do: {:ok, opts, {:continue, :drive}}

    @impl GenServer
    def handle_continue(:drive, opts) do
      cap = "chaos.worker.#{opts.index}"
      token = "chaos-lease-#{opts.ns}-#{opts.index}"
      broker = [name: opts.broker]

      # A restarted worker finds the dead incarnation's lease still standing.
      case InMemory.issue(opts.principal, cap, [token_id: token] ++ broker) do
        {:ok, _authority} -> :ok
        {:error, %{reason: :token_id_taken}} -> :ok
      end

      outcome =
        case Store.get(opts.store, opts.task_id) do
          {:error, :not_found} ->
            :ok = Store.put(opts.store, task(opts, :working, 1))

            # Deterministic mid-flight point: park until the test says go.
            send(opts.test, {:midflight, opts.index, self()})

            receive do
              :resume -> :ok
            end

            :ok = Store.put(opts.store, task(opts, :completed, 2))
            :fresh

          {:ok, %{status: %{state: :working}}} ->
            :ok = Store.put(opts.store, task(opts, :completed, 2))
            :recovered

          {:ok, _terminal} ->
            :already
        end

      :ok = InMemory.revoke(Authority.new(opts.principal, cap, token_id: token), broker)
      send(opts.test, {:done, opts.index, self(), outcome})
      {:noreply, opts}
    end

    defp task(opts, state, generation) do
      %A2ATask{
        id: opts.task_id,
        context_id: opts.context_id,
        status: Status.new(state),
        generation: generation
      }
    end
  end

  setup_all do
    # Warm every lazily created process-global table (Ash ETS data layer,
    # receipt outbox, ...) with one full CommandBus run so the per-test ETS
    # baseline is stable.
    warm = :chaos_warm
    warm_broker = :chaos_warm_broker
    start_supervised!({AshA2A.ReceiptStore.Memory, name: warm})
    start_supervised!(%{id: :chaos_warm_broker, start: {InMemory, :start_link, [[name: warm_broker]]}})
    {:ok, _} = command_run("warmup-#{System.unique_integer([:positive])}", warm, warm_broker)
    :ok
  end

  setup do
    n = System.unique_integer([:positive])
    baseline = :ets.all()

    names = %{
      ns: n,
      store: :chaos_tasks,
      receipts: :chaos_receipts,
      broker: :chaos_broker,
      principal: Identity.principal("chaos-#{n}")
    }

    children = [
      {Store, name: names.store},
      {AshA2A.ReceiptStore.Memory, name: names.receipts},
      %{id: :chaos_broker, start: {InMemory, :start_link, [[name: names.broker]]}}
    ]

    sup =
      start_supervised!(%{
        id: :chaos_sup,
        start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]},
        type: :supervisor
      })

    Map.merge(names, %{sup: sup, baseline: baseline})
  end

  defp command_run(label, receipts, broker \\ nil) do
    principal = Identity.principal("chaos-run-#{label}")

    authority =
      if broker do
        {:ok, auth} = InMemory.issue(principal, @capability, name: broker, token_id: "auth-#{label}")
        auth
      else
        Authority.new(principal, @capability, token_id: "auth-#{label}")
      end

    command =
      Command.new(@capability,
        command_id: "cmd-#{label}",
        agent_id: "agent-chaos",
        principal_id: principal,
        authority: authority,
        input: %{label: label}
      )

    opts =
      if broker,
        do: [store_opts: [name: receipts], authority_broker: {InMemory, name: broker}],
        else: [store_opts: [name: receipts]]

    CommandBus.run(command, data_message(%{"label" => label}), Item, opts)
  end

  defp items_with_prefix(prefix) do
    {:ok, items} = Ash.read(Item, domain: ItemDomain)
    Enum.count(items, &String.starts_with?(&1.label || "", prefix))
  end

  defp task(id, state, generation) do
    %AshA2A.Protocol.Task{
      id: id,
      context_id: "chaos-ctx",
      status: AshA2A.Protocol.Task.Status.new(state),
      generation: generation
    }
  end

  defp worker_name(index), do: elem(@worker_names, index)

  defp worker_opts(ctx, index) do
    %{
      index: index,
      name: worker_name(index),
      ns: ctx.ns,
      store: ctx.store,
      broker: ctx.broker,
      principal: ctx.principal,
      task_id: "chaos-task-#{index}",
      context_id: "ctx-#{ctx.ns}",
      test: self()
    }
  end

  defp assert_ets_baseline(ctx) do
    assert :ok = stop_supervised(:chaos_sup)
    leaked = :ets.all() -- ctx.baseline
    assert leaked == []
    assert length(:ets.all()) == length(ctx.baseline)
  end

  test "killed workers are restarted, interrupted tasks finish, no ETS table or lease leaks",
       ctx do
    prefix = "chaos-item-#{ctx.ns}-"

    workload =
      Task.async(fn ->
        1..@workload
        |> Task.async_stream(&command_run("#{prefix}#{&1}", ctx.receipts, ctx.broker),
          max_concurrency: @workload,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, result} -> result end)
      end)

    opts = Enum.map(0..(@workers - 1), &worker_opts(ctx, &1))

    for o <- opts do
      assert {:ok, _pid} = Supervisor.start_child(ctx.sup, Worker.child_spec(o))
    end

    midflight =
      for _ <- 1..@workers, into: %{} do
        assert_receive {:midflight, index, pid}, 5_000
        {index, pid}
      end

    # Every worker holds a standing lease while parked mid-flight.
    assert {:ok, held} = InMemory.list_grants(ctx.principal, name: ctx.broker)
    assert length(held) == @workers

    for index <- [0, 1] do
      pid = Map.fetch!(midflight, index)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000

      assert_receive {:done, ^index, new_pid, :recovered}, 5_000
      refute new_pid == pid
      assert Process.alive?(new_pid)
      assert Process.whereis(worker_name(index)) == new_pid
    end

    for {index, pid} <- midflight, index not in [0, 1] do
      send(pid, :resume)
      assert_receive {:done, ^index, ^pid, :fresh}, 5_000
    end

    results = Task.await(workload, 30_000)
    assert length(results) == @workload
    assert Enum.all?(results, &match?({:ok, %{status: :completed}}, &1))
    assert items_with_prefix(prefix) == @workload

    for index <- 0..(@workers - 1) do
      assert {:ok, stored} = Store.get(ctx.store, "chaos-task-#{index}")
      assert %AshA2A.Protocol.Task{id: id} = stored
      assert id == "chaos-task-#{index}"
      assert stored.status.state == :completed
      assert stored.generation == 2
    end

    # Killed workers' leases were released by their restarted incarnations.
    assert {:ok, []} = InMemory.list_grants(ctx.principal, name: ctx.broker)

    assert_ets_baseline(ctx)

    # The broker is gone with the supervisor: nothing remains granted.
    assert :error = InMemory.list_grants(ctx.principal, name: ctx.broker)

    refute InMemory.granted?(ctx.principal, "chaos.worker.0", name: ctx.broker)
  end

  test "concurrent writers never corrupt a task; concurrent terminal overwrite is refused (RED WITNESS)",
       ctx do
    id = "chaos-shared"
    assert :ok = Store.put(ctx.store, task(id, :working, 1))

    race =
      1..30
      |> Task.async_stream(
        fn i ->
          state = Enum.at(@terminals, rem(i, 3))
          Store.put_checked(ctx.store, task(id, state, 2))
        end,
        max_concurrency: 30,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    allowed = [
      {:ok, :written},
      {:ok, :unchanged},
      {:error, :stale_generation},
      {:error, :terminal_immutable}
    ]

    assert Enum.all?(race, &(&1 in allowed))
    # Exactly one racer performs the working -> terminal move; the rest are refused or no-ops.
    assert Enum.count(race, &(&1 == {:ok, :written})) == 1

    assert {:ok, settled} = Store.get(ctx.store, id)
    assert %AshA2A.Protocol.Task{id: ^id, generation: 2} = settled
    assert settled.status.state in @terminals

    # Control: the generation guard alone does not refuse a legal forward move.
    ctrl = "chaos-control"
    assert {:ok, :written} = Store.put_checked(ctx.store, task(ctrl, :working, 1))
    assert {:ok, :written} = Store.put_checked(ctx.store, task(ctrl, :completed, 2))

    # RED WITNESS: illegal terminal overwrites, with a strictly newer
    # generation so only terminal immutability can be the refusing law.
    illegal_ctrl =
      for s <- [:failed, :working], do: Store.put_checked(ctx.store, task(ctrl, s, 99))

    assert illegal_ctrl == [{:error, :terminal_immutable}, {:error, :terminal_immutable}]

    kept = settled.status.state
    illegal_states = [:working | @terminals] -- [kept]

    refused =
      1..20
      |> Task.async_stream(
        fn i ->
          Store.put_checked(ctx.store, task(id, Enum.at(illegal_states, rem(i, 3)), 99))
        end,
        max_concurrency: 20,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.all?(refused, &(&1 == {:error, :terminal_immutable}))

    assert {:ok, after_attack} = Store.get(ctx.store, id)
    assert after_attack.status.state == kept
    assert after_attack.generation == 2

    assert {:ok, ^after_attack} = Store.get(ctx.store, id)
    assert_ets_baseline(ctx)
  end

  # --- harvested Chicago verification-library vectors ---------------------------------

  describe "Mutation.prepare/1 refusals leave the subject pristine" do
    defp base_mutation do
      %Mutation{
        id: "c11_probe",
        module: Authority,
        function: :expired?,
        arity: 1,
        operator: {:replace_body, "false."}
      }
    end

    test "every refusal is typed, classified, and nothing is loaded (RED WITNESS control)" do
      base = base_mutation()

      vectors = [
        {:mutation_target_protected, %{base | module: AshA2A.Chicago.Runner, function: :run}},
        {:mutation_target_protected, %{base | module: Mutation, function: :prepare}},
        {:mutation_target_protected,
         %{base | module: AshA2A.Chicago.Ocel.Validator, function: :identity, arity: 0}},
        {:mutation_target_foreign, %{base | module: Enum, function: :count}},
        {:mutation_target_not_compiled,
         %{base | module: AshA2A.Courts.Fixtures.C11.NotCompiledAnywhere}},
        {:mutation_function_not_found, %{base | function: :no_such_function}},
        {:mutation_clause_not_matched, %{base | clauses: {:clause, 99}}},
        {:mutation_body_invalid, %{base | operator: {:replace_body, "false"}}},
        {:mutation_compile_failed, %{base | operator: {:replace_body, "UnboundVariable."}}}
      ]

      codes = Mutation.__sa2a_refusal_codes__()

      for {code, mutation} <- vectors do
        assert {:error, %{code: ^code, detail: detail}} = Mutation.prepare(mutation)
        assert is_binary(detail) and detail != ""
        assert Map.has_key?(codes, code)
      end

      # Control: the same base mutation is admissible, so only the vector's own
      # defect can be the refusing law.
      assert {:ok, %{clauses_mutated: n, mutation_id: "c11_probe"}} = Mutation.prepare(base)
      assert n >= 1

      # prepare/1 never loads: the on-disk BEAM is still the running code.
      assert Mutation.pristine?(Authority)
      expired = Authority.new(Identity.principal("c11-mut"), "cap",
          expires_at: DateTime.add(DateTime.utc_now(), -60, :second))
      assert Authority.expired?(expired)
    end

    test "protected?/1 covers the verdict machinery by name and by prefix" do
      assert Mutation.protected?(AshA2A.Chicago.Runner)
      assert Mutation.protected?(Mutation)
      assert Mutation.protected?(AshA2A.Chicago.Ocel.Validator)
      refute Mutation.protected?(Authority)
    end
  end

  describe "Ocel.Validator.validate_file/1 and supports?/2" do
    @describetag :tmp_dir

    test "the baseline document is valid and every defect is refused with its coded path",
         %{tmp_dir: dir} do
      base = write!(dir, "base.json", JSON.encode!(C11.ocel_base_doc()))
      assert {:ok, %{"error_count" => 0, "valid" => true}} = Validator.validate_file(base)

      known = Validator.error_codes()

      for {{code, path, corrupted}, i} <- Enum.with_index(C11.ocel_defects()) do
        file = write!(dir, "case-#{i}.json", JSON.encode!(corrupted))
        assert {:error, report} = Validator.validate_file(file), "case #{i} (#{code}) validated"
        assert report["valid"] == false
        assert code in known

        assert Enum.any?(report["errors"], &(&1["code"] == code and &1["path"] == path)),
               "case #{i}: expected #{code}@#{path}, got #{inspect(report["errors"])}"

        codes = report["errors"] |> Enum.map(& &1["code"]) |> Enum.uniq()
        allowed = [code | Map.get(C11.ocel_cascades(), code, [])]
        assert codes -- allowed == [], "case #{i}: #{inspect(codes)}"
      end
    end

    test "non-JSON, non-object and absent artifacts are refused", %{tmp_dir: dir} do
      assert {:error, %{"errors" => [%{"code" => "non_json"}], "artifact_sha256" => sha}} =
               Validator.validate_file(write!(dir, "trunc.json", ~s({"objectTypes": [)))

      assert is_binary(sha)

      assert {:error, %{"errors" => [%{"code" => "not_an_object"}]}} =
               Validator.validate_file(write!(dir, "array.json", "[]"))

      assert {:error,
              %{"errors" => [%{"code" => "unreadable_artifact"}], "artifact_sha256" => nil}} =
               Validator.validate_file(Path.join(dir, "absent.json"))
    end

    test "supported, incomplete and invalid evidence are distinct outcomes", %{tmp_dir: dir} do
      path = write!(dir, "base.json", JSON.encode!(C11.ocel_base_doc()))

      assert {:ok, %{"supported" => true, "missing" => [], "outcome" => "supported"}} =
               Validator.supports?(path, ["place", {"ship", %{"carrier" => "dhl"}}])

      assert {:error, %{"outcome" => "incomplete", "missing" => missing}} =
               Validator.supports?(path, ["place", {"ship", %{"carrier" => "ups"}}, "refund"])

      assert Enum.map(missing, & &1["activity"]) == ["ship", "refund"]

      bad = write!(dir, "bad.json", "not json")

      assert {:error, %{"outcome" => "invalid", "supported" => false, "missing" => [_]}} =
               Validator.supports?(bad, ["place"])
    end
  end

  describe "MockScan AST law" do
    @describetag :tmp_dir

    test "each source shape yields exactly its call sites; prose is not a violation" do
      for {label, source, expected} <- C11.mock_sources() do
        assert {:ok, found} = MockScan.scan_source(source, "probe.ex")
        assert Enum.map(found, & &1.call) == expected, label
        assert Enum.all?(found, &(&1.file == "probe.ex" and &1.line >= 1)), label
      end
    end

    test "unparseable source fails closed with its file", _ctx do
      assert {:error, %{file: "broken.ex", line: line, detail: detail}} =
               MockScan.scan_source(C11.unparseable_source(), "broken.ex")

      assert is_integer(line) and is_binary(detail)
    end

    test "scan/1 over a real tree: violations, unparseable, missing dirs and a clean control",
         %{tmp_dir: dir} do
      {_, violating, _} = Enum.find(C11.mock_sources(), fn {l, _, _} -> l == "use directive" end)
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/clean.ex"), "defmodule Clean do\n  def f, do: 1\nend\n")

      clean = MockScan.scan(root: dir, dirs: ["lib", "nope"])
      assert clean.outcome == :clean
      assert clean.files == 1
      assert clean.missing_dirs == ["nope"]
      assert clean.violations == []

      File.write!(Path.join(dir, "lib/dirty.ex"), violating)
      File.write!(Path.join(dir, "lib/broken.ex"), C11.unparseable_source())

      dirty = MockScan.scan(root: dir, dirs: ["lib"])
      assert dirty.outcome == :violations
      assert dirty.files == 3
      assert [%{file: "lib/dirty.ex", call: "use " <> "Mo" <> "x"}] = dirty.violations
      assert [%{file: "lib/broken.ex"}] = dirty.unparseable
    end
  end

  describe "CompositionLock record-never-invent" do
    @describetag :tmp_dir

    test "build!/1 pins what the real files say and nothing else", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "native/hddl_cli"))
      File.write!(Path.join(dir, "mix.lock"), C11.mix_lock_bytes())
      File.write!(Path.join(dir, "native/hddl_cli/Cargo.toml"), C11.cargo_bytes())

      lock = CompositionLock.build!(repo: dir, tracked: ["ash", "rdf"])

      assert lock.tracked_dependencies == %{
               "ash" => %{"version" => "3.4.0", "checksum" => "inner-checksum"},
               "rdf" => %{"version" => nil, "checksum" => nil}
             }

      assert lock.native_pins == %{
               "ferroplan" => C11.rev_a(),
               "ferroplan-hddl" => C11.rev_b()
             }

      independent =
        :crypto.hash(:sha256, C11.mix_lock_bytes()) |> Base.encode16(case: :lower)

      assert lock.mix_lock_sha256 == independent
      assert lock.scope_disclosure == CompositionLock.scope_disclosure()

      map = CompositionLock.to_map(lock)
      assert map["schema"] == CompositionLock.schema()
      assert map["mix_lock_sha256"] == independent
    end

    test "absent inputs yield nil pins and a nil digest, never a raise (RED WITNESS)",
         %{tmp_dir: dir} do
      lock = CompositionLock.build!(repo: dir)

      assert Map.keys(lock.tracked_dependencies) |> Enum.sort() ==
               Enum.sort(CompositionLock.tracked())

      assert Enum.all?(
               lock.tracked_dependencies,
               fn {_, pin} -> pin == %{"version" => nil, "checksum" => nil} end
             )

      assert lock.native_pins == %{"ferroplan" => nil, "ferroplan-hddl" => nil}
      assert lock.mix_lock_sha256 == nil
    end

    test "a changed mix.lock changes the digest", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.lock"), C11.mix_lock_bytes())
      first = CompositionLock.build!(repo: dir).mix_lock_sha256

      File.write!(Path.join(dir, "mix.lock"), C11.mix_lock_bytes() <> "\n")
      second = CompositionLock.build!(repo: dir).mix_lock_sha256

      assert is_binary(first) and is_binary(second)
      refute first == second
    end
  end

  defp write!(dir, name, bytes) do
    path = Path.join(dir, name)
    File.write!(path, bytes)
    path
  end

  # Minimal REAL status collaborator for the VsmGate live-consult legs: a
  # hand-rolled GenServer (the court's Worker precedent -- no mock library)
  # that answers `:status` with the exact term it was started with and
  # changes nothing. The consult contract under test is VsmGate's; the
  # reply payload is whatever defect the leg starts it with.
  defmodule StatusCollab do
    @moduledoc false
    use GenServer

    def start_link(reply), do: GenServer.start_link(__MODULE__, reply)

    @impl GenServer
    def init(reply), do: {:ok, reply}

    @impl GenServer
    def handle_call(:status, _from, reply), do: {:reply, reply, reply}
  end

  # --- COURT-07 simulated quiet-host burn-in (W-C3 lane L4-BURNIN-SIM) -----

  describe "BurnIn.Soak deterministic quiet-host burn-in" do
    test "tampered digest chain refuses through the same public verifier as the positive (RED WITNESS)" do
      events = Enum.map(1..8, &:erlang.term_to_binary({:burnin_event, &1}, [:deterministic]))

      chain = AshA2A.BurnIn.Soak.digest_chain(events)
      assert {:ok, %{links_verified: 8}} = AshA2A.BurnIn.Soak.verify_chain(chain)

      # Flip one event: verification refuses at the carrying link.
      flipped_event =
        List.update_at(chain, 3, &%{&1 | event: :erlang.term_to_binary(:tampered, [:deterministic])})

      assert {:error, %{reason: :canonical_digest_mismatch, index: 4}} =
               AshA2A.BurnIn.Soak.verify_chain(flipped_event)

      # A corrupted link digest refuses identically (integrity, not format):
      # deterministically flip the digest's first byte.
      corrupted_digest =
        List.update_at(chain, 6, fn link ->
          <<first, rest::binary>> = link.digest
          flipped = if first == ?A, do: ?B, else: ?A
          %{link | digest: <<flipped, rest::binary>>}
        end)

      assert {:error, %{reason: :canonical_digest_mismatch, index: 7}} =
               AshA2A.BurnIn.Soak.verify_chain(corrupted_digest)
    end

    if Code.ensure_loaded?(AshPPlan.Cron.Lease) do
      @replay_budget_ms 5000

      test "50-cycle soak is green: zero ETS and process leaks, replay probe within budget" do
        assert {:ok, summary} = AshA2A.BurnIn.Soak.run(cycles: 50)

        assert summary.cycles == 50
        # Churn restarts a lease process every 10th cycle: 5 restarts over 50.
        assert summary.churns == 5
        assert summary.replay_events == 1000
        assert summary.digest_links_verified == 1000

        # The one disclosed wall-clock observation: real monotonic-time
        # measurement of the 1000-link re-verification, under the budget law.
        assert is_integer(summary.replay_ms)
        assert summary.replay_ms < @replay_budget_ms

        assert summary.leaks.ets_named == 0
        assert summary.leaks.ets_total == 0
        assert summary.leaks.processes == 0
        assert summary.leaks.pids_alive == []
      end

      test "float and non-integer cycle counts are typed refusals before any process starts (RED WITNESS)" do
        assert {:error, %{reason: :canonical_float_forbidden, field: :cycles, value: 50.5}} =
                 AshA2A.BurnIn.Soak.run(cycles: 50.5)

        assert {:error, %{reason: :canonical_type_forbidden, field: :cycles, value: "50"}} =
                 AshA2A.BurnIn.Soak.run(cycles: "50")

        assert {:error, %{reason: :canonical_float_forbidden, field: :churn_every, value: 2.5}} =
                 AshA2A.BurnIn.Soak.run(cycles: 10, churn_every: 2.5)

        assert {:error, %{reason: :canonical_type_forbidden, field: :now_fn, value: :clock}} =
                 AshA2A.BurnIn.Soak.run(cycles: 10, now_fn: :clock)

        # Control: the same integer spelling is admitted, so only the
        # exact-integer law can be the refusing law.
        assert {:ok, %{cycles: 1, churns: 0, leaks: %{ets_named: 0, processes: 0, pids_alive: []}}} =
                 AshA2A.BurnIn.Soak.run(cycles: 1)
      end
    else
      IO.puts(
        "[SKIP] 11_chaos_let_it_crash_court_test.exs: AshPPlan.Cron.Lease not loadable (Hex-pin mode) -- BurnIn.Soak lease legs not compiled"
      )
    end
  end

  # --- COURT-11 W-FM VSM gate (W-FM lane L4-FM-VSM) -------------------------
  # PRD capability 5 + DoD gate 6 semantics (ARDPRD_FM_REVOPS_ENGINE.md): the
  # operator admission gate -- circuit-breaker precheck (inert state atom, or
  # a live :breaker_pid consult of a real AshPPlan.Breaker), the
  # Tai.Planes-mirrored dual-plane clock law (fixed UTC-8 Pacific; Sat/Sun
  # hold for :system5_explore; :autonomous_hardening admits 24/7), and the
  # Little's Law operator WIP ceiling (default 1). Every refusal law is
  # witnessed as a single-defect flip of an admitted control through the
  # same public admit/2. Injected December PST-safe instants only; the atom
  # form is pure -- no process, no clock read, no sleep, no mock -- while the
  # live pid form performs exactly one read-only GenServer.call(pid, :status)
  # against the real breaker (still no clock read, no sleep, no mock).

  describe "AshA2A.FM.VsmGate (PRD capability 5, DoD gate 6)" do
    alias AshA2A.FM.VsmGate

    doctest AshA2A.FM.VsmGate

    @weekday ~U[2026-12-15T18:00:00Z]
    @weekend ~U[2026-12-19T18:00:00Z]

    test "weekday explore-plane admission through admit/2 (positive)" do
      assert {:ok, %{plane: :system5_explore, pt_date: ~D[2026-12-15]}} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: @weekday)

      assert {:ok, %{plane: :autonomous_hardening, pt_date: ~D[2026-12-15]}} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0}, now: @weekday)
    end

    test "weekend PT hold refuses explore work through admit/2 (RED WITNESS)" do
      assert {:error, hold} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: @weekend)

      assert hold.reason == :fm_clip
      assert hold.law == :s5_explore_hold
      assert hold.code == 58_704
      assert hold.plane == :system5_explore
      assert hold.pt_date == ~D[2026-12-19]

      # Sunday is quiet too.
      sunday = DateTime.add(@weekend, 24 * 3600, :second)

      assert {:error, sunday_hold} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: sunday)

      assert {sunday_hold.reason, sunday_hold.pt_date} == {:fm_clip, ~D[2026-12-20]}

      # Control 1: the same request on the Tuesday instant admits, so only
      # the quiet-window law can be the refusing law.
      assert {:ok, _} = VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: @weekday)

      # Control 2: autonomous hardening admits on the SAME weekend instant,
      # so the hold is plane-specific (mirrors Tai.Planes verdict/2).
      assert {:ok, %{plane: :autonomous_hardening, pt_date: ~D[2026-12-19]}} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0}, now: @weekend)
    end

    test "WIP at the operator ceiling refuses through the same admit/2 (RED WITNESS)" do
      # Default ceiling 1 (DoD gate 6): one in-flight work item saturates.
      assert {:error, saturated} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 1}, now: @weekday)

      assert {saturated.reason, saturated.law, saturated.active_wip, saturated.wip_ceiling} ==
               {:bcr_e018, :operator_wip_ceiling, 1, 1}

      # Boundary control: strictly below the ceiling admits through the same
      # public admit/2, so only the ceiling law can be the refusing law.
      assert {:ok, _} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: @weekday)

      # Explicit exact-integer ceiling override, boundary pinned both sides.
      assert {:ok, _} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 3},
                 now: @weekday,
                 wip_ceiling: 4
               )

      assert {:error, %{reason: :bcr_e018, active_wip: 4, wip_ceiling: 4}} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 4},
                 now: @weekday,
                 wip_ceiling: 4
               )
    end

    test "an open circuit breaker refuses before any other law (RED WITNESS)" do
      # :open is the FM contract's spelling; :open_tripped is the Soak-visible
      # AshPPlan.Breaker open state (witnessed by the burn-in legs above).
      for state <- [:open, :open_tripped] do
        assert {:error, %{reason: :breaker_open_tripped, breaker: ^state}} =
                 VsmGate.admit(%{plane: :system5_explore, active_wip: 0},
                   now: @weekday,
                   breaker: state
                 )
      end

      # Control: the same request with the breaker closed admits, so only
      # the trip state can be the refusing law.
      assert {:ok, _} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0},
                 now: @weekday,
                 breaker: :closed
               )

      # Fail-closed: an unknown breaker value is a typed refusal, not a raise.
      assert {:error,
              %{
                reason: :canonical_type_forbidden,
                field: :breaker,
                value: "open"
              }} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0},
                 now: @weekday,
                 breaker: "open"
               )
    end

    test "float clock and float WIP are typed refusals before any law (RED WITNESS)" do
      # A float spelling of the injected clock is refused, field-pinned,
      # before any behavioural law runs.
      assert {:error, clock} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: 1_765_833_600.0)

      assert clock.reason == :canonical_float_forbidden
      assert clock.field == :now
      assert clock.value == 1_765_833_600.0

      # Control: the DateTime spelling of the clock admits, so only the
      # float literal can be the refusing law.
      assert {:ok, _} = VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: @weekday)

      # Other wrong clock types are the type-class refusal, never a raise.
      assert {:error, %{reason: :canonical_type_forbidden, field: :now, value: nil}} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: nil)

      # The exact-integer law covers every integer field: float WIP refuses.
      assert {:error, %{reason: :canonical_float_forbidden, field: :active_wip, value: 0.5}} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0.5}, now: @weekday)

      assert {:error, %{reason: :canonical_float_forbidden, field: :wip_ceiling, value: 1.5}} =
               VsmGate.admit(%{plane: :system5_explore, active_wip: 0},
                 now: @weekday,
                 wip_ceiling: 1.5
               )
    end

    test "a live HALF_OPEN_PROBE consult refuses fail-closed (RED WITNESS)" do
      # Through the real AshPPlan.Breaker this state is unobservable to a
      # blocking consult (the probe runs inside the breaker's own
      # handle_call, so a queued :status is answered only after the probe
      # resolves) -- the deterministic witness is the real, spec-shaped
      # status collaborator carrying the machine's half-open state atom.
      {:ok, collab} = StatusCollab.start_link(%{state: :half_open_probe})

      assert {:error, probe_refusal} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                 now: @weekday,
                 breaker_pid: collab
               )

      assert probe_refusal.reason == :breaker_probe_in_flight
      assert probe_refusal.breaker == :half_open_probe
      assert probe_refusal.breaker_pid == collab

      :ok = GenServer.stop(collab, :normal)
    end

    test "a malformed live status reply is a typed refusal (RED WITNESS)" do
      # The same real collaborator carrying the two malformed payload
      # classes of the consult contract: a non-map term, then a map without
      # a known :state. Both refuse typed, with the full reply as :value.
      {:ok, garbage_atom} = StatusCollab.start_link(:garbage_status)
      {:ok, garbage_map} = StatusCollab.start_link(%{breaker_id: "c11_collab", replies: 0})

      assert {:error, malformed} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                 now: @weekday,
                 breaker_pid: garbage_atom
               )

      assert {malformed.reason, malformed.field, malformed.value} ==
               {:canonical_type_forbidden, :breaker_pid, :garbage_status}

      assert {:error, malformed} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                 now: @weekday,
                 breaker_pid: garbage_map
               )

      assert malformed.value == %{breaker_id: "c11_collab", replies: 0}

      # The :breaker_pid type law itself: nil-or-pid; anything else refuses
      # before any process is contacted (no collaborator needed).
      assert {:error, typed} =
               VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                 now: @weekday,
                 breaker_pid: "open"
               )

      assert {typed.reason, typed.field, typed.value} ==
               {:canonical_type_forbidden, :breaker_pid, "open"}

      :ok = GenServer.stop(garbage_atom, :normal)
      :ok = GenServer.stop(garbage_map, :normal)
    end

    if Code.ensure_loaded?(AshPPlan.Breaker) do
      test "a live closed breaker pid admits through the same admit/2 (positive)" do
        # Real AshPPlan.Breaker started WITHOUT :name: an anonymous pid
        # consult, no registry coupling.
        {:ok, breaker} = AshPPlan.Breaker.start_link(policy: %{gate_cpu: 1})

        # Precondition pin on the real machine state before the consult.
        assert %{state: :closed} = AshPPlan.Breaker.status(breaker)

        assert {:ok, %{plane: :autonomous_hardening, pt_date: ~D[2026-12-15]}} =
                 VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                   now: @weekday,
                   breaker_pid: breaker
                 )

        # The consult is read-only: the breaker is still CLOSED, unchanged.
        assert %{state: :closed} = AshPPlan.Breaker.status(breaker)

        :ok = GenServer.stop(breaker, :normal)
      end

      test "a live OPEN_TRIPPED breaker pid refuses with live state + pid provenance (RED WITNESS)" do
        {:ok, breaker} = AshPPlan.Breaker.start_link(policy: %{gate_cpu: 1}, r_max: 5, cool_down: 5)

        # Drive the REAL state machine to OPEN_TRIPPED (the soak.ex driving
        # pattern): exact-integer cost 2 against exact ceiling 1 trips
        # atomically (HWC-E008, :blast_radius_ceiling_breach).
        t0 = 1_765_833_600

        assert {:error, %{reason: :blast_radius_ceiling_breach, breaker_state: :open_tripped}} =
                 AshPPlan.Breaker.admit(breaker, %{gate_cpu: 2}, now: t0)

        # The consult sees the live machine state, not a passed-in atom.
        assert %{state: :open_tripped} = AshPPlan.Breaker.status(breaker)

        assert {:error, refusal} =
                 VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                   now: @weekday,
                   breaker_pid: breaker
                 )

        assert {refusal.reason, refusal.breaker, refusal.breaker_pid} ==
                 {:breaker_open_tripped, :open_tripped, breaker}

        # Control: the SAME request without the live consult admits, so only
        # the live trip can be the refusing law (single-defect flip of the
        # positive leg above).
        assert {:ok, %{plane: :autonomous_hardening}} =
                 VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0}, now: @weekday)

        :ok = GenServer.stop(breaker, :normal)
      end

      test "both breaker opts at one call site refuse as an ambiguous source (RED WITNESS)" do
        # A live CLOSED breaker that would ADMIT through the consult is
        # refused instead: source selection runs fail-closed before any
        # process is contacted.
        {:ok, breaker} = AshPPlan.Breaker.start_link(policy: %{gate_cpu: 1})

        assert {:error, ambiguous} =
                 VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                   now: @weekday,
                   breaker: :open,
                   breaker_pid: breaker
                 )

        assert {ambiguous.reason, ambiguous.law} == {:fm_clip, :ambiguous_breaker_source}

        # :closed is still an atom form: both opts is the same ambiguity.
        assert {:error, ambiguous} =
                 VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
                   now: @weekday,
                   breaker: :closed,
                   breaker_pid: breaker
                 )

        assert {ambiguous.reason, ambiguous.law} == {:fm_clip, :ambiguous_breaker_source}

        :ok = GenServer.stop(breaker, :normal)
      end
    else
      IO.puts(
        "[SKIP] 11_chaos_let_it_crash_court_test.exs: AshPPlan.Breaker not loadable (Hex-pin mode) -- VsmGate live Breaker legs not compiled"
      )
    end
  end
end
