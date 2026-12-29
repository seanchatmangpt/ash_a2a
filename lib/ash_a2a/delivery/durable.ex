# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Delivery.Durable do
  @moduledoc """
  Pure-BEAM durable delivery: a supervised retry worker over an EKV (on-disk)
  or ETS job store. No RDBMS, no job-queue dependency.

  Queue insertion records delivery only. The `:deliver` function that
  eventually receives a job's payload must reconstruct an admitted command and
  call `AshA2A.CommandBus`; a job key is never promoted to an A2A TaskID or to
  an execution receipt.

  ## Wiring

      children = [
        AshA2A.TaskStore.Ekv.child_spec(name: MyApp.Outbox, data_dir: "/var/lib/my_app/outbox"),
        {AshA2A.Delivery.Durable,
         name: MyApp.Delivery,
         store: {AshA2A.TaskStore.Ekv, MyApp.Outbox},
         deliver: &MyApp.CommandWorker.perform/1,
         max_attempts: 5,
         backoff: [1_000, 5_000, 30_000]}
      ]

  `store:` is `{AshA2A.TaskStore.Ekv, ekv_name}` (durable across BEAM restarts)
  or `{:ets, table_name}` (volatile; the worker creates the named table). Any
  other shape stops the worker with `{:bad_store, store}`.

  ## Options

    * `:deliver` (required) - `fun/1` or `{m, f, extra_args}`.
    * `:max_attempts` (3), `:backoff` (list or `fun/1`; a raising `fun/1`
      falls back to the default list).
    * `:max_concurrency` (4) - deliveries run in supervised tasks, at most this
      many at once; `enqueue/3` is never blocked by a slow `:deliver`.
    * `:deliver_timeout` (30_000 ms) - a delivery exceeding it is killed and
      counted as `{:error, :deliver_timeout}`.
    * `:scan_interval_ms` (5_000) - periodic scan that adopts pending jobs
      written by other workers on the same store and reaps expired records.
    * `:done_ttl_ms` (7 days) - completed records older than this are reaped.
    * `:dead_ttl_ms` (`nil`: keep until `ack_dead/2`).
    * `:claim_retry_ms` (1_000), `:flush_retry_ms` (1_000).
    * `:lease_ms` (`deliver_timeout + 5_000`) - claim lease.

  ## Semantics

    * `enqueue/3` persists the job record to the store BEFORE acknowledging.
    * Dedup key is `(command_id, fingerprint)`: a pending or completed job
      for the same key is returned (`metadata.deduplicated?` is `true`)
      instead of a second job. A dead-lettered key may be re-enqueued.
    * `:deliver` receives the payload map (`payload/1` shape, string keys)
      and returns `:ok | {:ok, _}` (ack), `{:snooze, ms}` (reschedule without
      consuming an attempt), `{:discard, reason}` (dead-letter immediately,
      never retried; e.g. a stale authority), or `{:error, reason}`
      (attempt consumed, retried with backoff until `:max_attempts`, then
      dead-lettered). A raise or exit in `:deliver` counts as an error.
    * On start and on every scan, pending jobs not yet known to this worker are
      scheduled, so a killed and restarted worker resumes from persisted
      attempt counts.
    * `:notify` (pid) receives `{:durable, event, key, detail}` with event in
      `:attempted | :completed | :dead | :discarded | :write_failed`.
      `:completed`, `:dead`, `:discarded` are sent only after the terminal
      record is durably written.

  ## Claims (multi-worker safety)

  Before performing, a worker takes a lease record `claim/<job_id>` in the
  store with compare-and-swap (`if_vsn:` on EKV, `select_replace` on ETS),
  holding an owner token, its pid and a lease deadline. A job claimed by a live
  owner (unexpired lease, owner pid alive when local) is skipped and retried
  after `:claim_retry_ms`. Claims are released after settlement and expire with
  the lease.

  ## Terminal writes

  A completed job writes `done/<id>` and only then deletes `job/<id>`; a
  dead-letter writes `dead/<id>` and only then deletes the job. If the write
  fails the job is kept and the write is retried on a timer
  (`:flush_retry_ms`), without redelivering. Before every delivery the
  `done/<id>` record is checked, so a worker restarted after the done write
  never delivers again.

  ## At-least-once window

  Delivery is at-least-once. A crash after `:deliver` succeeded but before
  `done/<id>` is written, or a claim lease expiring while a delivery is still
  running on a worker that lost its lease, re-delivers the job. `:deliver`
  must be idempotent (`AshA2A.CommandBus` receipts make it so). A crash
  between the `done` write and the job delete is NOT a redelivery: the done
  check removes the leftover job.
  """

  use GenServer

  require Logger

  alias AshA2A.{Authority, Command, Delivery, Identity, SemanticSubject}

  @job_prefix "a2a_delivery/job/"
  @done_prefix "a2a_delivery/done/"
  @dead_prefix "a2a_delivery/dead/"
  @claim_prefix "a2a_delivery/claim/"
  @in_flight_codes [:in_flight, :actuation_in_flight]
  @default_backoff [1_000, 5_000, 30_000]
  @week_ms 7 * 24 * 3_600_000

  @type store :: {module(), atom()} | {:ets, atom()}

  # -- client API --

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    Keyword.fetch!(opts, :deliver)
    gen_opts = if name = Keyword.get(opts, :name), do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Dedup/identity key for a command: sha512 over `(command_id, fingerprint)`."
  @spec job_key(Command.t()) :: String.t()
  def job_key(%Command{} = command) do
    :crypto.hash(:sha512, Identity.external(command.command_id) <> "\0" <> command.fingerprint)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Persists a job for `command` and schedules its first attempt. The job is in
  the store before this returns.
  """
  @spec enqueue(GenServer.server(), Command.t(), keyword()) ::
          {:ok, Delivery.t()} | {:error, term()}
  def enqueue(server, %Command{} = command, opts \\ []) do
    GenServer.call(server, {:enqueue, command, opts})
  end

  @doc """
  Persists an arbitrary payload map under a caller-chosen dedup `key` (for
  non-command deliveries, e.g. a webhook keyed by `(task_id, config_id)`).
  Same persist-before-ack and dedup semantics as `enqueue/3`; returns
  `{:ok, deduplicated?}`.
  """
  @spec enqueue_raw(GenServer.server(), String.t(), map()) :: {:ok, boolean()} | {:error, term()}
  def enqueue_raw(server, key, payload) when is_binary(key) and is_map(payload),
    do: GenServer.call(server, {:enqueue_raw, key, payload})

  @doc "Fetches a job record by key: `{:ok, record}` for pending/completed/dead, else `:error`."
  @spec fetch(GenServer.server(), String.t()) :: {:ok, map()} | :error
  def fetch(server, key), do: GenServer.call(server, {:fetch, key})

  @doc "All dead-lettered job records, or `{:error, reason}` if the store scan fails."
  @spec dead_letters(GenServer.server()) :: [map()] | {:error, term()}
  def dead_letters(server), do: GenServer.call(server, :dead_letters)

  @doc "Acknowledges (removes) a dead-lettered record. `:error` if there is none."
  @spec ack_dead(GenServer.server(), String.t()) :: :ok | :error
  def ack_dead(server, key) when is_binary(key), do: GenServer.call(server, {:ack_dead, key})

  @doc "Pending job keys, or `{:error, reason}` if the store scan fails."
  @spec pending(GenServer.server()) :: [String.t()] | {:error, term()}
  def pending(server), do: GenServer.call(server, :pending)

  @spec payload(Command.t()) :: map()
  def payload(%Command{} = command) do
    %{
      "command_id" => Identity.external(command.command_id),
      "agent_id" => Identity.external(command.agent_id),
      "principal_id" => Identity.external(command.principal_id),
      "task_id" => external_or_nil(command.task_id),
      "capability_id" => command.capability_id,
      "fingerprint" => command.fingerprint,
      "input" => command.input,
      "authority_token_id" => authority_token(command.authority),
      "authority_issued_at" => authority_issued_at(command.authority),
      "authority_expires_at" => authority_expires_at(command.authority),
      "authority_constraints" => authority_constraints(command.authority),
      "metadata" => command.metadata
    }
    |> Map.merge(semantic_subject_fields(command.semantic_subject))
  end

  @doc """
  Maps an `AshA2A.CommandBus.run/4` result to a `:deliver` return value. A
  claim still held elsewhere snoozes (default 30_000 ms) without burning an
  attempt.
  """
  @spec perform_result(term(), pos_integer()) ::
          :ok | {:snooze, pos_integer()} | {:error, term()}
  def perform_result(result, snooze_ms \\ 30_000)
      when is_integer(snooze_ms) and snooze_ms > 0 do
    case result do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, %{code: code}} when code in @in_flight_codes -> {:snooze, snooze_ms}
      {:error, code} when code in @in_flight_codes -> {:snooze, snooze_ms}
      {:error, _} = error -> error
      other -> {:error, {:unexpected_command_bus_result, other}}
    end
  end

  # -- server --

  @impl GenServer
  def init(opts) do
    case resolve_store(opts) do
      {:ok, store} ->
        {:ok, sup} = Task.Supervisor.start_link()
        deliver_timeout = Keyword.get(opts, :deliver_timeout, 30_000)

        state = %{
          store: store,
          sup: sup,
          deliver: Keyword.fetch!(opts, :deliver),
          max_attempts: Keyword.get(opts, :max_attempts, 3),
          backoff: Keyword.get(opts, :backoff, @default_backoff),
          notify: Keyword.get(opts, :notify),
          max_concurrency: Keyword.get(opts, :max_concurrency, 4),
          deliver_timeout: deliver_timeout,
          lease_ms: Keyword.get(opts, :lease_ms, deliver_timeout + 5_000),
          scan_interval_ms: Keyword.get(opts, :scan_interval_ms, 5_000),
          done_ttl_ms: Keyword.get(opts, :done_ttl_ms, @week_ms),
          dead_ttl_ms: Keyword.get(opts, :dead_ttl_ms),
          claim_retry_ms: Keyword.get(opts, :claim_retry_ms, 1_000),
          flush_retry_ms: Keyword.get(opts, :flush_retry_ms, 1_000),
          owner: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
          running: %{},
          queue: :queue.new(),
          known: MapSet.new(),
          pending_writes: %{},
          attempts: %{}
        }

        {:ok, state, {:continue, :recover}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp resolve_store(opts) do
    case Keyword.get(opts, :store) do
      {:ets, table} = s when is_atom(table) ->
        if :ets.whereis(table) == :undefined do
          :ets.new(table, [:named_table, :public, :set])
        end

        {:ok, s}

      {AshA2A.TaskStore.Ekv, ref} = s when is_atom(ref) ->
        {:ok, s}

      nil ->
        # Fail closed: never silently downgrade a missing or nil store to volatile ETS.
        {:error, {:bad_store, nil}}

      other ->
        {:error, {:bad_store, other}}
    end
  end

  @impl GenServer
  def handle_continue(:recover, state), do: {:noreply, scan_tick(state)}

  @impl GenServer
  def handle_call({:enqueue, %Command{} = command, _opts}, _from, state) do
    key = job_key(command)

    case insert(state, key, payload(command)) do
      {:ok, deduplicated?, state} ->
        {:reply, {:ok, delivery(command, key, deduplicated?)}, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:enqueue_raw, key, payload}, _from, state) do
    case insert(state, key, payload) do
      {:ok, deduplicated?, state} -> {:reply, {:ok, deduplicated?}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:fetch, key}, _from, state) do
    found =
      Enum.find_value([@job_prefix, @done_prefix, @dead_prefix], :error, fn prefix ->
        case get(state.store, prefix <> key) do
          {:ok, nil} -> nil
          {:ok, record} -> {:ok, record}
          {:error, _} -> nil
        end
      end)

    {:reply, found, state}
  end

  def handle_call(:dead_letters, _from, state) do
    reply =
      case scan(state.store, @dead_prefix) do
        {:ok, entries} ->
          Enum.map(entries, &elem(&1, 1))

        {:error, reason} = error ->
          Logger.warning("durable delivery: dead_letters scan failed: #{bounded_inspect(reason)}")
          error
      end

    {:reply, reply, state}
  end

  def handle_call({:ack_dead, key}, _from, state) do
    reply =
      case get(state.store, @dead_prefix <> key) do
        {:ok, nil} ->
          :error

        {:ok, _} ->
          case delete(state.store, @dead_prefix <> key) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "durable delivery: ack_dead delete failed for #{key}: #{bounded_inspect(reason)}"
              )

              :error
          end

        {:error, _} ->
          :error
      end

    {:reply, reply, state}
  end

  def handle_call(:pending, _from, state) do
    reply =
      case scan(state.store, @job_prefix) do
        {:ok, entries} ->
          Enum.map(entries, &elem(&1, 0))

        {:error, reason} = error ->
          Logger.warning("durable delivery: pending scan failed: #{bounded_inspect(reason)}")
          error
      end

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info({:perform, key}, state) do
    state =
      if map_size(state.running) >= state.max_concurrency do
        %{state | queue: :queue.in(key, state.queue)}
      else
        start_job(state, key)
      end

    {:noreply, state}
  end

  def handle_info({:flush_write, key}, state), do: {:noreply, flush_write(state, key)}

  def handle_info(:scan, state), do: {:noreply, scan_tick(state)}

  def handle_info({:deliver_timeout, ref}, state) do
    case Map.pop(state.running, ref) do
      {nil, _} ->
        {:noreply, state}

      {entry, running} ->
        Process.demonitor(ref, [:flush])
        _ = Task.Supervisor.terminate_child(state.sup, entry.pid)
        {:noreply, settle(%{state | running: running}, entry, {:error, :deliver_timeout})}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.running, ref) do
      {nil, _} ->
        {:noreply, state}

      {entry, running} ->
        Process.cancel_timer(entry.timer)
        {:noreply, settle(%{state | running: running}, entry, {:error, {:exit, reason}})}
    end
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.pop(state.running, ref) do
      {nil, _} ->
        {:noreply, state}

      {entry, running} ->
        Process.demonitor(ref, [:flush])
        Process.cancel_timer(entry.timer)
        {:noreply, settle(%{state | running: running}, entry, result)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Persist-before-ack insert shared by command and raw enqueue.
  defp insert(state, key, payload) do
    with {:ok, job} <- get(state.store, @job_prefix <> key),
         {:ok, done} <- get(state.store, @done_prefix <> key) do
      case {job, done} do
        {nil, nil} ->
          record = %{
            key: key,
            payload: payload,
            attempts: 0,
            status: :pending,
            enqueued_at: DateTime.utc_now()
          }

          case put(state.store, @job_prefix <> key, record) do
            :ok ->
              case delete(state.store, @dead_prefix <> key) do
                :ok ->
                  {:ok, false, schedule(state, key, 0)}

                {:error, reason} = error ->
                  _ = delete(state.store, @job_prefix <> key)

                  Logger.warning(
                    "durable delivery: stale dead delete failed for #{key}: #{bounded_inspect(reason)}"
                  )

                  error
              end

            {:error, _} = error ->
              error
          end

        _existing ->
          {:ok, true, state}
      end
    end
  end

  # -- scan / reap --

  defp scan_tick(state) do
    state =
      case scan(state.store, @job_prefix) do
        {:ok, entries} ->
          Enum.reduce(entries, state, fn {key, _record}, acc ->
            if MapSet.member?(acc.known, key), do: acc, else: schedule(acc, key, 0)
          end)

        {:error, reason} ->
          Logger.warning("durable delivery: scan failed: #{bounded_inspect(reason)}")
          state
      end

    now = System.system_time(:millisecond)
    reap(state.store, @done_prefix, state.done_ttl_ms, now)
    reap(state.store, @dead_prefix, state.dead_ttl_ms, now)

    # SLEEP-CLASS: SCHEDULING
    Process.send_after(self(), :scan, state.scan_interval_ms)
    state
  end

  defp reap(_store, _prefix, nil, _now), do: :ok

  defp reap(store, prefix, ttl, now) do
    case scan(store, prefix) do
      {:ok, entries} ->
        for {key, %{finished_at_ms: at}} <- entries, now - at >= ttl do
          case delete(store, prefix <> key) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "durable delivery: reap delete failed for #{prefix}#{key}: #{bounded_inspect(reason)}"
              )
          end
        end

        :ok

      {:error, reason} ->
        Logger.warning(
          "durable delivery: reap scan failed for #{prefix}: #{bounded_inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # -- perform --

  defp drain(state) do
    if map_size(state.running) < state.max_concurrency do
      case :queue.out(state.queue) do
        {{:value, key}, queue} -> drain(start_job(%{state | queue: queue}, key))
        {:empty, _} -> state
      end
    else
      state
    end
  end

  defp start_job(state, key) do
    cond do
      Map.has_key?(state.pending_writes, key) ->
        state

      Enum.any?(state.running, fn {_ref, e} -> e.key == key end) ->
        state

      true ->
        with {:ok, record} when not is_nil(record) <- get(state.store, @job_prefix <> key),
             {:ok, done} <- get(state.store, @done_prefix <> key),
             {:ok, dead} <- get(state.store, @dead_prefix <> key) do
          if done == nil and dead == nil,
            do: claim_and_spawn(state, key, record),
            else: finish_leftover(state, key)
        else
          {:ok, nil} -> forget(state, key)
          {:error, _} -> schedule(state, key, state.claim_retry_ms)
        end
    end
  end

  # A done record exists: the job was delivered; remove the leftover instead of redelivering.
  defp finish_leftover(state, key) do
    case delete(state.store, @job_prefix <> key) do
      :ok ->
        handle_release_claim(release_claim(state, key))
        forget(state, key)

      {:error, reason} ->
        Logger.warning(
          "durable delivery: failed to delete leftover job #{key}: #{bounded_inspect(reason)}"
        )

        handle_release_claim(release_claim(state, key))
        schedule(state, key, state.claim_retry_ms)
    end
  end

  defp claim_and_spawn(state, key, record) do
    case claim(state, key) do
      :ok ->
        # In-memory count survives a failed store write of the attempt counter.
        attempt = max(record.attempts, Map.get(state.attempts, key, 0)) + 1
        deliver = state.deliver
        payload = record.payload
        task = Task.Supervisor.async_nolink(state.sup, fn -> run_deliver(deliver, payload) end)

        # SLEEP-CLASS: SCHEDULING
        timer = Process.send_after(self(), {:deliver_timeout, task.ref}, state.deliver_timeout)
        entry = %{key: key, record: record, pid: task.pid, timer: timer, attempt: attempt}
        %{state | running: Map.put(state.running, task.ref, entry)}

      _held_or_error ->
        schedule(state, key, state.claim_retry_ms)
    end
  end

  defp settle(state, %{key: key, record: record, attempt: attempt}, result) do
    state =
      case result do
        ok when ok == :ok or (is_tuple(ok) and elem(ok, 0) == :ok) ->
          notify(state, :attempted, key, attempt)
          terminal(state, key, :done, %{record | status: :completed}, {:completed, attempt})

        {:snooze, ms} when is_integer(ms) and ms > 0 ->
          notify(state, :attempted, key, attempt)
          handle_release_claim(release_claim(state, key))
          schedule(state, key, ms)

        {:discard, reason} ->
          notify(state, :attempted, key, attempt)
          dead = dead_record(record, record.attempts, {:discarded, reason})
          terminal(state, key, :dead, dead, {:discarded, reason})

        {:error, reason} ->
          retry_or_dead(state, %{record | attempts: attempt}, reason)

        other ->
          retry_or_dead(state, %{record | attempts: attempt}, {:unexpected_result, other})
      end

    drain(state)
  end

  defp retry_or_dead(state, %{attempts: attempts} = record, reason)
       when attempts >= state.max_attempts do
    notify(state, :attempted, record.key, attempts)
    terminal(state, record.key, :dead, dead_record(record, attempts, reason), {:dead, reason})
  end

  defp retry_or_dead(state, record, reason) do
    state = %{state | attempts: Map.put(state.attempts, record.key, record.attempts)}

    case put(state.store, @job_prefix <> record.key, Map.put(record, :last_error, reason)) do
      :ok ->
        # `:attempted` is observable only once the attempt count is persisted.
        notify(state, :attempted, record.key, record.attempts)
        handle_release_claim(release_claim(state, record.key))

      {:error, e} ->
        Logger.warning(
          "durable delivery: attempt count not persisted, holding claim: #{bounded_inspect(e)}"
        )

        notify(state, :write_failed, record.key, e)
    end

    schedule(state, record.key, backoff_ms(state.backoff, record.attempts))
  end

  defp dead_record(record, attempts, reason) do
    %{record | attempts: attempts, status: :dead} |> Map.put(:reason, reason)
  end

  # Writes the terminal record, then deletes the job. A failed write keeps the
  # job and retries the write on a timer; delivery is never repeated for it.
  defp terminal(state, key, kind, record, event) do
    record = Map.put(record, :finished_at_ms, System.system_time(:millisecond))
    flush_write(put_in(state.pending_writes[key], %{kind: kind, record: record, event: event}), key)
  end

  defp flush_write(state, key) do
    case Map.fetch(state.pending_writes, key) do
      :error ->
        state

      {:ok, %{kind: kind, record: record, event: {event, detail}}} ->
        prefix = if kind == :done, do: @done_prefix, else: @dead_prefix

        case claim(state, key) do
          :ok ->
            case put(state.store, prefix <> key, record) do
              :ok ->
                case delete(state.store, @job_prefix <> key) do
                  :ok ->
                    handle_release_claim(release_claim(state, key))
                    notify(state, event, key, detail)
                    state |> forget(key) |> Map.update!(:pending_writes, &Map.delete(&1, key))

                  {:error, reason} ->
                    Logger.warning(
                      "durable delivery: #{kind} job delete failed, retrying: #{bounded_inspect(reason)}"
                    )

                    retry_flush_write(state, kind, key, reason)
                end

              {:error, reason} ->
                retry_flush_write(state, kind, key, reason)
            end

          :held ->
            retry_flush_write(state, kind, key, :claim_held)

          {:error, reason} ->
            retry_flush_write(state, kind, key, reason)
        end
    end
  end

  defp retry_flush_write(state, kind, key, reason) do
    Logger.warning("durable delivery: #{kind} write failed, retrying: #{bounded_inspect(reason)}")
    notify(state, :write_failed, key, reason)

    # SLEEP-CLASS: SCHEDULING
    Process.send_after(self(), {:flush_write, key}, state.flush_retry_ms)
    state
  end

  defp run_deliver(deliver, payload) do
    try do
      case deliver do
        fun when is_function(fun, 1) -> fun.(payload)
        {m, f, a} -> apply(m, f, [payload | a])
      end
    rescue
      exception -> {:error, {:raised, exception}}
    catch
      kind, reason -> {:error, {kind, reason}}
    end
  end

  defp backoff_ms(backoff, attempt) do
    safe_backoff(backoff, attempt)
  rescue
    _ -> safe_backoff(@default_backoff, attempt)
  catch
    _, _ -> safe_backoff(@default_backoff, attempt)
  end

  defp safe_backoff(fun, attempt) when is_function(fun, 1) do
    case fun.(attempt) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> safe_backoff(@default_backoff, attempt)
    end
  end

  defp safe_backoff([], _attempt), do: 0

  defp safe_backoff(list, attempt)
       when is_list(list) and is_integer(attempt) and attempt >= 1 do
    index = max(attempt - 1, 0)
    Enum.at(list, index) || List.last(list)
  end

  defp safe_backoff([first | _], _attempt), do: first

  defp schedule(state, key, ms) do
    # SLEEP-CLASS: SCHEDULING
    Process.send_after(self(), {:perform, key}, ms)
    %{state | known: MapSet.put(state.known, key)}
  end

  defp forget(state, key),
    do: %{state | known: MapSet.delete(state.known, key), attempts: Map.delete(state.attempts, key)}

  defp notify(%{notify: pid}, event, key, detail) when is_pid(pid),
    do: send(pid, {:durable, event, key, detail})

  defp notify(_state, _event, _key, _detail), do: :ok

  defp delivery(command, key, deduplicated?) do
    Delivery.new(:durable, command,
      provider_ref: key,
      status: :scheduled,
      metadata: %{deduplicated?: deduplicated?}
    )
  end

  # -- claims --

  defp claim(state, key) do
    now = System.system_time(:millisecond)
    rec = %{owner: state.owner, pid: self(), expires_at_ms: now + state.lease_ms}
    guard(fn -> do_claim(state.store, @claim_prefix <> key, rec, now) end)
  end

  defp claimable?(%{owner: o, pid: pid, expires_at_ms: e}, owner, now),
    do: o == owner or e <= now or dead_local?(pid)

  defp claimable?(_other, _owner, _now), do: false

  defp dead_local?(pid) when is_pid(pid) and node(pid) == node(), do: not Process.alive?(pid)
  defp dead_local?(_), do: false

  defp do_claim({:ets, t}, ckey, rec, now) do
    case :ets.lookup(t, ckey) do
      [] ->
        if :ets.insert_new(t, {ckey, rec}), do: :ok, else: :held

      [{_, old}] ->
        if claimable?(old, rec.owner, now) do
          spec = [
            {{ckey, :"$1"}, [{:"=:=", :"$1", {:const, old}}], [{:const, {ckey, rec}}]}
          ]

          if :ets.select_replace(t, spec) == 1, do: :ok, else: :held
        else
          :held
        end
    end
  end

  defp do_claim({AshA2A.TaskStore.Ekv, name}, ckey, rec, now) do
    case EKV.lookup(name, ckey) do
      nil ->
        cas_put(name, ckey, rec, nil)

      {old, vsn} ->
        if claimable?(old, rec.owner, now), do: cas_put(name, ckey, rec, vsn), else: :held
    end
  end

  defp cas_put(name, key, rec, vsn) do
    case EKV.put(name, key, rec, if_vsn: vsn) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, :conflict} -> :held
      other -> {:error, other}
    end
  end

  defp release_claim(state, key) do
    result =
      guard(fn ->
        ckey = @claim_prefix <> key

        case state.store do
          {:ets, t} ->
            case :ets.lookup(t, ckey) do
              [{_, %{owner: owner} = old}] when owner == state.owner ->
                :ets.select_delete(t, [
                  {{ckey, :"$1"}, [{:"=:=", :"$1", {:const, old}}], [true]}
                ])

                :ok

              _ ->
                :ok
            end

          {AshA2A.TaskStore.Ekv, name} ->
            case EKV.lookup(name, ckey) do
              {%{owner: owner}, vsn} when owner == state.owner ->
                case EKV.delete(name, ckey, if_vsn: vsn) do
                  :ok -> :ok
                  {:ok, _} -> :ok
                  {:error, :conflict} -> :ok
                  {:error, _} = error -> error
                  other -> {:error, {:claim_release_failed, other}}
                end

              _ ->
                :ok
            end
        end
      end)

    case result do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.warning(
          "durable delivery: release_claim failed for #{key}: #{bounded_inspect(reason)}"
        )

        error
    end
  end

  defp handle_release_claim(:ok), do: :ok
  defp handle_release_claim({:error, _reason}), do: :ok

  # -- store (every call is guarded: a down store is an error value, not a crash) --

  defp guard(fun) do
    fun.()
  rescue
    exception -> {:error, {:store_unavailable, exception}}
  catch
    kind, reason -> {:error, {:store_unavailable, {kind, reason}}}
  end

  defp get(store, key) do
    guard(fn -> {:ok, raw_get(store, key)} end)
  end

  defp raw_get({:ets, table}, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  defp raw_get({AshA2A.TaskStore.Ekv, name}, key), do: EKV.get(name, key)

  defp put(store, key, value) do
    guard(fn -> raw_put(store, key, value) end)
  end

  defp raw_put({:ets, table}, key, value) do
    :ets.insert(table, {key, value})
    :ok
  end

  defp raw_put({AshA2A.TaskStore.Ekv, name}, key, value) do
    case EKV.put(name, key, value) do
      :ok -> :ok
      {:ok, _vsn} -> :ok
      other -> {:error, {:store_write_failed, other}}
    end
  end

  defp delete(store, key) do
    case guard(fn -> raw_delete(store, key) end) do
      :ok -> :ok
      {:error, _} = error -> error
    end
  end

  defp raw_delete({:ets, table}, key) do
    :ets.delete(table, key)
    :ok
  end

  defp raw_delete({AshA2A.TaskStore.Ekv, name}, key) do
    case EKV.delete(name, key) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, _} = error -> error
      other -> {:error, {:store_delete_failed, other}}
    end
  end

  defp scan(store, prefix) do
    guard(fn -> {:ok, raw_scan(store, prefix)} end)
  end

  defp raw_scan({:ets, table}, prefix) do
    for {key, value} <- :ets.tab2list(table), String.starts_with?(key, prefix) do
      {String.replace_prefix(key, prefix, ""), value}
    end
  end

  defp raw_scan({AshA2A.TaskStore.Ekv, name}, prefix) do
    for {key, value, _vsn} <- EKV.scan(name, prefix) do
      {String.replace_prefix(key, prefix, ""), value}
    end
  end

  # -- payload helpers --

  defp external_or_nil(nil), do: nil
  defp external_or_nil(%Identity{} = identity), do: Identity.external(identity)

  defp authority_token(%Authority{token_id: token_id}), do: Identity.external(token_id)
  defp authority_token(_), do: nil

  defp authority_issued_at(%Authority{issued_at: %DateTime{} = issued_at}),
    do: DateTime.to_iso8601(issued_at)

  defp authority_issued_at(_), do: nil

  defp authority_expires_at(%Authority{expires_at: %DateTime{} = expires_at}),
    do: DateTime.to_iso8601(expires_at)

  defp authority_expires_at(_), do: nil

  defp authority_constraints(%Authority{constraints: constraints})
       when is_map(constraints) and not is_struct(constraints),
       do: constraints

  defp authority_constraints(_), do: nil

  defp semantic_subject_fields(nil), do: %{}

  defp semantic_subject_fields(%SemanticSubject{} = subject) do
    %{
      "semantic_subject_graph_digest" => subject.graph_digest,
      "semantic_subject_projection_digest" => subject.projection_digest,
      "semantic_subject_manufacturer_digest" => subject.manufacturer_digest,
      "semantic_subject_ephemeral" => subject.ephemeral?
    }
  end

  defp bounded_inspect(term) do
    term
    |> inspect(limit: 16, printable_limit: 256, pretty: false)
    |> String.slice(0, 256)
  end
end
