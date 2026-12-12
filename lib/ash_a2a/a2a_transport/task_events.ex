# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.A2ATransport.TaskEvents do
  @moduledoc """
  Per-task, sequence-numbered A2A event log with multi-subscriber fan-out.

  `publish/4` is serialized through this process: it assigns the next
  monotonic `seq` for the task, appends `{seq, kind, payload, final?}` to an
  `:ordered_set` ETS log, then sends

      {:a2a_task_event, task_id, seq, kind, payload, final?}

  to every process registered under `task_id` in the transport's duplicate-key
  `Registry`. `subscribe/2` registers the caller *before* reading the backlog,
  so an event is either in the returned backlog or delivered as a message
  (possibly both -- callers drop `seq <= last_seq`). No event can fall between
  the two.

  Status-bearing events (`kind` `"task"` or `"status-update"`) are also handed
  to `AshA2A.A2ATransport.PushDelivery` for every push config of the task.
  `"artifact-update"` events are intentionally NOT pushed: the pinned v1.0
  proto (`priv/a2a_v1_spec_corpus/a2a.proto`) defines push configs as
  "push notifications for task updates" and the delivered payload is the task
  / status snapshot, and receivers fetch artifacts with `tasks/get`.

  A terminal task's push configs are deleted together with its swept event
  log (`retention_ms` after its final event), so configs do not accumulate
  for tasks that can never transition again.

  Memory is bounded: a finalized task's log is swept `retention_ms` after its
  final event, and each task keeps at most `max_events` events (oldest
  dropped). At most `max_tracked_tasks` (default 10_000) tasks are tracked; past
  that the least-recently-updated task's log and bookkeeping are evicted.
  """

  use GenServer

  alias AshA2A.A2ATransport
  alias AshA2A.A2ATransport.{EventLog, PushConfigStore, PushDelivery, PushQueue}

  @type kind :: String.t()
  @type event :: {non_neg_integer(), kind(), map(), boolean()}

  @doc false
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc """
  Appends an event to `task_id`'s log and fans it out. Returns its seq.

  Generation-bearing kinds (`"status-update"`, `"artifact-update"`,
  `"message-update"`) carry the task's `generation` after the mutation:
  `opts[:generation]`, else the generation already in the payload, else the
  next value after the task's last logged generation. A supplied generation
  that is not strictly greater than the last one logged for the task (a
  duplicate) is replaced by `last + 1`, so no two events of one task ever
  share a generation. The resolved value is written into the logged payload.
  `"task"` snapshots never consume a generation; they only raise the floor.

  A task mutation is one event (A2A v1.1 3.2.7). When the same mutation can be
  reported by two publishers (the stream pump and a subscriber riding the
  agent's own fan-out), each passes `once: true` with `generation:`: an event
  whose generation is not greater than the last event logged for the task is
  then dropped, and the current seq is returned; a newer one is logged at
  exactly that generation. `push: false` logs the event without a webhook
  delivery.
  """
  @spec publish(atom(), String.t(), kind(), map(), boolean(), keyword()) ::
          non_neg_integer() | {:error, :unavailable}
  def publish(transport, task_id, kind, payload, final? \\ false, opts \\ []) do
    case call(transport, {:publish, task_id, kind, payload, final?, opts}) do
      {:error, :unavailable} = err ->
        require Logger

        Logger.error(
          "ash_a2a task events: publish #{inspect(kind)} (final: #{inspect(final?)}) " <>
            "dropped for task #{inspect(task_id)}: events server unavailable " <>
            "(#{inspect(err)})"
        )

        err

      seq ->
        seq
    end
  end

  @default_call_ms 15_000

  # Bounded call to the events server: a busy or dead server yields the typed
  # `{:error, :unavailable}` instead of exiting the caller.
  defp call(transport, msg) do
    timeout = Application.get_env(:ash_a2a, :task_events_call_ms, @default_call_ms)
    GenServer.call(A2ATransport.events_name(transport), msg, timeout)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Registers the caller for `task_id` and returns the logged backlog, ordered
  by seq. `opts[:version]` is the subscriber's negotiated A2A version
  (default `"1.0"`): `"message-update"` events are only delivered (live and in
  the returned backlog) to subscribers at `>= 1.1`.
  """
  @spec subscribe(atom(), String.t(), keyword()) :: [event()]
  def subscribe(transport, task_id, opts \\ []) do
    version = Keyword.get(opts, :version) || "1.0"
    # The registry value carries a monotonic per-subscription ref so the slow
    # set can never mistake a fresh subscription for an evicted one.
    sub_ref = :erlang.unique_integer([:monotonic, :positive])

    {:ok, _} =
      Registry.register(A2ATransport.registry_name(transport), task_id, {version, sub_ref})

    # The events server monitors the subscriber: its death unpins the task's log.
    GenServer.cast(A2ATransport.events_name(transport), {:monitor, self(), task_id})
    transport |> backlog(task_id) |> visible(version)
  end

  @doc "Unregisters the caller for `task_id` and drains queued events."
  @spec unsubscribe(atom(), String.t()) :: :ok
  def unsubscribe(transport, task_id) do
    registry = A2ATransport.registry_name(transport)
    me = self()

    sub_refs =
      for {pid, {_version, ref}} <- Registry.lookup(registry, task_id), pid == me, do: ref

    Registry.unregister(registry, task_id)
    # A leaving subscriber can make a task evictable again: end the scan backoff.
    GenServer.cast(A2ATransport.events_name(transport), {:unmonitor, me, task_id, sub_refs})
    GenServer.cast(A2ATransport.events_name(transport), :reset_scan_skip)
    drain(task_id)
  end

  @gated_kinds ["message-update", "error"]
  @generation_keys ["statusUpdate", "artifactUpdate", "messageUpdate"]

  @doc "Whether an event of `kind` is deliverable to a subscriber at `version`."
  @spec deliverable?(kind(), String.t() | nil) :: boolean()
  def deliverable?(kind, version) when kind in @gated_kinds,
    do: AshA2A.Protocol.Version.at_least?(version, "1.1")

  def deliverable?(_kind, _version), do: true

  @doc "Drops the events a subscriber at `version` must not see."
  @spec visible([event()], String.t() | nil) :: [event()]
  def visible(events, version),
    do: Enum.filter(events, fn {_, kind, _, _} -> deliverable?(kind, version) end)

  @doc "The `generation` carried by a logged `StreamResponse` payload, or `nil`."
  @spec generation_of(term()) :: pos_integer() | nil
  def generation_of(%{} = payload) do
    inner =
      Enum.find_value(@generation_keys ++ ["task"], fn key ->
        case payload[key] do
          %{} = m -> m
          _ -> nil
        end
      end)

    case inner && inner["generation"] do
      g when is_integer(g) and g > 0 ->
        g

      g when is_binary(g) ->
        case Integer.parse(g) do
          {n, ""} when n > 0 -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def generation_of(_), do: nil

  @doc """
  Computes the `lastSeenGeneration` resume plan from a task's raw (unfiltered)
  log.

  Returns `{:ok, replay, cursor_seq}` (events with `generation > last_gen`,
  in seq order, and the seq cursor below which live duplicates are dropped) or
  `:unavailable` when the log no longer retains what followed `last_gen`, in
  which case callers open with a Task snapshot instead.
  """
  @spec replay_from_generation([event()], non_neg_integer(), non_neg_integer() | nil) ::
          {:ok, [event()], non_neg_integer()} | :unavailable
  def replay_from_generation(log, last_gen, current_gen) do
    events = Enum.reject(log, fn {_, kind, _, _} -> kind == "task" end)
    gens = for {_, _, p, _} <- events, g = generation_of(p), do: g
    max_log = Enum.max(gens, fn -> 0 end)
    current = max(current_gen || 0, max_log)
    max_seq = log |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> 0 end)

    cond do
      # Ahead of the server (e.g. after a restart): cannot resume, resync.
      last_gen > current ->
        :unavailable

      last_gen == current ->
        {:ok, [], max_seq}

      gens != [] and Enum.min(gens) <= last_gen + 1 and max_log >= current ->
        replay =
          Enum.filter(events, fn {_, _, p, _} ->
            g = generation_of(p)
            is_integer(g) and g > last_gen
          end)

        case replay do
          [] -> {:ok, [], max_seq}
          [{first_seq, _, _, _} | _] -> {:ok, replay, first_seq - 1}
        end

      true ->
        :unavailable
    end
  end

  @doc "The state string of a status-bearing payload (`task` or `statusUpdate`), or `nil`."
  @spec payload_state(term()) :: String.t() | nil
  def payload_state(payload) do
    state =
      get_in(payload, ["statusUpdate", "status", "state"]) ||
        get_in(payload, ["task", "status", "state"])

    if is_binary(state),
      do: state |> String.downcase() |> String.replace_prefix("task_state_", ""),
      else: nil
  end

  @terminal_states ~w(completed canceled cancelled failed rejected)
  @interrupted_states ~w(input_required input-required auth_required auth-required)

  @doc "Whether the payload's state is terminal (the only state that closes a stream)."
  @spec terminal_payload?(term()) :: boolean()
  def terminal_payload?(payload), do: payload_state(payload) in @terminal_states

  @doc "Whether the payload's state is terminal or interrupted (the pump has finished)."
  @spec closing_payload?(term()) :: boolean()
  def closing_payload?(payload),
    do: payload_state(payload) in (@terminal_states ++ @interrupted_states)

  @doc """
  Sends a `StreamError` to ONE subscriber process (default: the caller) as
  `{:a2a_stream_error, task_id, wrapped}`. It is not logged, has no seq, is not
  broadcast and does not close the stream; the SSE follow loop writes it as a
  frame and keeps following.
  """
  @spec send_stream_error(String.t(), AshA2A.Protocol.StreamError.t(), pid()) ::
          :ok | {:error, term()}
  def send_stream_error(task_id, %AshA2A.Protocol.StreamError{} = error, to \\ self()) do
    case AshA2A.Protocol.JSON.encode_stream_response(error) do
      {:ok, wrapped} ->
        send(to, {:a2a_stream_error, task_id, wrapped})
        :ok

      {:error, _} = err ->
        err
    end
  end

  @doc "The logged events of `task_id`, ordered by seq."
  @spec backlog(atom(), String.t()) :: [event()]
  def backlog(transport, task_id) do
    transport
    |> A2ATransport.events_name()
    |> :ets.select([
      {{{task_id, :"$1"}, :"$2", :"$3", :"$4"}, [], [{{:"$1", :"$2", :"$3", :"$4"}}]}
    ])
  end

  @doc "Webhook delivery attempts recorded for `task_id` (newest last)."
  @spec attempts(atom(), String.t()) :: [map()] | {:error, :unavailable}
  def attempts(transport, task_id), do: call(transport, {:attempts, task_id})

  @doc "The `push:` delivery/policy options this transport instance was started with."
  @spec push_opts(atom()) :: keyword()
  def push_opts(transport) do
    case call(transport, :push_opts) do
      opts when is_list(opts) ->
        opts

      {:error, :unavailable} = err ->
        require Logger

        Logger.error(
          "ash_a2a task events: push_opts unavailable for #{inspect(transport)} " <>
            "(#{inspect(err)}); using the restrictive WebhookPolicy defaults " <>
            "(https only, no private/internal targets)"
        )

        # An empty keyword list is the strictest WebhookPolicy.admit input:
        # allow_http false, allow_cidrs [], no resolver override.
        []
    end
  end

  @doc false
  def record_attempt(transport, task_id, attempt),
    do: GenServer.cast(A2ATransport.events_name(transport), {:attempt, task_id, attempt})

  defp drain(task_id) do
    receive do
      {:a2a_task_event, ^task_id, _, _, _, _} -> drain(task_id)
      {:a2a_stream_error, ^task_id, _} -> drain(task_id)
      # Agent fan-out snapshots (3-tuple) and the slow-consumer marker.
      {:a2a_task_event, ^task_id, _} -> drain(task_id)
      {:a2a_slow_consumer, ^task_id} -> drain(task_id)
    after
      0 -> :ok
    end
  end

  # -- server -------------------------------------------------------------------

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    :ets.new(name, [:ordered_set, :protected, :named_table, read_concurrency: true])
    {log_mod, log_opts} = EventLog.normalize(Keyword.get(opts, :event_log))
    {log_mod, log_handle} = open_log(log_mod, log_opts)

    state = %{
      table: name,
      transport: Keyword.fetch!(opts, :transport),
      retention_ms: Keyword.fetch!(opts, :retention_ms),
      max_events: Keyword.fetch!(opts, :max_events),
      push: Keyword.fetch!(opts, :push),
      log: {log_mod, log_handle},
      seqs: %{},
      touched: %{},
      tick: 0,
      max_tracked_tasks: Keyword.get(opts, :max_tracked_tasks, 10_000),
      mailbox_cap: Keyword.get(opts, :subscriber_mailbox_cap),
      gens: %{},
      counts: %{},
      attempts: %{},
      pq: PushQueue.new()
    }

    {:ok, restore(state)}
  end

  @impl true
  def terminate(_reason, %{log: {mod, handle}}), do: mod.close(handle)

  # A backend that cannot open must not crash start: fall back to the Ets backend.
  defp open_log(log_mod, log_opts) do
    result =
      try do
        log_mod.open(log_opts)
      rescue
        e -> {:error, e}
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    case result do
      {:ok, handle} ->
        {log_mod, handle}

      other ->
        require Logger

        Logger.warning(
          "ash_a2a task events: #{inspect(log_mod)}.open failed (#{inspect(other)}); " <>
            "falling back to the Ets (non-durable) backend"
        )

        {EventLog.Ets, nil}
    end
  end

  # Replays the backend journal into the ETS log and rebuilds seq/generation/count
  # bookkeeping; finalized or interrupted tasks get their retention sweep re-armed.
  defp restore(%{log: {mod, handle}} = state) do
    rows =
      case mod.load_all(handle) do
        rows when is_list(rows) ->
          rows

        other ->
          require Logger

          Logger.error(
            "ash_a2a task events: journal load failed (#{inspect(other)}); starting empty"
          )

          []
      end

    state = Map.put(state, :event_gens, %{})

    state =
      Enum.reduce(rows, state, fn {task_id, seq, kind, payload, final?}, st ->
        true = :ets.insert(st.table, {{task_id, seq}, kind, payload, final?})
        gen = generation_of(payload)

        event_gens =
          if kind != "task" and is_integer(gen),
            do: Map.update(st.event_gens, task_id, gen, &max(&1, gen)),
            else: st.event_gens

        %{
          st
          | event_gens: event_gens,
            seqs: Map.update(st.seqs, task_id, seq, &max(&1, seq)),
            gens: if(gen, do: Map.update(st.gens, task_id, gen, &max(&1, gen)), else: st.gens),
            counts: Map.put(st.counts, task_id, Map.get(st.counts, task_id, 0) + 1)
        }
      end)

    state = Enum.reduce(Map.keys(state.seqs), state, &ensure_epoch(&2, &1))

    for {task_id, seq} <- state.seqs do
      case :ets.lookup(state.table, {task_id, seq}) do
        [{_, kind, payload, final?}] ->
          if final? or (kind == "status-update" and closing_payload?(payload)),
            do: schedule_sweep(state, task_id, seq)

        _ ->
          :ok
      end
    end

    state
  end

  @impl true
  def handle_call({:publish, task_id, kind, payload, final?, opts}, from, state) do
    if already_logged?(Map.get(state, :event_gens, %{}), task_id, kind, opts) do
      {:reply, Map.get(state.seqs, task_id, 0), state}
    else
      do_publish(task_id, kind, payload, final?, opts, from, state)
    end
  end

  def handle_call(:push_opts, _from, state), do: {:reply, state.push, state}

  def handle_call({:attempts, task_id}, _from, state),
    do: {:reply, state.attempts |> Map.get(task_id, []) |> Enum.reverse(), state}

  defp already_logged?(gens, task_id, kind, opts) when kind != "task" do
    gen = Keyword.get(opts, :generation)
    Keyword.get(opts, :once, false) and is_integer(gen) and gen <= Map.get(gens, task_id, 0)
  end

  defp already_logged?(_gens, _task_id, _kind, _opts), do: false

  defp do_publish(task_id, kind, payload, final?, opts, _from, state) do
    seq =
      max(Map.get(state.seqs, task_id, 0), Map.get(state, :seq_floor, %{}) |> Map.get(task_id, 0)) +
        1

    {payload, gens} = assign_generation(state.gens, task_id, kind, payload, opts)
    true = :ets.insert(state.table, {{task_id, seq}, kind, payload, final?})
    {log_mod, log_handle} = state.log

    # A failed journal write degrades durability but must not crash the events
    # server: that would drop every subscriber's sequence state for all tasks.
    case log_mod.append(log_handle, task_id, seq, kind, payload, final?) do
      :ok ->
        :ok

      other ->
        require Logger

        Logger.error(
          "ash_a2a task events: journal append failed for #{inspect(task_id)} seq #{seq}: #{inspect(other)}"
        )

        :telemetry.execute([:ash_a2a, :task_events, :journal_error], %{count: 1}, %{
          task_id: task_id,
          seq: seq
        })
    end

    # The last generation an EVENT was logged at, per task (`once: true`
    # compares with it; a "task" snapshot is not an event and does not count).
    event_gens =
      case kind != "task" && generation_of(payload) do
        gen when is_integer(gen) ->
          state
          |> Map.get(:event_gens, %{})
          |> Map.update(task_id, gen, &max(&1, gen))

        _ ->
          Map.get(state, :event_gens, %{})
      end

    state =
      %{state | seqs: Map.put(state.seqs, task_id, seq), gens: gens}
      |> ensure_epoch(task_id)
      |> Map.put(:event_gens, event_gens)
      |> trim(task_id, seq)
      |> touch_and_evict(task_id)

    state = fan_out(state, task_id, seq, kind, payload, final?)

    # `push: false`: the publisher reports the same change again as a "task"
    # snapshot, which is what the webhook receives.
    state =
      if kind in ["task", "status-update", "message-update"] and
           Keyword.get(opts, :push, true),
         do: push(state, task_id, seq, kind, payload),
         else: state

    # An interrupted (input/auth-required) event does not close the stream but
    # its log must still age out if the task never moves again; the sweep is
    # cancelled implicitly by any later publish (seq check).
    if final? or (kind == "status-update" and closing_payload?(payload)),
      do: schedule_sweep(state, task_id, seq)

    {:reply, seq, state}
  end

  @default_mailbox_cap 1_000

  # Fans one event out to every live subscriber. A subscriber whose mailbox
  # already holds more than the cap is evicted with a typed
  # `{:a2a_slow_consumer, task_id}` message (sent once) and receives no more
  # events; its follow loop terminates on that message.
  defp fan_out(state, task_id, seq, kind, payload, final?) do
    cap =
      Map.get(state, :mailbox_cap) ||
        Application.get_env(:ash_a2a, :subscriber_mailbox_cap, @default_mailbox_cap)

    entries = Registry.lookup(A2ATransport.registry_name(state.transport), task_id)

    Enum.reduce(entries, state, fn {pid, {version, sub_ref}}, st ->
      slow = Map.get(st, :slow, MapSet.new())
      slow_key = {pid, task_id, sub_ref}

      cond do
        not deliverable?(kind, version) ->
          st

        MapSet.member?(slow, slow_key) ->
          st

        over_cap?(pid, cap) ->
          send(pid, {:a2a_slow_consumer, task_id})

          :telemetry.execute([:ash_a2a, :task_events, :slow_consumer], %{count: 1}, %{
            task_id: task_id
          })

          Map.put(st, :slow, MapSet.put(slow, slow_key))

        true ->
          send(pid, {:a2a_task_event, task_id, seq, kind, payload, final?})
          st
      end
    end)
  end

  defp over_cap?(pid, cap) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> n > cap
      _ -> false
    end
  end

  # Registry cleans a dead pid's entries asynchronously; a dead pid is not a
  # live subscriber.
  defp subscribed?(transport, task_id) do
    transport
    |> A2ATransport.registry_name()
    |> Registry.lookup(task_id)
    |> Enum.any?(fn {pid, _} -> Process.alive?(pid) end)
  end

  # `sub_refs` limits the slow-set cleanup to the subscriptions that ended;
  # `:all` (monitor DOWN: the process is gone) drops every entry of the pid.
  defp forget_subscriber(state, pid, task_id, sub_refs \\ :all) do
    slow =
      Enum.reduce(Map.get(state, :slow, MapSet.new()), MapSet.new(), fn
        {^pid, ^task_id, ref} = key, acc ->
          if sub_refs == :all or ref in sub_refs, do: acc, else: MapSet.put(acc, key)

        key, acc ->
          MapSet.put(acc, key)
      end)

    state
    |> Map.put(:sub_refs, Map.delete(Map.get(state, :sub_refs, %{}), {pid, task_id}))
    |> Map.put(:slow, slow)
    |> Map.put(:scan_skip, 0)
  end

  @impl true
  def handle_cast({:monitor, pid, task_id}, state) do
    refs = Map.get(state, :sub_refs, %{})

    if Map.has_key?(refs, {pid, task_id}) do
      {:noreply, state}
    else
      ref = Process.monitor(pid)

      {:noreply,
       state
       |> Map.put(:sub_refs, Map.put(refs, {pid, task_id}, ref))
       |> Map.put(:sub_by_ref, Map.put(Map.get(state, :sub_by_ref, %{}), ref, {pid, task_id}))}
    end
  end

  def handle_cast({:unmonitor, pid, task_id, sub_refs}, state) do
    case Map.fetch(Map.get(state, :sub_refs, %{}), {pid, task_id}) do
      {:ok, ref} ->
        Process.demonitor(ref, [:flush])

        {:noreply,
         state
         |> forget_subscriber(pid, task_id, sub_refs)
         |> Map.put(:sub_by_ref, Map.delete(Map.get(state, :sub_by_ref, %{}), ref))}

      :error ->
        {:noreply, state}
    end
  end

  def handle_cast({:attempt, task_id, attempt}, state) do
    # dual-safe Map.update (absent key stores default unmodified)
    attempts =
      case Map.fetch(state.attempts, task_id) do
        :error -> Map.put(state.attempts, task_id, [attempt])
        {:ok, prior} -> Map.put(state.attempts, task_id, Enum.take([attempt | prior], 100))
      end

    {:noreply, %{state | attempts: attempts}}
  end

  def handle_cast(:reset_scan_skip, state),
    do: {:noreply, Map.put(state, :scan_skip, 0)}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(Map.get(state, :sub_by_ref, %{}), ref) do
      {{pid, task_id}, rest} ->
        # A dead subscriber no longer pins its task's log: end the scan backoff
        # so the next publish may evict it.
        {:noreply, state |> forget_subscriber(pid, task_id) |> Map.put(:sub_by_ref, rest)}

      {nil, _} ->
        {:noreply, %{state | pq: PushQueue.down(state.pq, ref, start_fun(state))}}
    end
  end

  # Timers carry the task's purge epoch: after an eviction the task's seq
  # restarts at 1, so a stale timer must not match the reused seq.
  # Epochs come from one monotonic counter and live in `state.epochs` only while
  # the task is tracked (purge deletes the entry), so the map is bounded by the
  # tracked-task cap and a re-created task_id always gets a strictly larger epoch.
  def handle_info({:sweep, task_id, seq, epoch}, state) do
    if epoch == Map.get(Map.get(state, :epochs, %{}), task_id),
      do: handle_info({:sweep, task_id, seq}, state),
      else: {:noreply, state}
  end

  def handle_info({:sweep, task_id, seq}, state) do
    # Only sweep when nothing was published after the final event we scheduled for.
    cond do
      Map.get(state.seqs, task_id) != seq ->
        {:noreply, state}

      # A live subscriber still needs the log (mirrors evict_over_cap): re-arm.
      subscribed?(state.transport, task_id) ->
        schedule_sweep(state, task_id, seq)
        {:noreply, state}

      true ->
        {:noreply, sweep_task(state, task_id, seq)}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp sweep_task(state, task_id, seq) do
    # Push configs die with their task, but only a TERMINAL task: an
    # input-required/auth-required event is also "final" for a stream yet
    # the task can still continue and must keep its webhooks.
    if terminal_event?(state.table, task_id, seq) do
      PushConfigStore.delete_task(A2ATransport.push_store_name(state.transport), task_id)
    end

    purge_task(state, task_id)
  end

  # Drops every per-task record (ETS log, journal, bookkeeping maps).
  defp schedule_sweep(state, task_id, seq) do
    epoch = Map.get(Map.get(state, :epochs, %{}), task_id)
    Process.send_after(self(), {:sweep, task_id, seq, epoch}, state.retention_ms)
  end

  defp purge_task(state, task_id) do
    :ets.match_delete(state.table, {{task_id, :_}, :_, :_, :_})
    {log_mod, log_handle} = state.log
    last_seq = Map.get(state.seqs, task_id, 0)
    result = log_mod.delete_task(log_handle, task_id)
    journal_result(result, task_id)

    # Stale journal rows may remain after a failed delete: keep the task's seq
    # monotonic (floor) so new appends never collide with them. The floor is
    # only held for failed purges, so it stays small.
    floors = Map.get(state, :seq_floor, %{})

    floors =
      if result == :ok,
        do: Map.delete(floors, task_id),
        else: Map.put(floors, task_id, max(last_seq, Map.get(floors, task_id, 0)))

    state
    |> Map.put(:seq_floor, floors)
    |> Map.merge(%{
      seqs: Map.delete(state.seqs, task_id),
      gens: Map.delete(state.gens, task_id),
      counts: Map.delete(state.counts, task_id),
      attempts: Map.delete(state.attempts, task_id)
    })
    |> Map.put(:event_gens, Map.delete(Map.get(state, :event_gens, %{}), task_id))
    |> Map.put(:touched, Map.delete(Map.get(state, :touched, %{}), task_id))
    |> Map.put(:epochs, Map.delete(Map.get(state, :epochs, %{}), task_id))
    |> Map.put(:scan_skip, 0)
  end

  # A failed journal delete degrades durability only; it must not crash the server.
  @spec journal_result(:ok | {:error, term()}, String.t()) :: :ok
  defp journal_result(:ok, _task_id), do: :ok

  defp journal_result(other, task_id) do
    require Logger

    Logger.error(
      "ash_a2a task events: journal delete failed for #{inspect(task_id)}: #{inspect(other)}"
    )

    :ok
  end

  # Gives a task without an epoch the next value of the global monotonic counter.
  defp ensure_epoch(state, task_id) do
    epochs = Map.get(state, :epochs, %{})

    if Map.has_key?(epochs, task_id) do
      state
    else
      next = Map.get(state, :epoch_counter, 0) + 1

      state
      |> Map.put(:epoch_counter, next)
      |> Map.put(:epochs, Map.put(epochs, task_id, next))
    end
  end

  # Bounded LRU over tracked tasks: records recency of `task_id`, then evicts the
  # least-recently-updated tasks until at most `max_tracked_tasks` remain.
  defp touch_and_evict(state, task_id) do
    tick = Map.get(state, :tick, 0) + 1
    touched = Map.put(Map.get(state, :touched, %{}), task_id, tick)
    state = state |> Map.put(:tick, tick) |> Map.put(:touched, touched)

    # After a scan found every candidate subscribed, skip the O(n) registry scan
    # for the next @scan_backoff publishes (the cap is soft meanwhile).
    case Map.get(state, :scan_skip, 0) do
      skip when skip > 0 ->
        Map.put(state, :scan_skip, skip - 1)

      _ ->
        evict_over_cap(state, Map.get(state, :max_tracked_tasks, 10_000), task_id)
    end
  end

  @warn_every 100
  @scan_backoff 1000

  # Tasks with a live subscriber (and the task being published) are never
  # victims: purging resets seq/gen and would silently drop their later events.
  # Terminal/idle tasks go first, then least-recently-updated. When every
  # candidate is subscribed the cap is soft and eviction stops.
  defp evict_over_cap(state, cap, current) do
    if map_size(state.seqs) > cap do
      candidates =
        for {tid, seq} <- state.seqs,
            tid != current,
            not subscribed?(state.transport, tid),
            do: {tid, seq}

      case Enum.min_by(
             candidates,
             fn {tid, seq} ->
               idle? = terminal_or_interrupted?(state.table, tid, seq)
               {not idle?, Map.get(state.touched, tid, 0)}
             end,
             fn -> nil end
           ) do
        nil ->
          blocked = Map.get(state, :evict_blocked, 0) + 1

          if rem(blocked, @warn_every) == 1 do
            require Logger

            Logger.warning(
              "ash_a2a task events: #{map_size(state.seqs)} tracked tasks exceed cap #{cap} " <>
                "but all have live subscribers; cap is soft (blocked #{blocked}x)"
            )
          end

          state |> Map.put(:evict_blocked, blocked) |> Map.put(:scan_skip, @scan_backoff)

        {victim, _} ->
          state |> purge_task(victim) |> evict_over_cap(cap, current)
      end
    else
      state
    end
  end

  defp terminal_or_interrupted?(table, task_id, seq) do
    case :ets.lookup(table, {task_id, seq}) do
      [{_, _kind, payload, _final?}] -> closing_payload?(payload)
      _ -> false
    end
  end

  defp terminal_event?(table, task_id, seq) do
    case :ets.lookup(table, {task_id, seq}) do
      [{_, _kind, payload, _final?}] -> terminal_payload?(payload)
      _ -> false
    end
  end

  # Generation bookkeeping (see publish/6). Returns {payload, gens}.
  defp assign_generation(gens, task_id, "task", payload, opts) do
    floor = Keyword.get(opts, :generation) || generation_of(payload) || 0
    {payload, Map.put(gens, task_id, max(Map.get(gens, task_id, 0), floor))}
  end

  defp assign_generation(gens, task_id, kind, payload, opts)
       when kind in ["status-update", "artifact-update", "message-update"] do
    last = Map.get(gens, task_id, 0)
    explicit = Keyword.get(opts, :generation) || generation_of(payload)

    # `once: true` publishers report a stored mutation at the task's stored
    # generation, which is never renumbered (a "task" snapshot may already
    # have raised the floor past it).
    gen =
      cond do
        Keyword.get(opts, :once, false) and is_integer(explicit) -> explicit
        is_integer(explicit) and explicit > last -> explicit
        true -> last + 1
      end

    gens = Map.put(gens, task_id, max(last, gen))
    {put_generation(payload, gen), gens}
  end

  defp assign_generation(gens, _task_id, _kind, payload, _opts), do: {payload, gens}

  defp put_generation(%{} = payload, gen) do
    case Enum.find(@generation_keys, &is_map(payload[&1])) do
      nil -> payload
      # ProtoJSON spells an int64 as a decimal string (`generation_of/1` reads both).
      key -> Map.update!(payload, key, &Map.put(&1, "generation", Integer.to_string(gen)))
    end
  end

  defp put_generation(payload, _gen), do: payload

  defp trim(state, task_id, seq) do
    count = Map.get(state.counts, task_id, 0) + 1

    if count > state.max_events do
      :ets.delete(state.table, {task_id, seq - state.max_events})
      {log_mod, log_handle} = state.log
      journal_result(log_mod.delete(log_handle, task_id, seq - state.max_events), task_id)
      state
    else
      %{state | counts: Map.put(state.counts, task_id, count)}
    end
  end

  # Deliveries are serialized per {task_id, config_id} (PushQueue) so event N+1
  # can never overtake event N while N is in retry backoff. A head delivery that
  # exhausts its attempts is recorded by PushDelivery, then the next proceeds.
  @max_queued_per_key 1_000

  defp push(state, task_id, seq, kind, payload) do
    case PushConfigStore.list(A2ATransport.push_store_name(state.transport), task_id) do
      [] ->
        state

      configs ->
        start = start_fun(state)

        Enum.reduce(configs, state, fn config, st ->
          # Per-config payload shape by the config's protocol_version; the
          # per-{task, config} FIFO queue keeps delivery in generation order.
          case PushDelivery.payload_for(config, kind, payload) do
            :skip ->
              st

            {:ok, body} ->
              cap = Keyword.get(st.push, :max_queued_per_key, @max_queued_per_key)

              {pq, res} =
                PushQueue.enqueue(st.pq, {task_id, config.id}, {config, body, seq}, start, cap)

              st = %{st | pq: pq}

              if res == :dropped or res == {:error, :queue_full} do
                {:noreply, st} = handle_cast({:attempt, task_id, drop_attempt(config)}, st)
                st
              else
                st
              end
          end
        end)
    end
  end

  defp drop_attempt(config),
    do: %{
      config_id: config.id,
      attempt: 0,
      outcome: {:dropped, :queue_full},
      at: DateTime.utc_now()
    }

  defp start_fun(state) do
    fn {config, payload, seq} ->
      case PushDelivery.start(state.transport, config, payload, seq, state.push) do
        {:ok, pid} -> {:ok, Process.monitor(pid)}
        _ -> :error
      end
    end
  end
end
