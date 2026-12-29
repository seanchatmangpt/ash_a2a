# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Cluster.DrainManager do
  @moduledoc """
  Two-phase graceful drain (FR-04 / ARD 3.4): intercept `SIGTERM`, cordon,
  drain, evacuate, exit clean -- all inside Kubernetes' 30s grace period.

  ## Phases

    * **Phase 1 -- Cordon (immediate)**: OS `SIGTERM` (intercepted by
      `AshA2A.Cluster.DrainManager.SignalHandler` installed on
      `:erl_signal_server` in `init/1`, or a direct `:sigterm` message /
      `drain/2` call) flips the manager to `:cordoned`.
      From this moment the drain-aware health surface
      (`AshA2A.Cluster.HealthPlug`) answers `503` + `Retry-After` on new
      requests, and new work is refused with `{:error, :cordoned}`, while
      every already-running task keeps running.
    * **Phase 2 -- Drain (`:drain_timeout_ms`, default `25_000`)**: tasks
      registered under the task supervisor via `track/3` are given until the
      deadline to conclude. A task that finishes in time is released (its
      `DOWN` arrives with a `:normal` exit); a task that does not has its
      execution frame checkpointed into the durable task store
      (`AshA2A.Cluster.Checkpoint.land/4` -- landing raises on any store
      failure, so drain never reports a checkpoint it does not have), the
      worker is then stopped, and a cluster handover event is emitted so
      peers rehydrate it (`AshA2A.Cluster.Handover`).
    * **Phase 3 -- Exit**: with no tracked work left, the manager emits its
      drain-complete telemetry with real measured timings and stops
      (`:shutdown`), staying well inside the 30s `SIGKILL` budget
      (cordon 0s + drain <= 25s + exit <= 2s <= 27s).

  With `halt_after_drain: true` (container mode) the manager additionally
  shuts the whole runtime down once the tree is drained, so the container
  really exits instead of leaving an empty supervisor behind.

  ## Wiring a task in

      # inside the task process, right after start:
      :ok = AshA2A.Cluster.DrainManager.track(task_id, frame: my_frame)

      # whenever the frame advances:
      :ok = AshA2A.Cluster.DrainManager.update_frame(task_id, new_frame)

      # when the work concludes (the DOWN on normal exit also releases):
      :ok = AshA2A.Cluster.DrainManager.release(task_id)

  A `track/3` from a task that starts after cordon is refused with
  `{:error, :cordoned}` -- new work is rejected, existing work continues.

  ## Current wiring status

  No caller inside `lib/` registers workers via `track/3` yet, so `tracked`
  is `%{}` in a stock deployment and a drain checkpoints nothing. The manager
  emits `[:ash_a2a, :cluster, :drain, :no_workers_tracked]` telemetry and a
  `Logger.warning/1` when a drain starts with zero tracked workers, so this
  gap is visible instead of silent.

  ## Bounded checkpointing

  At the drain deadline every tracked frame is landed concurrently, each in
  its own `Task.Supervisor.async_nolink/2` task under a shared
  `:checkpoint_timeout_ms` deadline. A hung store call is killed and typed
  as `:checkpoint_timeout` (`task_skipped` telemetry); the container-mode
  force-halt watcher is armed BEFORE checkpointing starts, so a wedged store
  can never prevent the node from exiting.

  ## Restart

  The manager is `restart: :transient`: a crash is restarted by its
  supervisor (so `/healthz` recovers), while the normal `:shutdown` exit
  after a completed drain stays stopped.
  """

  use GenServer, restart: :transient

  alias AshA2A.Cluster.Checkpoint
  alias AshA2A.Cluster.Handover

  require Logger

  @default_drain_timeout_ms 25_000
  # Delay between the drain finishing and the `:halt` message (container mode);
  # the force-halt watcher is armed for this plus `:exit_grace_ms`.
  @halt_message_delay_ms 50
  @default_retry_after_s 30
  @default_exit_grace_ms 2_000
  @tick_interval_ms 50
  @max_finished 1_000
  @default_checkpoint_timeout_ms 3_000
  # Explicit bound on every manager call. The manager can be busy inside
  # `finish_drain/2` (checkpoint deadline + sequential worker stops), so the
  # bound exceeds the 5s GenServer default instead of relying on it silently.
  @call_timeout_ms 10_000

  defstruct [
    :name,
    :checkpoint_sup,
    :checkpoint_timeout_ms,
    :task_supervisor,
    :task_store,
    :drain_timeout_ms,
    :retry_after_s,
    :exit_grace_ms,
    :halt_after_drain,
    :halt_fun,
    :stop_fun,
    :deadline,
    :cordon_at,
    :drained_at,
    :signal_handler,
    :handler_owner,
    phase: :serving,
    tracked: %{},
    finished: %{},
    finished_order: :queue.new(),
    checkpointed: MapSet.new()
  ]

  @type phase :: :serving | :cordoned | :exiting

  # -- Supervision

  @doc """
  Starts the manager. Options:

    * `:name` -- registered name (default `AshA2A.Cluster.DrainManager`).
    * `:task_supervisor` -- the `Task.Supervisor` name whose tracked tasks
      belong to this node's drain domain (informational; tracking is
      cooperative via `track/3`).
    * `:task_store` -- `{module, ref}` tuple (e.g.
      `{AshA2A.TaskStore.Ekv, MyStore}`) used to land checkpoints.
    * `:drain_timeout_ms` -- Phase 2 budget (default `25_000`).
    * `:checkpoint_timeout_ms` -- shared deadline for landing all tracked
      frames at drain end (default `3_000`); overruns are killed and skipped.
    * `:retry_after_s` -- `Retry-After` seconds served while cordoned
      (default `30`).
    * `:exit_grace_ms` -- Phase 3 budget after the drain deadline
      (default `2_000`).
    * `:halt_after_drain` -- when `true`, shut the whole runtime down once
      the drain completes (container mode; default `false`).
    * `:stop_fun` -- arity-1 function the manager calls (with `0`) for the
      graceful runtime stop in container mode (default `&System.stop/1`).
    * `:halt_fun` -- arity-1 function the force-halt backstop calls (with `0`)
      once `:exit_grace_ms` has passed after the drain (default
      `&System.halt/1`). The backstop runs in a separate spawned watcher
      process, so it still fires if the manager has already been shut down by
      the graceful stop. Both funs are injectable so a court can observe the
      stop and halt without ending the VM.
    * `:install_signal_handler` -- when `true` (default), `init/1` swaps the
      kernel's default `:erl_signal_handler` out of the `:erl_signal_server`
      `gen_event` manager for `AshA2A.Cluster.DrainManager.SignalHandler`,
      which routes a real OS `SIGTERM` into `drain/2` and delegates every
      other signal to the kernel handler's logic. This is the supported
      interception point on OTP 26+, where `SIGTERM` never reaches
      `:os.set_signal(:sigterm, :handle)` (the kernel handler calls
      `init:stop()` directly). Pass `false` when another component owns the
      node's signal disposition.
  """
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) when is_list(opts) do
    case validate_task_store(Keyword.get(opts, :task_store)) do
      {:ok, _store} ->
        name = Keyword.get(opts, :name, __MODULE__)
        GenServer.start_link(__MODULE__, opts, name: name)

      {:error, _reason} = error ->
        error
    end
  end

  # -- Public API

  @doc "Current phase plus effective configuration and live counters."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__), do: GenServer.call(server, :status, @call_timeout_ms)

  @doc "`{:ok, cordoned?}` -- is the node cordoned (Phase 1 entered)?"
  @spec cordoned?(GenServer.server()) :: {:ok, boolean()} | {:error, term()}
  def cordoned?(server \\ __MODULE__) do
    case :persistent_term.get({__MODULE__, :cordoned, server}, :undefined) do
      true ->
        if server_alive?(server), do: {:ok, true}, else: {:error, :drain_manager_unavailable}

      false ->
        if server_alive?(server) do
          {:ok, false}
        else
          {:error, :drain_manager_unavailable}
        end

      :undefined ->
        GenServer.call(server, :cordoned?, @call_timeout_ms)
    end
  catch
    :exit, _reason -> {:error, :drain_manager_unavailable}
  end

  @doc false
  def server_alive?(nil), do: false
  def server_alive?(pid) when is_pid(pid), do: pid_alive?(pid)
  def server_alive?(name) when is_atom(name), do: Process.whereis(name) != nil
  def server_alive?({:global, _} = server), do: registered_alive?(server)
  def server_alive?({:via, mod, _} = server) when is_atom(mod), do: registered_alive?(server)
  def server_alive?(_other), do: false

  defp registered_alive?(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) -> pid_alive?(pid)
      _other -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp pid_alive?(pid) when is_pid(pid) and node(pid) == node(), do: Process.alive?(pid)

  defp pid_alive?(pid) when is_pid(pid) do
    :erpc.call(node(pid), Process, :alive?, [pid], 1_000) == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp pid_alive?(_other), do: false

  @doc """
  Registers the calling process as the worker for `task_id`.

  Call from inside the task process. Returns `{:error, :cordoned}` once
  Phase 1 has begun -- new work is rejected, existing work continues.
  """
  @spec track(GenServer.server(), String.t(), keyword()) :: :ok | {:error, :cordoned}
  def track(server \\ __MODULE__, task_id, opts \\ []) when is_binary(task_id) do
    GenServer.call(server, {:track, task_id, self(), opts}, @call_timeout_ms)
  end

  @doc "Publishes the calling task's current resumable execution frame."
  @spec update_frame(GenServer.server(), String.t(), term()) :: :ok | {:error, :untracked_frame}
  def update_frame(server \\ __MODULE__, task_id, frame) do
    GenServer.call(server, {:update_frame, task_id, frame}, @call_timeout_ms)
  end

  @doc "Releases `task_id` (work concluded). The `DOWN` on a normal exit also releases."
  @spec release(GenServer.server(), String.t()) :: :ok
  def release(server \\ __MODULE__, task_id) do
    GenServer.call(server, {:release, task_id}, @call_timeout_ms)
  end

  @doc """
  `{:ok, task_ids}` -- tasks currently tracked and still running.
  """
  @spec tracked(GenServer.server()) :: {:ok, [String.t()]}
  def tracked(server \\ __MODULE__), do: GenServer.call(server, :tracked, @call_timeout_ms)

  @doc "IDs of tasks whose frames were durably checkpointed at the drain deadline."
  @spec checkpointed(GenServer.server()) :: {:ok, [String.t()]}
  def checkpointed(server \\ __MODULE__)
      when is_atom(server) or is_pid(server) or is_tuple(server) do
    case GenServer.call(server, :checkpointed, @call_timeout_ms) do
      {:ok, _} = ok -> ok
      other -> other
    end
  end

  @doc """
  Initiates the drain (Phase 1) without an OS `SIGTERM` -- the exact state
  transition the signal handler performs. Returns `{:ok, deadline}`.

  With `halt: true` (what the SIGTERM signal handler passes), the runtime
  itself shuts down once Phase 3 completes -- container SIGTERM semantics.

  When a drain is already in flight, `halt: true` upgrades it to halt-after-drain
  and answers `{:ok, :halt_upgraded}` (so a SIGTERM during an explicit non-halt
  drain still stops the node). Once the manager is `:exiting` the stop is
  already underway and the answer is `{:error, :too_late}`. Any other repeat
  drain answers `{:error, :already_draining}`.
  """
  @spec drain(GenServer.server(), keyword()) ::
          {:ok, non_neg_integer() | :halt_upgraded}
          | {:error, :already_draining | :too_late}
  def drain(server \\ __MODULE__, opts \\ []) do
    GenServer.call(server, {:drain, Keyword.get(opts, :halt, false)}, @call_timeout_ms)
  end

  # -- GenServer callbacks

  @impl true
  def init(opts) do
    case base_state(opts) do
      {:ok, state} ->
        # Trap exits so `terminate/2` runs on supervisor shutdown and erases the
        # persistent_term flag.
        Process.flag(:trap_exit, true)
        install_signal_handler? = Keyword.get(opts, :install_signal_handler, true)

        handler_result =
          if install_signal_handler? do
            install_signal_handler(state.name)
          else
            {:not_installed, nil}
          end

        case handler_result do
          {{:error, reason}, nil} ->
            {:stop, {:signal_handler_install_failed, reason}}

          {signal_handler, handler_owner} ->
            {:ok, checkpoint_sup} = Task.Supervisor.start_link()

            state = %{
              state
              | checkpoint_sup: checkpoint_sup,
                signal_handler: signal_handler,
                handler_owner: handler_owner
            }

            set_cordoned_flags(state, false)

            :telemetry.execute([:ash_a2a, :cluster, :drain, :init], %{count: 1}, %{
              drain_manager: state.name,
              drain_timeout_ms: state.drain_timeout_ms,
              signal_handler: install_signal_handler?
            })

            {:ok, state}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp base_state(opts) do
    with {:ok, task_store} <- validate_task_store(Keyword.get(opts, :task_store)),
         {:ok, checkpoint_timeout_ms} <-
           validate_non_neg_int(
             opts,
             :checkpoint_timeout_ms,
             @default_checkpoint_timeout_ms
           ),
         {:ok, drain_timeout_ms} <-
           validate_non_neg_int(opts, :drain_timeout_ms, @default_drain_timeout_ms),
         {:ok, retry_after_s} <-
           validate_non_neg_int(opts, :retry_after_s, @default_retry_after_s),
         {:ok, exit_grace_ms} <-
           validate_non_neg_int(opts, :exit_grace_ms, @default_exit_grace_ms) do
      {:ok,
       %__MODULE__{
         name: Keyword.get(opts, :name, __MODULE__),
         task_supervisor: Keyword.get(opts, :task_supervisor),
         task_store: task_store,
         checkpoint_timeout_ms: checkpoint_timeout_ms,
         drain_timeout_ms: drain_timeout_ms,
         retry_after_s: retry_after_s,
         exit_grace_ms: exit_grace_ms,
         halt_after_drain: Keyword.get(opts, :halt_after_drain, false),
         halt_fun: Keyword.get(opts, :halt_fun, &System.halt/1),
         stop_fun: Keyword.get(opts, :stop_fun, &System.stop/1)
       }}
    end
  end

  defp validate_non_neg_int(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value >= 0 -> {:ok, value}
      other -> {:error, {:invalid_option, key, other}}
    end
  end

  defp validate_task_store(nil), do: {:error, :missing_task_store}

  defp validate_task_store({store_mod, _store_ref} = task_store)
       when is_atom(store_mod) and not is_nil(store_mod),
       do: {:ok, task_store}

  defp validate_task_store(other), do: {:error, {:invalid_task_store, other}}

  # OTP 26+: SIGTERM is handled by the kernel's `:erl_signal_handler` (which
  # calls `init:stop()` outright) and never reaches `:os.set_signal/2`. The
  # supported interception point is the `:erl_signal_server` gen_event
  # manager: swap the default handler out and put ours in. Every signal we
  # do not own is delegated to the kernel handler's real logic.
  #
  # Ownership: the one installed `SignalHandler` carries the list of managers
  # that registered with it. The first manager swaps it in (`:swapped`, or
  # `:added` when the kernel handler was absent); later managers JOIN it
  # (`:registered`) instead of fighting for the slot. On terminate a manager
  # only unregisters itself; the handler restores the kernel disposition
  # atomically, inside the signal server, when the LAST registered manager
  # leaves -- so a second manager's exit never strips routing from the first.
  defp install_signal_handler(name) do
    with :none <- join_signal_handler(name),
         :none <- swap_in_signal_handler(name),
         :none <- join_signal_handler(name) do
      add_signal_handler(name)
    end
  end

  defp join_signal_handler(name) do
    case :gen_event.call(:erl_signal_server, __MODULE__.SignalHandler, {:register, name}) do
      :ok -> {:ok, :registered}
      _not_installed -> :none
    end
  catch
    :exit, _reason -> :none
  end

  defp swap_in_signal_handler(name) do
    case :gen_event.swap_handler(
           :erl_signal_server,
           {:erl_signal_handler, []},
           {__MODULE__.SignalHandler, {name, :swapped}}
         ) do
      :ok -> {:ok, :swapped}
      _error -> :none
    end
  catch
    :exit, _reason -> :none
  end

  # Fallback: add alongside the kernel handler (SIGTERM both begins our drain
  # and triggers the kernel's init:stop(); the drain deadline still bounds
  # Phase 2 and System.stop is idempotent). Surfaces failure instead of
  # claiming the signal is routed.
  defp add_signal_handler(name) do
    case :gen_event.add_handler(
           :erl_signal_server,
           __MODULE__.SignalHandler,
           {name, :added}
         ) do
      :ok ->
        {:ok, :added}

      error ->
        Logger.error(
          "ash_a2a drain #{inspect(name)}: could not install SIGTERM handler: " <>
            inspect(error)
        )

        {{:error, error}, nil}
    end
  catch
    :exit, reason ->
      Logger.error(
        "ash_a2a drain #{inspect(name)}: SIGTERM handler install exited: #{inspect(reason)}"
      )

      {{:error, {:exit, reason}}, nil}
  end

  # Only a manager that registered unregisters; never raises. The handler
  # decides (atomically) whether this was the last owner and restores the
  # kernel disposition itself.
  defp restore_signal_handler(%__MODULE__{handler_owner: owner, name: name})
       when owner in [:swapped, :added, :registered] do
    case :gen_event.call(:erl_signal_server, __MODULE__.SignalHandler, {:unregister, name}) do
      reply when reply in [:restored, :removed, :remaining] ->
        :ok

      {:error, :bad_module} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "ash_a2a drain #{inspect(name)}: could not restore signal handler: #{inspect(reason)}"
        )

        :ok
    end
  catch
    :exit, {:noproc, _} ->
      :ok

    :exit, {reason, _} when reason in [:normal, :shutdown] ->
      :ok

    :exit, {{:shutdown, _}, _} ->
      :ok

    :exit, reason ->
      Logger.warning(
        "ash_a2a drain #{inspect(name)}: signal handler restore exited: #{inspect(reason)}"
      )

      :ok
  end

  defp restore_signal_handler(_state), do: :ok

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, status_map(state), state}
  end

  def handle_call(:cordoned?, _from, state) do
    {:reply, {:ok, state.phase != :serving}, state}
  end

  def handle_call({:track, task_id, worker_pid, opts}, _from, %__MODULE__{phase: phase} = state) do
    if phase == :serving do
      case Map.get(state.tracked, task_id) do
        %{monitor_ref: prev_ref} -> Process.demonitor(prev_ref, [:flush])
        nil -> :ok
      end

      ref = Process.monitor(worker_pid)
      entry = %{monitor_ref: ref, pid: worker_pid, frame: Keyword.get(opts, :frame)}

      {:reply, :ok, %{state | tracked: Map.put(state.tracked, task_id, entry)}}
    else
      {:reply, {:error, :cordoned}, state}
    end
  end

  def handle_call({:update_frame, task_id, frame}, _from, %__MODULE__{tracked: tracked} = state) do
    case Map.fetch(tracked, task_id) do
      {:ok, entry} ->
        {:reply, :ok, %{state | tracked: Map.put(tracked, task_id, %{entry | frame: frame})}}

      :error ->
        {:reply, {:error, :untracked_frame}, state}
    end
  end

  def handle_call({:release, task_id}, _from, state) do
    {:reply, :ok, release_task(state, task_id, :released)}
  end

  def handle_call(:tracked, _from, state) do
    {:reply, {:ok, Map.keys(state.tracked)}, state}
  end

  def handle_call(:checkpointed, _from, state) do
    {:reply, {:ok, MapSet.to_list(state.checkpointed)}, state}
  end

  def handle_call({:drain, halt?}, _from, %__MODULE__{phase: :serving} = state) do
    cordoned_state = begin_drain(state, :explicit, halt?)

    {:reply, {:ok, cordoned_state.deadline}, cordoned_state}
  end

  # Already draining. A halt request (SIGTERM) must not be dropped: while the
  # drain is still in flight it upgrades `halt_after_drain`; once the manager
  # is `:exiting` the stop is already underway and it is too late to upgrade.
  def handle_call({:drain, true}, _from, %__MODULE__{phase: :exiting} = state) do
    {:reply, {:error, :too_late}, state}
  end

  def handle_call({:drain, true}, _from, %__MODULE__{halt_after_drain: false} = state) do
    {:reply, {:ok, :halt_upgraded}, %{state | halt_after_drain: true}}
  end

  def handle_call({:drain, _halt?}, _from, %__MODULE__{} = state) do
    {:reply, {:error, :already_draining}, state}
  end

  @impl true
  def handle_info(:sigterm, %__MODULE__{phase: :serving} = state) do
    # Message-level path. The OS-level SIGTERM arrives through
    # SignalHandler (below), which calls drain/2 with halt: true.
    {:noreply, begin_drain(state, :sigterm, false)}
  end

  def handle_info(:sigterm, %__MODULE__{} = state), do: {:noreply, state}

  def handle_info(:drain_tick, state) do
    now = System.monotonic_time(:millisecond)

    # finish_drain/2 already returns a valid handle_info result: either
    # {:stop, :shutdown, state} or (container mode) {:noreply, state}.
    cond do
      state.tracked == %{} or now >= state.deadline ->
        finish_drain(state, now)

      true ->
        Process.send_after(self(), :drain_tick, min(@tick_interval_ms, state.drain_timeout_ms))
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.tracked, fn {_id, entry} -> entry.monitor_ref == ref end) do
      {task_id, _entry} ->
        {:noreply, release_task(state, task_id, reason)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(:halt, %__MODULE__{} = state) do
    # Container mode: the tree is drained, so the runtime itself must exit.
    # The graceful stop will shut THIS process down, so the force-halt backstop
    # is not armed here: `finish_drain/2` armed it in a separate watcher
    # process that outlives the manager.
    state.stop_fun.(0)
    {:noreply, state}
  end

  def handle_info({:EXIT, pid, reason}, %__MODULE__{checkpoint_sup: pid} = state) do
    case reason do
      :normal -> {:noreply, state}
      :shutdown -> {:noreply, state}
      {:shutdown, _} -> {:noreply, state}
      other -> {:stop, {:checkpoint_sup_exit, other}, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %__MODULE__{name: name} = state) do
    :persistent_term.erase({__MODULE__, :cordoned, name})
    if name != self(), do: :persistent_term.erase({__MODULE__, :cordoned, self()})
    restore_signal_handler(state)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # -- Drain sequencing

  defp begin_drain(%__MODULE__{} = state, reason, halt?) do
    now = System.monotonic_time(:millisecond)
    set_cordoned_flags(state, true)

    Process.send_after(self(), :drain_tick, min(@tick_interval_ms, state.drain_timeout_ms))

    :telemetry.execute([:ash_a2a, :cluster, :drain, :cordon], %{count: 1}, %{
      drain_manager: state.name,
      reason: reason,
      tracked: map_size(state.tracked),
      drain_timeout_ms: state.drain_timeout_ms
    })

    if state.tracked == %{} do
      Logger.warning(
        "ash_a2a drain #{inspect(state.name)}: drain started with zero tracked workers; " <>
          "no in-flight frame will be checkpointed (no caller registered via track/3)"
      )

      :telemetry.execute([:ash_a2a, :cluster, :drain, :no_workers_tracked], %{count: 1}, %{
        drain_manager: state.name,
        reason: reason
      })
    end

    %{
      state
      | phase: :cordoned,
        cordon_at: now,
        deadline: now + state.drain_timeout_ms,
        halt_after_drain: state.halt_after_drain or halt?
    }
  end

  defp finish_drain(%__MODULE__{} = state, now) do
    # Arm the backstop BEFORE any store call: a wedged checkpoint must never
    # be able to prevent the node from exiting.
    watcher =
      if state.halt_after_drain do
        budget = if state.tracked == %{}, do: 0, else: state.checkpoint_timeout_ms
        arm_force_halt(state, budget)
      end

    outcomes = checkpoint_all(state)

    # Checkpointing is over: the wedged-store allowance is no longer needed, so
    # rearm the fuse to the post-drain grace PLUS the handover loop's worst
    # case (capped at the remaining `drain_timeout_ms` budget).
    checkpoint_elapsed = max(System.monotonic_time(:millisecond) - now, 0)
    remaining_drain_ms = max(state.drain_timeout_ms - checkpoint_elapsed, 0)

    if is_pid(watcher),
      do:
        send(
          watcher,
          {:rearm, force_halt_delay(state, handover_budget_ms(state, remaining_drain_ms))}
        )

    {checkpointed, state} =
      outcomes
      |> Enum.reduce({MapSet.new(), state}, fn {task_id, entry, outcome}, {acc, st} ->
        case checkpoint_task(st, task_id, entry, outcome) do
          :ok ->
            {MapSet.put(acc, task_id), %{st | tracked: Map.delete(st.tracked, task_id)}}

          :skip ->
            Process.demonitor(entry.monitor_ref, [:flush])
            {acc, %{st | tracked: Map.delete(st.tracked, task_id)}}
        end
      end)

    if is_pid(watcher),
      do: send(watcher, {:rearm, force_halt_delay(state, 0)})

    state = %{state | phase: :exiting, drained_at: now, checkpointed: checkpointed}

    :telemetry.execute([:ash_a2a, :cluster, :drain, :complete], %{count: 1}, %{
      drain_manager: state.name,
      checkpointed: MapSet.to_list(checkpointed),
      drain_timeout_ms: state.drain_timeout_ms,
      cordon_to_exit_ms: drained_duration(state)
    })

    if state.halt_after_drain do
      Process.send_after(self(), :halt, @halt_message_delay_ms)
      {:noreply, state}
    else
      {:stop, :shutdown, state}
    end
  end

  # Force-halt backstop. Armed from a spawned watcher, not from the manager's
  # own timer: the graceful stop shuts the manager down, which would silently
  # cancel a `send_after` to itself and leave the node up forever.
  defp arm_force_halt(%__MODULE__{halt_fun: halt_fun} = state, extra_ms) do
    parent = self()
    deadline = System.monotonic_time(:millisecond) + force_halt_delay(state, extra_ms)

    {watcher, _mref} =
      spawn_monitor(fn ->
        parent_ref = Process.monitor(parent)
        force_halt_wait(halt_fun, parent_ref, deadline)
      end)

    watcher
  end

  # Worst-case wall time of the sequential handover loop: per worker, the
  # `stop_worker/2` shutdown wait (capped at 500ms) plus its 1_000ms post-kill
  # wait, capped against the remaining `drain_timeout_ms` budget.
  defp handover_budget_ms(%__MODULE__{tracked: tracked, exit_grace_ms: grace}, remaining_drain_ms) do
    per_worker_ms = min(grace || @default_exit_grace_ms, 500) + 1_000
    min(map_size(tracked) * per_worker_ms, remaining_drain_ms)
  end

  defp force_halt_delay(%__MODULE__{exit_grace_ms: grace}, extra_ms),
    do: extra_ms + @halt_message_delay_ms + (grace || @default_exit_grace_ms)

  # `{:rearm, ms}` resets the fuse deadline (first to the capped handover
  # budget once checkpointing finishes, then to `force_halt_delay(state, 0)`
  # once the handover loop completes); graceful parent exits preserve the
  # monotonic deadline so `stop_fun` can finish, while unexpected parent
  # crashes disarm cleanly.
  defp force_halt_wait(halt_fun, parent_ref, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:rearm, new_delay} ->
        force_halt_wait(halt_fun, parent_ref, System.monotonic_time(:millisecond) + new_delay)

      {:DOWN, ^parent_ref, :process, _pid, reason} ->
        case reason do
          r when r in [:normal, :shutdown, :noproc] ->
            force_halt_wait(halt_fun, parent_ref, deadline)

          {:shutdown, _} ->
            force_halt_wait(halt_fun, parent_ref, deadline)

          _crash ->
            :ok
        end
    after
      remaining ->
        halt_fun.(0)
    end
  end

  # Lands every tracked frame concurrently, each in its own unlinked task under
  # one shared deadline. A call that overruns is killed and typed `:timeout`.
  defp checkpoint_all(%__MODULE__{task_store: nil} = state) do
    for {task_id, entry} <- state.tracked, do: {task_id, entry, :no_store}
  end

  defp checkpoint_all(%__MODULE__{} = state) do
    deadline = System.monotonic_time(:millisecond) + state.checkpoint_timeout_ms

    handles =
      for {task_id, entry} <- state.tracked do
        task =
          Task.Supervisor.async_nolink(state.checkpoint_sup, fn ->
            land_checkpoint(state, task_id, entry)
          end)

        {task_id, entry, task}
      end

    for {task_id, entry, task} <- handles do
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      outcome =
        case Task.yield(task, remaining) || Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          {:exit, _reason} -> :failed
          nil -> :timeout
        end

      {task_id, entry, outcome}
    end
  end

  defp checkpoint_task(%__MODULE__{} = state, task_id, entry, outcome) do
    if outcome == :no_store do
      # No durable store configured: the frame cannot be landed, so the
      # drain must not claim evacuation. The task is released untracked
      # (its fate is the tree's ordinary shutdown); a configured tree
      # always lands.
      Logger.warning(
        "ash_a2a drain #{inspect(state.name)}: no :task_store configured, " <>
          "task #{inspect(task_id)} in-flight frame is NOT checkpointed (lost on shutdown)"
      )

      :telemetry.execute([:ash_a2a, :cluster, :drain, :task_skipped], %{count: 1}, %{
        drain_manager: state.name,
        task_id: task_id,
        reason: :no_task_store
      })

      :skip
    else
      case outcome do
        {:landed, landed} ->
          if Checkpoint.checkpointed?(landed) do
            handed_over(state, task_id, entry)
          else
            # Nothing landed (e.g. the task already reached a terminal state):
            # the worker is not evicted and the drain does not claim it.
            skip_task(state, task_id, :not_checkpointed)
          end

        :failed ->
          skip_task(state, task_id, :checkpoint_failed)

        :timeout ->
          Logger.error(
            "ash_a2a drain #{inspect(state.name)}: checkpoint of task " <>
              "#{inspect(task_id)} exceeded #{state.checkpoint_timeout_ms}ms; worker left alive"
          )

          skip_task(state, task_id, :checkpoint_timeout)
      end
    end
  end

  # The try covers ONLY the store landing. Whatever happens after the frame is
  # durable can never be reported as "not handed over".
  defp land_checkpoint(%__MODULE__{} = state, task_id, entry) do
    case Checkpoint.land(state.task_store, task_id, entry.frame,
           source_node: node(),
           reason: :drain_deadline,
           drain_manager: state.name
         ) do
      %AshA2A.Protocol.Task{} = landed ->
        {:landed, landed}

      {:ok, landed} ->
        {:landed, landed}

      {:error, reason} ->
        Logger.error(
          "ash_a2a drain #{inspect(state.name)}: checkpoint of task " <>
            "#{inspect(task_id)} failed: #{inspect(reason)}"
        )

        :failed
    end
  rescue
    error ->
      # One failing store write must not abort the drain of every other
      # task: record it, leave the worker alive, and continue.
      Logger.error(
        "ash_a2a drain #{inspect(state.name)}: checkpoint of task " <>
          "#{inspect(task_id)} failed: " <> Exception.message(error)
      )

      :failed
  catch
    :exit, reason ->
      # A store call that exits (e.g. GenServer.call timeout/noproc) must
      # not crash finish_drain and lose every other task's checkpoint.
      Logger.error(
        "ash_a2a drain #{inspect(state.name)}: checkpoint of task " <>
          "#{inspect(task_id)} exited: #{inspect(reason)}"
      )

      :failed
  end

  # The frame is durably landed: stop the local worker and confirm its :DOWN
  # BEFORE emitting handover so a peer cannot concurrently execute the task
  # while this worker is still running. If worker exit cannot be confirmed,
  # handover is NOT emitted and the task is skipped.
  defp handed_over(%__MODULE__{} = state, task_id, entry) do
    case stop_worker(entry, state.exit_grace_ms) do
      :ok ->
        safe_emit(state, task_id)
        :ok

      {:error, reason} ->
        Logger.error(
          "ash_a2a drain #{inspect(state.name)}: worker exit unconfirmed for task " <>
            "#{inspect(task_id)} (#{inspect(reason)}); handover skipped"
        )

        skip_task(state, task_id, reason)
    end
  end

  # The guard covers ONLY the broadcast boundary (`Handover.emit/2`); option
  # construction and every other step stay unguarded logic. A failed emit is
  # logged (the checkpoint is durable, so peers can still rehydrate).
  defp safe_emit(%__MODULE__{} = state, task_id) do
    emit_opts = [source_node: node(), reason: :drain, checkpointed_at: DateTime.utc_now()]

    try do
      case Handover.emit(task_id, emit_opts) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "ash_a2a drain #{inspect(state.name)}: handover emit for task " <>
              "#{inspect(task_id)} returned error (checkpoint is durable): #{inspect(reason)}"
          )

          :ok
      end
    rescue
      error ->
        Logger.error(
          "ash_a2a drain #{inspect(state.name)}: handover emit for task " <>
            "#{inspect(task_id)} failed (checkpoint is durable): " <>
            Exception.format(:error, error, __STACKTRACE__)
        )

        :ok
    catch
      :exit, reason ->
        Logger.error(
          "ash_a2a drain #{inspect(state.name)}: handover emit for task " <>
            "#{inspect(task_id)} exited (checkpoint is durable): #{inspect(reason)}"
        )

        :ok
    end
  end

  defp set_cordoned_flags(%__MODULE__{name: name}, cordoned?) do
    :persistent_term.put({__MODULE__, :cordoned, name}, cordoned?)
    if name != self(), do: :persistent_term.put({__MODULE__, :cordoned, self()}, cordoned?)
    :ok
  end

  defp stop_worker(%{pid: pid, monitor_ref: mref}, grace_ms) do
    if pid == self() do
      Process.demonitor(mref, [:flush])
      {:error, :worker_exit_unconfirmed}
    else
      do_stop_worker(pid, mref, grace_ms)
    end
  end

  defp do_stop_worker(pid, mref, grace_ms) do
    if pid_alive?(pid) do
      shutdown_wait = min(grace_ms || @default_exit_grace_ms, 500)
      Process.exit(pid, :shutdown)
      await_worker_down(pid, mref, shutdown_wait)
    else
      receive do
        {:DOWN, ^mref, :process, ^pid, :noconnection} ->
          {:error, :worker_exit_unconfirmed}

        {:DOWN, ^mref, :process, ^pid, _reason} ->
          :ok
      after
        0 ->
          Process.demonitor(mref, [:flush])
          if node(pid) == node(), do: :ok, else: {:error, :worker_exit_unconfirmed}
      end
    end
  end

  defp await_worker_down(pid, mref, shutdown_wait) do
    receive do
      {:DOWN, ^mref, :process, ^pid, :noconnection} ->
        {:error, :worker_exit_unconfirmed}

      {:DOWN, ^mref, :process, ^pid, _reason} ->
        :ok
    after
      shutdown_wait ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^mref, :process, ^pid, :noconnection} ->
            {:error, :worker_exit_unconfirmed}

          {:DOWN, ^mref, :process, ^pid, _reason} ->
            :ok
        after
          1_000 ->
            Process.demonitor(mref, [:flush])
            {:error, :worker_exit_unconfirmed}
        end
    end
  end

  defp skip_task(%__MODULE__{} = state, task_id, reason) do
    :telemetry.execute([:ash_a2a, :cluster, :drain, :task_skipped], %{count: 1}, %{
      drain_manager: state.name,
      task_id: task_id,
      reason: reason
    })

    :skip
  end

  defp release_task(%__MODULE__{} = state, task_id, reason) do
    case Map.pop(state.tracked, task_id) do
      {nil, _tracked} ->
        state

      {entry, tracked} ->
        Process.demonitor(entry.monitor_ref, [:flush])
        put_finished(%{state | tracked: tracked}, task_id, reason)
    end
  end

  # `finished` is bounded: past `@max_finished` entries the oldest is evicted (FIFO).
  defp put_finished(%__MODULE__{} = state, task_id, reason) do
    {order, finished} =
      if Map.has_key?(state.finished, task_id),
        do: {state.finished_order, state.finished},
        else: {:queue.in(task_id, state.finished_order), state.finished}

    finished = Map.put(finished, task_id, reason)
    evict_finished(%{state | finished: finished, finished_order: order})
  end

  defp evict_finished(%__MODULE__{finished: finished} = state)
       when map_size(finished) > @max_finished do
    case :queue.out(state.finished_order) do
      {{:value, oldest}, rest} ->
        evict_finished(%{state | finished: Map.delete(finished, oldest), finished_order: rest})

      {:empty, _} ->
        state
    end
  end

  defp evict_finished(state), do: state

  defp drained_duration(%__MODULE__{cordon_at: cordon_at, drained_at: drained_at})
       when is_integer(cordon_at) and is_integer(drained_at),
       do: drained_at - cordon_at

  defp drained_duration(_), do: nil

  defp status_map(state) do
    %{
      phase: state.phase,
      cordoned?: state.phase != :serving,
      drain_timeout_ms: state.drain_timeout_ms,
      retry_after_s: state.retry_after_s,
      exit_grace_ms: state.exit_grace_ms,
      halt_after_drain: state.halt_after_drain,
      task_supervisor: state.task_supervisor,
      tracked: Map.keys(state.tracked),
      finished: Map.to_list(state.finished),
      checkpointed: MapSet.to_list(state.checkpointed),
      deadline: state.deadline,
      signal_handler: state.signal_handler
    }
  end
