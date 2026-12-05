# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ClusterHardening6Test do
  @moduledoc """
  Armstrong hardening courts, round 6, for `AshA2A.Cluster.Handover` and
  `AshA2A.Cluster.DrainManager`.

    * A SIGTERM must never be swallowed: when no drain manager accepts it, the
      signal handler delegates to the kernel handler.
    * `handle_event(:sigterm, _)` never blocks the signal server.
    * The force-halt backstop runs in its own watcher process and is
      injectable (`:halt_fun` / `:stop_fun`), so it is observable without
      ending the VM.
    * Two managers share one signal handler; only the last one out restores
      the kernel handler.
    * Store faults are logged with a stacktrace and surfaced as error values;
      a dead store ends the lease renewer after consecutive failures.
    * Completion fences on the claim ref (a generation-bumping concurrent write
      is preserved); a regressed generation is refused with its own reason.
    * Deadline-bounded completion, and the F7 emit/drain halves proved
      non-vacuously (a live PubSub delivers; a stopped one fails the broadcast
      yet the checkpoint stands).

  Doubles: the stores are hand-written real store implementations delegating to
  the real ETS store (or an Agent map). The `:fallback`, `:halt_fun` and
  `:stop_fun` recorders replace `:erl_signal_handler.handle_event/2`,
  `System.halt/1` and `System.stop/1` -- the real ones would end the test VM
  (named exception: an infeasible in-process collaborator). Waits are
  deadline-bounded polls or message receives.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshA2A.Cluster.{Checkpoint, DrainManager, Handover}
  alias AshA2A.Cluster.DrainManager.SignalHandler
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore

  @server :erl_signal_server

  defmodule FlagStore do
    @moduledoc false
    # ref: %{table: ets_name, flag: agent}; the agent holds nil | :raise_put | :garbage_get.
    def get(%{table: t, flag: f}, id) do
      if Agent.get(f, & &1) == :garbage_get, do: :weird, else: TaskStore.ETS.get(t, id)
    end

    def list_all(%{table: t}, opts), do: TaskStore.ETS.list_all(t, opts)

    def put(%{table: t, flag: f}, %Task{} = task) do
      if Agent.get(f, & &1) == :raise_put do
        raise "simulated store WriteError for #{task.id}"
      else
        TaskStore.ETS.put(t, task)
      end
    end
  end

  defmodule MapStore do
    @moduledoc false
    # No generation guard: lets a court regress a stored generation.
    def start, do: Agent.start_link(fn -> %{} end)

    def get(agent, id) do
      case Agent.get(agent, &Map.get(&1, id)) do
        nil -> {:error, :not_found}
        task -> {:ok, task}
      end
    end

    def put(agent, task), do: Agent.update(agent, &Map.put(&1, task.id, task))
  end

  def forward_telemetry(event, measurements, meta, pid),
    do: send(pid, {:telemetry, event, measurements, meta})

  setup do
    name = :"hardening6_ets_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: name]})
    {:ok, name: name}
  end

  # -- helpers

  defp uniq(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  defp checkpointed!(name, id, generation \\ nil) do
    task = Task.new(id: id)
    task = if generation, do: %{task | generation: generation}, else: task
    :ok = TaskStore.ETS.put(name, task)
    Checkpoint.land({TaskStore.ETS, name}, id, %{step: 1})
    {:ok, stored} = TaskStore.ETS.get(name, id)
    stored
  end

  defp eventually(fun, budget_ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      {:ok, value} ->
        value

      :retry ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: flunk("condition not met within deadline"),
          else: poll(fun, deadline)
    end
  end

  # Drain-manager opts with recording stop/halt funs (the real ones end the VM).
  defp dm_opts(name, extra \\ []) do
    pid = self()

    Keyword.merge(
      [
        name: name,
        install_signal_handler: false,
        exit_grace_ms: 50,
        stop_fun: fn code -> send(pid, {:stop_called, name, code}) end,
        halt_fun: fn code -> send(pid, {:halt_called, name, code}) end
      ],
      extra
    )
  end

  defp start_dm!(name, extra \\ []) do
    start_supervised!(Supervisor.child_spec({DrainManager, dm_opts(name, extra)}, id: name))
  end

  defp attach_telemetry!(event) do
    id = "h6-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(id, event, &__MODULE__.forward_telemetry/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  # Blocks the calling process until `event` fires or `timeout_ms` elapses. The
  # resume fun runs under a bounded Task (not the test process), so the handler
  # is attached for the calling process itself and detached on the way out.
  defp await_event(event, timeout_ms) do
    id = "h6-await-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(id, event, &__MODULE__.forward_telemetry/4, self())

    try do
      receive do
        {:telemetry, ^event, _m, meta} -> {:ok, meta}
      after
        timeout_ms -> :timeout
      end
    after
      :telemetry.detach(id)
    end
  end

  # A process holding the handover :global lock for `task_id` until `:release`.
  # Callable from any process (the resume fun runs in a Task); `on_exit` is
  # registered only when called from the test process.
  defp hold_lock!(task_id, test_pid \\ nil, opts \\ []) do
    parent = self()
    notify = Keyword.get(opts, :notify, parent)

    pid =
      spawn(fn ->
        req = {{:ash_a2a_rehydrate, task_id}, self()}
        true = :global.set_lock(req, [node()], :infinity)
        send(parent, {:lock_held, self()})

        receive do
          :release -> :ok
        end

        :global.del_lock(req, [node()])
        send(notify, {:lock_released, self()})
      end)

    assert_receive {:lock_held, ^pid}, 2_000
    if test_pid == nil, do: on_exit(fn -> send(pid, :release) end)
    pid
  end

  # Known signal-server state (kernel handler installed, ours absent) whatever
  # a previous test or a supervised app manager left behind; restored on exit.
  defp own_kernel_handler! do
    ours = SignalHandler
    hs = :gen_event.which_handlers(@server)

    restore =
      cond do
        ours in hs ->
          %{names: [first | rest], mode: mode} = :gen_event.call(@server, ours, :snapshot)

          case mode do
            :swapped ->
              :ok =
                :gen_event.swap_handler(@server, {ours, :test_swap}, {:erl_signal_handler, []})

              fn ->
                :ok =
                  :gen_event.swap_handler(
                    @server,
                    {:erl_signal_handler, []},
                    {ours, {first, :swapped}}
                  )

                Enum.each(rest, &:gen_event.call(@server, ours, {:register, &1}))
              end

            :added ->
              :ok = :gen_event.delete_handler(@server, ours, :test_swap)

              fn ->
                :ok = :gen_event.add_handler(@server, ours, {first, :added})
                Enum.each(rest, &:gen_event.call(@server, ours, {:register, &1}))
              end
          end

        :erl_signal_handler in hs ->
          fn -> :ok end

        true ->
          :ok = :gen_event.add_handler(@server, :erl_signal_handler, [])
          fn -> :gen_event.delete_handler(@server, :erl_signal_handler, []) end
      end

    on_exit(restore)
    assert :erl_signal_handler in :gen_event.which_handlers(@server)
    refute ours in :gen_event.which_handlers(@server)
    :ok
  end

  defp handler_state(names, test_pid) do
    %{
      names: names,
      mode: :swapped,
      fallback: fn signal, arg ->
        send(test_pid, {:fallback, signal, arg})
        {:ok, arg}
      end
    }
  end

  # -- HIGH 2 / 4: SIGTERM is never swallowed and never blocks the signal server

  test "HIGH2: sigterm against a dead manager delegates to the kernel handler" do
    dead = uniq(:h6_dead)
    state = handler_state([dead], self())

    assert {:ok, ^state} = SignalHandler.handle_event(:sigterm, state)
    assert_receive {:fallback, :sigterm, {}}, 3_000
  end

  test "HIGH2: a live manager accepting the drain means no kernel fallback" do
    dm = uniq(:h6_live)
    start_dm!(dm)
    state = handler_state([dm], self())

    assert {:ok, ^state} = SignalHandler.handle_event(:sigterm, state)
    assert_receive {:stop_called, ^dm, 0}, 3_000
    refute_received {:fallback, _, _}
    assert_receive {:halt_called, ^dm, 0}, 3_000
  end

  test "4: handle_event(:sigterm) returns at once even when the manager is blocked" do
    dm = uniq(:h6_busy)
    pid = start_dm!(dm)
    state = handler_state([dm], self())

    :ok = :sys.suspend(pid)

    task = Elixir.Task.async(fn -> SignalHandler.handle_event(:sigterm, state) end)

    case Elixir.Task.yield(task, 1_000) do
      {:ok, {:ok, ^state}} ->
        :ok

      other ->
        Elixir.Task.shutdown(task, :brutal_kill)
        :sys.resume(pid)
        flunk("handle_event blocked or misbehaved: #{inspect(other)}")
    end

    :ok = :sys.resume(pid)

    # The dispatched drain really reached the manager once it was runnable.
    eventually(fn ->
      if DrainManager.status(dm).phase != :serving, do: {:ok, :cordoned}, else: :retry
    end)

    assert_receive {:stop_called, ^dm, 0}, 3_000
    refute_received {:fallback, _, _}
  end

  # -- (1) halt backstop

  test "1: halt_after_drain stops gracefully, then force-halts from a watcher that outlives the manager" do
    dm = uniq(:h6_halt)
    pid = start_dm!(dm, halt_after_drain: true, drain_timeout_ms: 100, exit_grace_ms: 500)

    assert {:ok, _deadline} = DrainManager.drain(dm)
    assert_receive {:stop_called, ^dm, 0}, 3_000

    # The graceful stop would shut the manager down: kill it, and the
    # backstop (armed in a separate process) must still fire.
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 3_000

    assert_receive {:halt_called, ^dm, 0}, 5_000
  end

  test "1: without halt_after_drain nothing stops or halts" do
    dm = uniq(:h6_nohalt)
    pid = start_dm!(dm, drain_timeout_ms: 100)
    ref = Process.monitor(pid)

    assert {:ok, _deadline} = DrainManager.drain(dm)
    assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 3_000
    refute_received {:stop_called, _, _}
    refute_received {:halt_called, _, _}
  end

  # -- S-a2a11: SIGTERM during an explicit non-halt drain upgrades to halt

  defp track_worker!(dm, task_id) do
    worker =
      spawn(fn ->
        :ok = DrainManager.track(dm, task_id, frame: %{n: 1})

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn -> Process.exit(worker, :kill) end)

    eventually(fn ->
      if {:ok, [task_id]} == DrainManager.tracked(dm), do: {:ok, 1}, else: :retry
    end)

    worker
  end

  test "S-a2a11: SIGTERM during an explicit non-halt drain upgrades halt and the node stops" do
    dm = uniq(:h6_upg)
    start_dm!(dm, drain_timeout_ms: 400)
    track_worker!(dm, "h6-upg")

    assert {:ok, _deadline} = DrainManager.drain(dm)
    refute DrainManager.status(dm).halt_after_drain

    # A repeat non-halt drain changes nothing.
    assert {:error, :already_draining} = DrainManager.drain(dm)
    refute DrainManager.status(dm).halt_after_drain

    # The SIGTERM path (halt: true) is accepted as an upgrade, not dropped.
    assert {:ok, :halt_upgraded} = DrainManager.drain(dm, halt: true)
    assert DrainManager.status(dm).halt_after_drain

    state = handler_state([dm], self())
    assert {:ok, ^state} = SignalHandler.handle_event(:sigterm, state)

    assert_receive {:stop_called, ^dm, 0}, 3_000
    assert_receive {:halt_called, ^dm, 0}, 3_000
    refute_received {:fallback, _, _}
  end

  test "S-a2a11: a halt drain once :exiting answers :too_late (stop already underway)" do
    dm = uniq(:h6_late)
    start_dm!(dm, halt_after_drain: true, drain_timeout_ms: 100)

    assert {:ok, _deadline} = DrainManager.drain(dm)
    assert_receive {:stop_called, ^dm, 0}, 3_000

    assert %{phase: :exiting} = DrainManager.status(dm)
    assert {:error, :too_late} = DrainManager.drain(dm, halt: true)
    assert {:error, :already_draining} = DrainManager.drain(dm)
  end

  # -- (3) two managers, one handler

  test "3: owner exits first -- the second manager keeps routing, last out restores" do
    own_kernel_handler!()
    m1 = uniq(:h6_m1)
    m2 = uniq(:h6_m2)

    start_dm!(m1, install_signal_handler: true)
    assert %{names: [^m1], mode: :swapped} = :gen_event.call(@server, SignalHandler, :snapshot)

    start_dm!(m2, install_signal_handler: true)
    assert %{names: names} = :gen_event.call(@server, SignalHandler, :snapshot)
    assert Enum.sort(names) == Enum.sort([m1, m2])

    :ok = stop_supervised(m1)
    hs = :gen_event.which_handlers(@server)
    assert SignalHandler in hs
    refute :erl_signal_handler in hs
    assert %{names: [^m2]} = snapshot = :gen_event.call(@server, SignalHandler, :snapshot)

    # Routing still reaches the survivor.
    state = Map.put(snapshot, :fallback, handler_state([], self()).fallback)
    assert {:ok, _} = SignalHandler.handle_event(:sigterm, state)
    assert_receive {:stop_called, ^m2, 0}, 3_000
    refute_received {:fallback, _, _}

    :ok = stop_supervised(m2)

    eventually(fn ->
      hs = :gen_event.which_handlers(@server)

      if :erl_signal_handler in hs and SignalHandler not in hs, do: {:ok, hs}, else: :retry
    end)
  end

  test "3: non-owner exits first -- ownership and routing stay with the first manager" do
    own_kernel_handler!()
    m1 = uniq(:h6_o1)
    m2 = uniq(:h6_o2)

    start_dm!(m1, install_signal_handler: true)
    start_dm!(m2, install_signal_handler: true)

    :ok = stop_supervised(m2)
    hs = :gen_event.which_handlers(@server)
    assert SignalHandler in hs
    refute :erl_signal_handler in hs
    assert %{names: [^m1], mode: :swapped} = :gen_event.call(@server, SignalHandler, :snapshot)

    :ok = stop_supervised(m1)
    hs = :gen_event.which_handlers(@server)
    assert :erl_signal_handler in hs
    refute SignalHandler in hs
  end

  # -- (5) store boundary

  test "5: a store raise is logged with its stacktrace and surfaced as an error value", %{
    name: name
  } do
    task = checkpointed!(name, "h6-raise")
    {:ok, flag} = Agent.start_link(fn -> :raise_put end)
    store = {FlagStore, %{table: name, flag: flag}}

    log =
      capture_log(fn ->
        send(self(), {:res, Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, :x} end)})
      end)

    assert_receive {:res, {:error, %{task_id: "h6-raise", reason: {:store_raised, _}}}}
    assert log =~ "store put raised"
    assert log =~ "simulated store WriteError"
    assert log =~ "FlagStore.put"
  end

  test "5: an off-contract store reply is a typed error, not a crash or a claim_lost", %{
    name: name
  } do
    task = checkpointed!(name, "h6-garbage")
    {:ok, flag} = Agent.start_link(fn -> :garbage_get end)
    store = {FlagStore, %{table: name, flag: flag}}

    assert {:error, %{reason: {:unexpected_store_reply, :weird}}} =
             Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, :x} end)
  end

  # -- (6) lease renewer cap

  test "6: a dead store ends the renewer after 5 consecutive failures, each logged", %{
    name: name
  } do
    task = checkpointed!(name, "h6-lease")
    {:ok, flag} = Agent.start_link(fn -> nil end)
    store = {FlagStore, %{table: name, flag: flag}}
    test_pid = self()

    resume = fn _t, _f ->
      Agent.update(flag, fn _ -> :raise_put end)

      case await_event([:ash_a2a, :cluster, :handover, :lease_abandoned], 5_000) do
        {:ok, meta} -> send(test_pid, {:abandoned, meta})
        :timeout -> :ok
      end

      Agent.update(flag, fn _ -> nil end)
      {:ok, :r}
    end

    log =
      capture_log(fn ->
        send(self(), {:res, Handover.rehydrate_one(store, task, resume, claim_ttl_ms: 150)})
      end)

    assert_received {:abandoned, %{task_id: "h6-lease", consecutive_failures: 5}}
    assert_receive {:res, {:ok, %{task_id: "h6-lease", result: :r}}}
    assert log =~ "failed (5/5)"
    assert log =~ "abandoned after 5 consecutive failures"
    assert {:ok, %Task{status: %{state: :completed}}} = TaskStore.ETS.get(name, "h6-lease")
  end

  test "6b: consecutive lock_unavailable has its own cap and abandons the lease", %{name: name} do
    task = checkpointed!(name, "h6-lockcap")
    test_pid = self()

    resume = fn _t, _f ->
      holder = hold_lock!("h6-lockcap", test_pid)

      case await_event([:ash_a2a, :cluster, :handover, :lease_abandoned], 10_000) do
        {:ok, meta} -> send(test_pid, {:abandoned, meta})
        :timeout -> :ok
      end

      send(holder, :release)

      receive do
        {:lock_released, ^holder} -> :ok
      after
        2_000 -> :ok
      end

      {:ok, :r}
    end

    capture_log(fn ->
      send(
        self(),
        {:res,
         Handover.rehydrate_one(
           {TaskStore.ETS, name},
           task,
           resume,
           claim_ttl_ms: 150,
           max_lock_unavailable: 3,
           renew_lock_retries: 1
         )}
      )
    end)

    assert_received {:abandoned,
                     %{task_id: "h6-lockcap", consecutive_failures: 3, reason: :lock_unavailable}}

    # The completion fence, not the renewer, carries effect-once.
    assert_receive {:res, {:ok, %{task_id: "h6-lockcap", result: :r}}}
    assert {:ok, %Task{status: %{state: :completed}}} = TaskStore.ETS.get(name, "h6-lockcap")
  end

  @tag timeout: 240_000
  test "6c: renew_lock_retries is honored (ratio fence: few attempts abandon sooner)", %{
    name: name
  } do
    test_pid = self()

    # Time from lock-held to lease abandonment with a held lock. Each renewal
    # makes `retries` :global.trans attempts, with :global's own random backoff
    # between them, so more attempts means a longer window per renewal.
    round = fn id, retries ->
      task = checkpointed!(name, id)

      resume = fn _t, _f ->
        holder = hold_lock!(id, test_pid)
        started = System.monotonic_time(:millisecond)

        elapsed =
          case await_event([:ash_a2a, :cluster, :handover, :lease_abandoned], 60_000) do
            {:ok, _meta} -> System.monotonic_time(:millisecond) - started
            :timeout -> :timeout
          end

        send(holder, :release)

        receive do
          {:lock_released, ^holder} -> :ok
        after
          2_000 -> :ok
        end

        send(test_pid, {:elapsed, elapsed})
        {:ok, :r}
      end

      capture_log(fn ->
        assert {:ok, _} =
                 Handover.rehydrate_one(
                   {TaskStore.ETS, name},
                   task,
                   resume,
                   claim_ttl_ms: 150,
                   max_lock_unavailable: 2,
                   renew_lock_retries: retries
                 )
      end)

      assert_received {:elapsed, elapsed}
      assert is_integer(elapsed)
      elapsed
    end

    few = for i <- 1..2, do: round.("h6-ratio-few-#{i}", 1)
    many = for i <- 1..2, do: round.("h6-ratio-many-#{i}", 6)

    assert Enum.min(few) < Enum.min(many)
  end

  test "6d: renew_lock_retries must be a positive integer (raises before claiming)", %{
    name: name
  } do
    task = checkpointed!(name, "h6-badretries")

    for bad <- [:infinity, 0, -1, 1.5, "5", nil] do
      assert_raise ArgumentError, ~r/renew_lock_retries/, fn ->
        Handover.rehydrate_one(
          {TaskStore.ETS, name},
          task,
          fn _t, _f -> {:ok, :never} end,
          renew_lock_retries: bad
        )
      end
    end

    # Never claimed: the task is still checkpointed with no live claim.
    assert {:ok, %Task{} = stored} = TaskStore.ETS.get(name, "h6-badretries")
    assert Checkpoint.checkpointed?(stored)
  end

  # -- (8) completion fencing

  test "F6: a concurrent generation-bumping write is preserved by completion", %{name: name} do
    task = checkpointed!(name, "h6-gen")
    base = task.generation || 1

    resume = fn _t, _f ->
      {:ok, cur} = TaskStore.ETS.get(name, "h6-gen")

      :ok =
        TaskStore.ETS.put(name, %{
          cur
          | generation: (cur.generation || 1) + 3,
            metadata: Map.put(cur.metadata, "h6.extra", 7)
        })

      {:ok, :r}
    end

    assert {:ok, [%{result: :r}]} = Handover.rehydrate({TaskStore.ETS, name}, resume)
    assert {:ok, stored} = TaskStore.ETS.get(name, "h6-gen")
    assert stored.status.state == :completed
    assert stored.metadata["h6.extra"] == 7
    assert stored.generation > base + 3
    refute Checkpoint.checkpointed?(stored)
    assert {:ok, :r} = Handover.result(stored)
  end

  test "8: a regressed generation is refused with its own reason, not claim_lost" do
    {:ok, agent} = MapStore.start()
    store = {MapStore, agent}
    :ok = MapStore.put(agent, %{Task.new(id: "h6-reg") | generation: 5})
    Checkpoint.land(store, "h6-reg", %{step: 1})
    {:ok, task} = MapStore.get(agent, "h6-reg")

    resume = fn _t, _f ->
      {:ok, cur} = MapStore.get(agent, "h6-reg")
      :ok = MapStore.put(agent, %{cur | generation: 2})
      {:ok, :r}
    end

    assert {:error, %{task_id: "h6-reg", reason: {:handover, :generation_regressed}}} =
             Handover.rehydrate_one(store, task, resume)

    {:ok, stored} = MapStore.get(agent, "h6-reg")
    refute Task.terminal?(stored)
  end

  test "F2: effect marker blocked past its deadline is effect_unrecorded; claim kept, effect ran once",
       %{name: name} do
    task = checkpointed!(name, "h6-f2")
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    test_pid = self()

    resume = fn _t, _f ->
      Agent.update(counter, &(&1 + 1))
      send(test_pid, {:holder, hold_lock!("h6-f2", test_pid, notify: test_pid)})
      {:ok, :done}
    end

    assert {:error, %{task_id: "h6-f2", reason: {:effect_unrecorded, :lock_unavailable}}} =
             Handover.rehydrate_one(
               {TaskStore.ETS, name},
               task,
               resume,
               release_deadline_ms: 200,
               completion_deadline_ms: 200
             )

    assert_received {:holder, holder}
    send(holder, :release)
    assert_receive {:lock_released, ^holder}, 2_000

    assert Agent.get(counter, & &1) == 1
    assert {:ok, stored} = TaskStore.ETS.get(name, "h6-f2")
    assert Checkpoint.checkpointed?(stored)
    refute Task.terminal?(stored)
    assert is_map(stored.metadata["a2a.cluster.claim"])
  end

  # -- F7: emit and drain halves, non-vacuous

  test "F7: emit delivers on a live PubSub; a stopped PubSub fails the broadcast yet emit is :ok and the drain still checkpoints",
       %{name: name} do
    ps = uniq(:h6_ps)
    start_supervised!(Supervisor.child_spec({Phoenix.PubSub, name: ps}, id: :h6_ps))
    prior_env = Application.fetch_env(:ash_a2a, :cluster_pubsub)

    on_exit(fn ->
      case prior_env do
        {:ok, value} -> Application.put_env(:ash_a2a, :cluster_pubsub, value)
        :error -> Application.delete_env(:ash_a2a, :cluster_pubsub)
      end
    end)

    Application.put_env(:ash_a2a, :cluster_pubsub, {ps, "h6:topic"})
    attach_telemetry!([:ash_a2a, :cluster, :handover])
    :ok = Phoenix.PubSub.subscribe(ps, "h6:topic")

    # Live: Handover.emit alone delivers on both channels.
    assert :ok = Handover.emit("h6-live", reason: :drain)
    assert_receive {:ash_a2a_cluster_handover, %{task_id: "h6-live", reason: :drain}}, 2_000
    assert_receive {:telemetry, [:ash_a2a, :cluster, :handover], _, %{task_id: "h6-live"}}, 2_000

    # Stopped: the broadcast itself must fail (vacuity guard), emit must not.
    # Registry.register (via subscribe) links this process to the PubSub
    # registry; stopping it sends us an EXIT :shutdown. Trap it so the test
    # survives to observe emit's behavior.
    Process.flag(:trap_exit, true)
    :ok = stop_supervised(:h6_ps)

    # The raw broadcast on a stopped PubSub may raise, exit or return
    # {:error, _}; any of the three is accepted, but it must NOT be :ok --
    # otherwise the "stopped" half would be vacuous.
    broadcast_outcome =
      try do
        Phoenix.PubSub.broadcast(ps, "h6:topic", :probe)
      rescue
        error -> {:raised, error}
      catch
        kind, value -> {kind, value}
      end

    refute broadcast_outcome == :ok

    assert match?({:raised, _}, broadcast_outcome) or match?({:exit, _}, broadcast_outcome) or
             match?({:throw, _}, broadcast_outcome) or match?({:error, _}, broadcast_outcome)

    assert :ok = Handover.emit("h6-dead")
    assert_receive {:telemetry, [:ash_a2a, :cluster, :handover], _, %{task_id: "h6-dead"}}, 2_000

    # A dead subscription proves nothing by silence. Prove absence against a
    # LIVE second subscription: the dead emit left it empty, and the same
    # subscription receives the next emit once the config points at it.
    ps2 = uniq(:h6_ps2)
    start_supervised!(Supervisor.child_spec({Phoenix.PubSub, name: ps2}, id: :h6_ps2))
    :ok = Phoenix.PubSub.subscribe(ps2, "h6:topic2")
    assert :ok = Handover.emit("h6-dead-2")
    refute_received {:ash_a2a_cluster_handover, _}

    Application.put_env(:ash_a2a, :cluster_pubsub, {ps2, "h6:topic2"})
    assert :ok = Handover.emit("h6-live-2")
    assert_receive {:ash_a2a_cluster_handover, %{task_id: "h6-live-2"}}, 2_000
    refute_received {:ash_a2a_cluster_handover, %{task_id: "h6-dead" <> _}}
    Application.put_env(:ash_a2a, :cluster_pubsub, {ps, "h6:topic"})

    # Drain half: the same dead PubSub, a real drain checkpoint.
    :ok = TaskStore.ETS.put(name, Task.new(id: "h6-drain"))
    dm = uniq(:h6_drain)
    pid = start_dm!(dm, task_store: {TaskStore.ETS, name}, drain_timeout_ms: 100)

    worker =
      spawn(fn ->
        :ok = DrainManager.track(dm, "h6-drain", frame: %{n: 1})

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn -> Process.exit(worker, :kill) end)

    eventually(fn ->
      if {:ok, ["h6-drain"]} == DrainManager.tracked(dm), do: {:ok, 1}, else: :retry
    end)

    ref = Process.monitor(pid)
    {:ok, _deadline} = DrainManager.drain(dm)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 3_000

    assert {:ok, stored} = TaskStore.ETS.get(name, "h6-drain")
    assert Checkpoint.checkpointed?(stored)
    assert %{"frame" => %{n: 1}} = stored.metadata[Checkpoint.metadata_key()]
  end
end