end

defmodule AshA2A.Cluster.DrainManager.SignalHandler do
  @moduledoc """
  The `:erl_signal_server` handler that gives a drained node its
  `SIGTERM`-initiated two-phase drain.

  Installed by `AshA2A.Cluster.DrainManager` in place of the kernel's
  default `:erl_signal_handler` (which on OTP 26+ answers SIGTERM with an
  immediate `init:stop()` -- no cordon, no drain). Every signal this
  handler does not own is delegated to the kernel handler's real logic, so
  `SIGQUIT`/`SIGUSR1`/`SIGINT` semantics are preserved.
  """

  @behaviour :gen_event

  @modes [:swapped, :added]

  # swap_handler/3 calls init({Args, OldHandlerTerminate}); add_handler/3
  # calls init(Args). `Args` is `{manager_name, mode}`; the state is
  # `%{names: [manager_name], mode: mode, fallback: fun}` -- `names` are the
  # managers that registered (the handler routes SIGTERM to all of them),
  # `mode` records how the handler got installed (so the last manager out
  # restores the kernel disposition correctly), and `fallback` is the kernel
  # handler's `handle_event/2` that every signal we cannot serve is delegated to.
  @impl :gen_event
  def init({{name, mode}, _swapped_out_handler_value}) when mode in @modes,
    do: {:ok, new_state(name, mode)}

  def init({name, mode}) when mode in @modes, do: {:ok, new_state(name, mode)}
  def init(name), do: {:ok, new_state(name, :added)}

  defp new_state(name, mode) do
    ensure_table()
    %{names: [name], mode: mode, fallback: &:erl_signal_handler.handle_event/2}
  end

  @doc """
  Operational observability read: `{:last_sigterm_at | :last_drain_error, value}`
  entries live in the named public ETS table `#{inspect(__MODULE__)}` owned by the
  signal-server process that hosts this handler (created in `init/1`).
  """
  @spec observed(:last_sigterm_at | :last_drain_error) :: term() | nil
  def observed(key) do
    case :ets.whereis(__MODULE__) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(__MODULE__, key) do
          [{^key, v}] -> v
          [] -> nil
        end
    end
  end

  # Runs inside the gen_event process (init/1), so that process owns the table.
  defp ensure_table do
    if :ets.whereis(__MODULE__) == :undefined do
      :ets.new(__MODULE__, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  end

  defp record(key, value) do
    if :ets.whereis(__MODULE__) != :undefined, do: :ets.insert(__MODULE__, {key, value})
    :ok
  end

  @impl :gen_event
  def handle_event(:sigterm, %{names: names, fallback: fallback} = state) do
    # Operational observability: when the last SIGTERM was really received
    # (read via observed(:last_sigterm_at)).
    record(:last_sigterm_at, System.system_time(:millisecond))

    # Never block the signal server: the drain call (a GenServer.call into a
    # possibly busy or dead manager) runs in a spawned process. Plain `spawn`
    # because the signal server is a kernel process with no supervisor of ours
    # to hang a task under; the dispatch is a one-shot with no state to own.
    spawn(fn -> dispatch_drain(names, fallback) end)

    {:ok, state}
  end

  @impl :gen_event
  def handle_event(other_signal, %{fallback: fallback} = state) do
    # Preserve the kernel handler's semantics for every signal we do not
    # own (real kernel logic, not a stub).
    fallback.(other_signal, {})
    {:ok, state}
  end

  # A drain accepted by at least one live manager owns the shutdown. If NO
  # manager accepts (crashed, never started, call exit), this handler must not
  # swallow the SIGTERM: delegate to the kernel handler so the node still stops.
  defp dispatch_drain(names, fallback) do
    accepted = Enum.count(names, &request_drain/1)

    if accepted == 0 do
      record(:last_drain_error, {:no_manager_accepted, names})
      fallback.(:sigterm, {})
    end

    :ok
  end

  defp request_drain(name) do
    case AshA2A.Cluster.DrainManager.drain(name, halt: true) do
      {:ok, _deadline} ->
        true

      {:error, :already_draining} ->
        true

      # Stop already underway: the manager owns the shutdown.
      {:error, :too_late} ->
        true

      other ->
        record(:last_drain_error, {:unexpected, other})
        false
    end
  rescue
    e ->
      record(:last_drain_error, {:rescue, Exception.message(e)})
      false
  catch
    :exit, reason ->
      record(:last_drain_error, {:exit, reason})
      false
  end

  @impl :gen_event
  def handle_info(_info, state), do: {:ok, state}

  @impl :gen_event
  def handle_call({:register, name}, %{names: names} = state) do
    {:ok, :ok, %{state | names: Enum.uniq([name | prune(names)])}}
  end

  def handle_call({:unregister, name}, %{names: names, mode: mode} = state) do
    remaining = prune(List.delete(names, name))

    case {remaining, mode} do
      {[], :swapped} ->
        # Last owner out: hand the signal back to the kernel handler,
        # atomically inside the signal server.
        {:swap_handler, :restored, :unregister, %{state | names: []}, :erl_signal_handler, []}

      {[], :added} ->
        {:remove_handler, :removed}

      _ ->
        {:ok, :remaining, %{state | names: remaining}}
    end
  end

  def handle_call(:snapshot, %{names: names, mode: mode} = state),
    do: {:ok, %{names: names, mode: mode}, state}

  def handle_call(_request, state), do: {:ok, :ok, state}

  # Managers killed without running terminate/2 must not keep the handler
  # installed (or hold routing) forever.
  defp prune(names), do: Enum.filter(names, &manager_alive?/1)

  defp manager_alive?(server), do: AshA2A.Cluster.DrainManager.server_alive?(server)

  @impl :gen_event
  def terminate(_reason, _name), do: :ok
end
