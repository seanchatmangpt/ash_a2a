# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Telemetry.OcelBroadcaster do
  @moduledoc """
  The enterprise OCEL broadcaster child (ARD v26.10.4 §2, gate key `:siem`,
  `docs/archive/jira/v26.10.4/ARD.md` line 35): a telemetry-handler GenServer that
  converts the repo's own telemetry events into IEEE OCEL v2 event maps
  (the exact shape `AshA2A.Telemetry.OcelForwarder` and
  `AshA2A.SemanticProjection.ocel_event/1` pin — consumed read-only),
  buffers them in a bounded queue, and flushes them to configured SIEM
  `deliver/3` sinks via `AshA2A.Telemetry.SIEM.deliver/3`.

  ## Events converted

  The same four `:telemetry` events `AshA2A.Telemetry.OcelForwarder`
  forwards: `[:ash_a2a, :dispatch, :stop]`,
  `[:ash_a2a, :dispatch, :exception]`, `[:ash_a2a, :receipt, :committed]`
  and `[:ash_a2a, :receipt, :outboxed]`. Dispatch spans become
  `"ash_a2a.dispatch.<resource>.<skill>"` event types (with the
  `.exception` suffix on the exception event, a redacted error-code kind —
  never a stacktrace) built by the SAME `AshA2A.Telemetry.DispatchEvent`
  functions the forwarder uses (identical `stage`/`error`/`error_code`
  attributes); receipt events are projected by the real
  `AshA2A.SemanticProjection.ocel_event/1`. `event_time` is captured at
  emission, in the emitting process, never at flush.

  Events that cannot be converted (malformed receipt metadata, a raising
  projection) are counted (`unconvertible_count/1`) and emit
  `[:ash_a2a, :ocel_broadcaster, :unconvertible]`; they are never silently
  discarded.

  ## Supervisor integration

  `AshA2A.Enterprise.Supervisor` starts this module when
  `config :ash_a2a, :siem` is set, passing the gate value itself as keyword
  opts. Accepted opts (all optional):

    * `:name` — GenServer registered name (default `__MODULE__`).
    * `:endpoints` — SIEM sink specs, one per configured endpoint. Each spec
      is either a keyword list whose `:platform` key names the
      `AshA2A.Telemetry.SIEM` platform (or adapter module) and whose
      remaining keys are that adapter's `deliver/3` config (e.g.
      `[platform: :splunk_hec, endpoint: "https://hec.example.com", token: "…"]`),
      or a bare endpoint URL string, which uses the `:platform` opt as its
      platform (default `:splunk_hec`). The supervisor value shape
      `[endpoints: [String.t()]]` is the bare-URL form.
    * `:platform` — platform for bare-URL endpoint specs (default
      `:splunk_hec`).
    * `:siem_opts` — keyword merged into every sink's `deliver/3` config at
      flush time (`:batch_size`, `:max_retries`, `:backoff_base_ms`,
      `:max_backoff_ms`, `:transport_opts`, ...).
    * `:max_buffer` — bounded-queue size (default `10_000`, minimum 1).
    * `:flush_interval_ms` — periodic flush interval (default `5_000`;
      `false` disables the timer; `flush/1` always works).

  ## Overflow: drop-oldest, never backpressure

  The telemetry handler runs in the emitting process and only casts; the
  buffer is a `:queue` bounded by `:max_buffer`. When full, the OLDEST event
  is dropped to admit the newest, the drop is counted (`drop_count/1`), and
  one `[:ash_a2a, :ocel_broadcaster, :dropped]` telemetry event is emitted
  per overflow. Dispatch is never blocked.

  ## Config-gated idle

  Unconfigured (`:endpoints` absent/empty), the broadcaster starts, attaches
  its handlers, and idles: events are cast to it and discarded, nothing is
  buffered, no timer runs, no HTTP leaves. Flush delivery failures are typed
  (`{:error, {:siem_delivery_failed, platform, reason}}` and friends from
  `deliver/3`), counted, emitted as
  `[:ash_a2a, :ocel_broadcaster, :flush_failed]`, and the events are kept in
  that SINK's own retry buffer (same drop-oldest bound) for its next flush.
  Healthy sinks are never re-sent events they already accepted — a partial
  multi-sink failure cannot duplicate events. The broadcaster never crashes
  and never blocks the dispatch path it observes.
  """

  use GenServer

  require Logger

  alias AshA2A.Telemetry.DispatchEvent
  alias AshA2A.Telemetry.OcelConsumer
  alias AshA2A.Telemetry.Redact

  @typedoc "Accepted broadcaster options (module doc)."
  @type opts :: [{atom(), term()}]

  @default_platform :splunk_hec
  @default_max_buffer 10_000
  @default_flush_interval_ms 5_000
  @sensitive_keys [:token, :api_key]

  @subscribed_events [
    {[:ash_a2a, :dispatch, :stop], :dispatch_stop},
    {[:ash_a2a, :dispatch, :exception], :dispatch_exception},
    {[:ash_a2a, :receipt, :committed], :receipt_committed},
    {[:ash_a2a, :receipt, :outboxed], :receipt_outboxed}
  ]

  @type kind :: :dispatch_stop | :dispatch_exception | :receipt_committed | :receipt_outboxed

  # -- public API ---------------------------------------------------------------

  @doc "Starts the broadcaster; options in the module doc."
  @spec start_link(opts()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "The four telemetry events this module subscribes to, with handler kinds."
  @spec subscribed_events() :: [{[atom()], kind()}]
  def subscribed_events, do: @subscribed_events

  @doc """
  Attaches the four telemetry handlers under `name`-keyed handler ids.
  Called by `init/1`; public so a court can re-attach after a `:telemetry`
  sweep.
  """
  @spec attach!(atom()) :: :ok
  def attach!(name \\ __MODULE__) do
    @subscribed_events
    |> Enum.map(fn {event, kind} -> {{name, kind}, event, {name, kind}} end)
    |> OcelConsumer.attach!(&__MODULE__.handle_event/4)
  end

  @doc "Detaches the broadcaster's telemetry handlers."
  @spec detach(atom()) :: :ok | {:error, :not_found}
  def detach(name \\ __MODULE__) do
    @subscribed_events
    |> Enum.map(fn {_event, kind} -> {name, kind} end)
    |> OcelConsumer.detach()
  end

  @doc """
  Number of OCEL events currently buffered: the intake queue plus every
  per-sink retry buffer (event-deliveries still owed).
  """
  @spec buffer_count(atom()) :: non_neg_integer()
  def buffer_count(name \\ __MODULE__), do: GenServer.call(name, :buffer_count)

  @doc "Total OCEL events that could not be converted (malformed metadata / raising projection)."
  @spec unconvertible_count(atom()) :: non_neg_integer()
  def unconvertible_count(name \\ __MODULE__), do: GenServer.call(name, :unconvertible_count)

  @doc "Total OCEL events dropped by the drop-oldest overflow policy."
  @spec drop_count(atom()) :: non_neg_integer()
  def drop_count(name \\ __MODULE__), do: GenServer.call(name, :drop_count)

  @doc "Whether any SIEM sink is configured (false = started-but-idle)."
  @spec configured?(atom()) :: boolean()
  def configured?(name \\ __MODULE__), do: GenServer.call(name, :configured?)

  @doc """
  Flushes the buffer to every configured sink now (synchronous). Returns
  `:ok` regardless of per-sink delivery outcomes — failures are typed,
  counted, emitted as `[:ash_a2a, :ocel_broadcaster, :flush_failed]`, and
  the events are re-buffered for the next flush.
  """
  @spec flush(atom(), timeout()) :: :ok
  def flush(name \\ __MODULE__, timeout \\ 30_000), do: GenServer.call(name, :flush, timeout)

  # -- telemetry handler (runs in the EMITTING process) -------------------------

  @doc false
  @spec handle_event(
          :telemetry.event_name(),
          :telemetry.event_measurements(),
          map(),
          {atom(), kind()}
        ) ::
          :ok
  def handle_event(_event, measurements, metadata, {name, kind}) do
    # Cheap and non-raising: conversion happens inside the broadcaster, never
    # in the emitter. `GenServer.cast/2` never backpressures the caller.
    # `event_time` is captured HERE (emission), not in the GenServer flush.
    case OcelConsumer.protect(fn ->
           GenServer.cast(name, {:event, kind, measurements, metadata, DispatchEvent.now()})
         end) do
      {:ok, _} ->
        :ok

      {:raised, error} ->
        Logger.warning(
          "AshA2A.Telemetry.OcelBroadcaster: handle_event failed for #{inspect(kind)} " <>
            "(#{inspect(Redact.error_summary(error))})"
        )

        :ok

      {:caught, catch_kind, reason} ->
        Logger.warning(
          "AshA2A.Telemetry.OcelBroadcaster: handle_event exited for #{inspect(kind)} " <>
            "(#{inspect({catch_kind, Redact.error_summary(reason)})})"
        )

        :ok
    end
  end

  # -- GenServer -----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)

    state = %{
      name: name,
      sinks: resolve_sinks(opts),
      siem_opts: normalise_siem_opts(Keyword.get(opts, :siem_opts, [])),
      max_buffer: normalise_max_buffer(Keyword.get(opts, :max_buffer, @default_max_buffer)),
      flush_interval_ms: Keyword.get(opts, :flush_interval_ms, @default_flush_interval_ms),
      queue: :queue.new(),
      size: 0,
      drops: 0,
      unconvertible: 0,
      # per-sink retry buffers, keyed by sink index: oldest-first event lists
      retry: %{},
      # per-sink in-flight async flush tasks: %{idx => %{ref: reference(), platform: atom(), batch: list()}}
      in_flight: %{},
      # callers awaiting synchronous flush/1 completion
      flush_waiters: []
    }

    :ok = attach!(name)

    if state.sinks != [] and is_integer(state.flush_interval_ms) and state.flush_interval_ms > 0 do
      {:ok, schedule(state)}
    else
      {:ok, state}
    end
  end

  @impl GenServer
  def terminate(_reason, %{name: name}), do: detach(name)

  @impl GenServer
  def format_status(%{state: state} = status) when is_map(state) do
    redacted_state =
      state
      |> Map.update(:sinks, [], &mask_sinks/1)
      |> Map.update(:siem_opts, [], &mask_sensitive_keys/1)

    %{status | state: redacted_state}
  end

  def format_status(status), do: status

  @impl GenServer
  def handle_call(:buffer_count, _from, state), do: {:reply, pending_total(state), state}
  def handle_call(:unconvertible_count, _from, state), do: {:reply, state.unconvertible, state}
  def handle_call(:drop_count, _from, state), do: {:reply, state.drops, state}
  def handle_call(:configured?, _from, state), do: {:reply, state.sinks != [], state}

  def handle_call(:flush, _from, %{sinks: []} = state), do: {:reply, :ok, state}

  def handle_call(:flush, from, state) do
    {events, state} = drain(state)
    state = deliver(events, state)

    if map_size(state.in_flight) == 0 do
      {:reply, :ok, state}
    else
      {:noreply, %{state | flush_waiters: [from | state.flush_waiters]}}
    end
  end

  @impl GenServer
  # Config-gated idle: with no sink, events are discarded before conversion —
  # nothing is buffered, no drop telemetry, zero side effects.
  def handle_cast({:event, _kind, _measurements, _metadata, _time}, %{sinks: []} = state) do
    {:noreply, state}
  end

  def handle_cast({:event, kind, measurements, metadata, time}, state) do
    case safe_to_ocel_event(kind, measurements, metadata, time) do
      {:ok, event} -> {:noreply, buffer(event, state)}
      {:error, :conversion_failed} -> {:noreply, count_unconvertible(state, kind)}
    end
  end

  def handle_cast(_other, state), do: {:noreply, state}

  @impl GenServer
  def handle_info(:flush, %{sinks: []} = state), do: {:noreply, state}

  def handle_info(:flush, state) do
    {events, state} = drain(state)
    {:noreply, state |> deliver(events) |> schedule()}
  end

  def handle_info({:siem_flush_result, idx, platform, batch, result}, state) do
    case Map.pop(state.in_flight, idx) do
      {%{ref: ref}, in_flight} ->
        Process.demonitor(ref, [:flush])
        state = %{state | in_flight: in_flight}
        state = handle_delivery_result(result, platform, idx, batch, state)
        state = maybe_flush_retry(result, idx, state)
        {:noreply, maybe_reply_waiters(state)}

      {nil, _in_flight} ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.in_flight, fn {_idx, entry} -> entry.ref == ref end) do
      {idx, %{platform: platform, batch: batch}} ->
        state = %{state | in_flight: Map.delete(state.in_flight, idx)}

        state =
          handle_delivery_result(
            {:error, {:siem_task_down, platform, Redact.error_summary(reason)}},
            platform,
            idx,
            batch,
            state
          )

        {:noreply, maybe_reply_waiters(state)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # -- buffering (drop-oldest, never backpressure) ---------------------------------

  defp buffer(event, %{size: size, max_buffer: max_buffer} = state) when size >= max_buffer do
    # Drop-oldest: one out, one in; the count stays at `max_buffer`.
    {{:value, _dropped}, queue} = :queue.out(state.queue)
    state = %{state | queue: :queue.in(event, queue), drops: state.drops + 1}
    emit_dropped(state)
    state
  end

  defp buffer(event, state) do
    %{state | queue: :queue.in(event, state.queue), size: state.size + 1}
  end

  defp drain(%{queue: queue} = state) do
    events = :queue.to_list(queue)
    {events, %{state | queue: :queue.new(), size: 0}}
  end

  defp emit_dropped(%{name: name, drops: total}) do
    :telemetry.execute([:ash_a2a, :ocel_broadcaster, :dropped], %{count: 1}, %{
      broadcaster: name,
      dropped_total: total
    })
  end

  defp count_unconvertible(%{name: name} = state, kind) do
    :telemetry.execute([:ash_a2a, :ocel_broadcaster, :unconvertible], %{count: 1}, %{
      broadcaster: name,
      kind: kind
    })

    %{state | unconvertible: state.unconvertible + 1}
  end

  defp pending_total(state) do
    in_flight_count =
      state.in_flight
      |> Map.values()
      |> Enum.map(&length(&1.batch))
      |> Enum.sum()

    state.size +
      in_flight_count +
      (state.retry |> Map.values() |> Enum.map(&length/1) |> Enum.sum())
  end

  defp normalise_max_buffer(n) when is_integer(n), do: max(1, n)
  defp normalise_max_buffer(_other), do: @default_max_buffer

  defp normalise_siem_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: opts, else: []
  end

  defp normalise_siem_opts(_other), do: []

  defp mask_sinks(sinks) when is_list(sinks) do
    Enum.map(sinks, fn
      {platform, config} when is_list(config) -> {platform, mask_sensitive_keys(config)}
      other -> other
    end)
  end

  defp mask_sinks(other), do: other

  defp mask_sensitive_keys(opts) when is_list(opts) do
    Enum.map(opts, fn
      {key, _val} when key in @sensitive_keys -> {key, :redacted}
      other -> other
    end)
  end

  defp mask_sensitive_keys(other), do: other

  # -- delivery ----------------------------------------------------------------------

  defp deliver(_events, %{sinks: []} = state), do: state

  defp deliver(events, %{sinks: sinks} = state) do
    sinks
    |> Enum.with_index()
    |> Enum.reduce(state, fn {{platform, sink_config}, idx}, state ->
      # Each sink owns its retry buffer: it re-sends only what IT failed.
      batch = Map.get(state.retry, idx, []) ++ events

      cond do
        batch == [] ->
          state

        Map.has_key?(state.in_flight, idx) ->
          # A flush for this sink is already in flight; keep newly drained
          # events in its bounded retry buffer until the in-flight task finishes.
          retain(batch, idx, state)

        true ->
          config = Keyword.merge(sink_config, state.siem_opts)
          start_sink_delivery(platform, config, idx, batch, state)
      end
    end)
  end

  defp start_sink_delivery(platform, config, idx, batch, state) do
    broadcaster = self()
    state = %{state | retry: Map.delete(state.retry, idx)}

    ref =
      case spawn_delivery_task(fn ->
             result =
               case OcelConsumer.protect(fn ->
                      AshA2A.Telemetry.SIEM.deliver(platform, batch, config)
                    end) do
                 {:ok, delivery_result} ->
                   delivery_result

                 {:raised, error} ->
                   {:error, {:siem_delivery_raised, platform, Redact.error_summary(error)}}

                 {:caught, kind, reason} ->
                   {:error,
                    {:siem_delivery_exit, platform, {kind, Redact.error_summary(reason)}}}
               end

             send(broadcaster, {:siem_flush_result, idx, platform, batch, result})
           end) do
        {:ok, ref} ->
          ref

        {:error, reason} ->
          # No supervised task available: never spawn unsupervised. Report a
          # typed failure to ourselves so the batch re-enters the retry buffer.
          ref = make_ref()

          send(
            broadcaster,
            {:siem_flush_result, idx, platform, batch,
             {:error, {:siem_task_supervisor_unavailable, platform, reason}}}
          )

          ref
      end

    %{
      state
      | in_flight: Map.put(state.in_flight, idx, %{ref: ref, platform: platform, batch: batch})
    }
  end

  defp spawn_delivery_task(fun) do
    sup = Application.get_env(:ash_a2a, :ocel_task_supervisor, AshA2A.Telemetry.TaskSupervisor)

    if sup_alive?(sup) do
      case Task.Supervisor.start_child(sup, fun) do
        {:ok, task_pid} -> {:ok, Process.monitor(task_pid)}
        {:error, reason} -> {:error, Redact.error_summary(reason)}
        other -> {:error, Redact.error_summary(other)}
      end
    else
      {:error, :supervisor_unavailable}
    end
  catch
    # The supervisor can die between sup_alive?/1 and start_child/2; that must
    # surface as the typed failure path, never an exit in the GenServer.
    kind, reason -> {:error, {kind, Redact.error_summary(reason)}}
  end

  defp sup_alive?(sup) when is_pid(sup), do: Process.alive?(sup)
  defp sup_alive?(nil), do: false
  defp sup_alive?(sup) when is_atom(sup), do: is_pid(Process.whereis(sup))
  defp sup_alive?(_other), do: false

  defp handle_delivery_result({:ok, _report}, _platform, _idx, _batch, state) do
    state
  end

  defp handle_delivery_result({:error, _typed} = failure, platform, idx, batch, state) do
    redacted_failure = redact_failure(failure)

    Logger.warning(
      "AshA2A.Telemetry.OcelBroadcaster: SIEM flush to #{inspect(platform)} failed " <>
        "(#{inspect(redacted_failure)}); #{length(batch)} event(s) kept in that sink's retry buffer, drop-oldest bounded"
    )

    emit_flush_failed(redacted_failure, state)
    pending = batch ++ Map.get(state.retry, idx, [])
    retain(pending, idx, state)
  end

  defp handle_delivery_result(other, platform, idx, batch, state) do
    handle_delivery_result(
      {:error, {:siem_unexpected_reply, platform, Redact.error_summary(other)}},
      platform,
      idx,
      batch,
      state
    )
  end

  defp maybe_flush_retry({:ok, _report}, idx, %{flush_waiters: waiters} = state)
       when waiters != [] do
    case Map.get(state.retry, idx, []) do
      [] ->
        state

      pending ->
        case Enum.at(state.sinks, idx) do
          {platform, sink_config} ->
            config = Keyword.merge(sink_config, state.siem_opts)
            start_sink_delivery(platform, config, idx, pending, state)

          nil ->
            state
        end
    end
  end

  defp maybe_flush_retry(_result, _idx, state), do: state

  defp maybe_reply_waiters(%{in_flight: in_flight, flush_waiters: waiters} = state)
       when map_size(in_flight) == 0 and waiters != [] do
    Enum.each(waiters, &GenServer.reply(&1, :ok))
    %{state | flush_waiters: []}
  end

  defp maybe_reply_waiters(state), do: state

  defp emit_flush_failed(failure, %{name: name}) do
    :telemetry.execute([:ash_a2a, :ocel_broadcaster, :flush_failed], %{count: 1}, %{
      broadcaster: name,
      reason: redact_failure(failure)
    })
  end

  defp redact_failure({:error, {tag, platform, detail}})
       when is_atom(tag) and is_atom(platform) do
    {:error, {tag, platform, redact_detail(detail)}}
  end

  defp redact_failure({:error, {tag, platform}}) when is_atom(tag) and is_atom(platform) do
    {:error, {tag, platform}}
  end

  defp redact_failure({:error, reason}) do
    {:error, Redact.error_summary(reason)}
  end

  defp redact_failure(other) do
    {:error, Redact.error_summary(other)}
  end

  defp redact_detail(%{kind: _} = summary) do
    if safe_summary_map?(summary), do: summary, else: Redact.error_summary(summary)
  end

  defp redact_detail({kind, %{kind: _} = summary}) when is_atom(kind) do
    {kind, redact_detail(summary)}
  end

  defp redact_detail(detail), do: Redact.error_summary(detail)

  defp safe_summary_map?(%{kind: _} = summary)
       when map_size(summary) <= 2 and not is_map_key(summary, :__exception__) do
    Enum.all?(summary, fn {key, value} ->
      key in [:kind, :exception, :shape] and is_atom(value)
    end)
  end

  defp safe_summary_map?(_summary), do: false

  # Keep the failed batch (oldest-first) in the sink's retry buffer, bounded
  # by the same drop-oldest policy as the intake queue.
  defp retain(batch, idx, %{max_buffer: max} = state) do
    overflow = max(0, length(batch) - max)

    state =
      Enum.reduce(List.duplicate(:drop, overflow), state, fn :drop, st ->
        st = %{st | drops: st.drops + 1}
        emit_dropped(st)
        st
      end)

    %{state | retry: Map.put(state.retry, idx, Enum.drop(batch, overflow))}
  end

  defp schedule(%{flush_interval_ms: interval} = state)
       when is_integer(interval) and interval > 0 do
    Process.send_after(self(), :flush, interval)
    state
  end

  defp schedule(state), do: state

  # -- OCEL v2 conversion (shared builder: AshA2A.Telemetry.DispatchEvent) --------------

  # Never raises or exits into the GenServer: a failing projection is an
  # unconvertible event (counted), not a crash.
  defp safe_to_ocel_event(kind, measurements, metadata, time) do
    case OcelConsumer.protect(fn -> to_ocel_event(kind, measurements, metadata, time) end) do
      {:ok, nil} ->
        {:error, :conversion_failed}

      {:ok, %{} = event} ->
        {:ok, event}

      {:ok, other} ->
        Logger.warning(
          "AshA2A.Telemetry.OcelBroadcaster: OCEL conversion returned non-map for #{inspect(kind)} " <>
            "(#{inspect(Redact.term_shape(other))})"
        )

        {:error, :conversion_failed}

      {:raised, error} ->
        Logger.warning(
          "AshA2A.Telemetry.OcelBroadcaster: OCEL conversion failed for #{inspect(kind)} " <>
            "(#{inspect(Redact.error_summary(error))})"
        )

        {:error, :conversion_failed}

      {:caught, catch_kind, reason} ->
        Logger.warning(
          "AshA2A.Telemetry.OcelBroadcaster: OCEL conversion exited for #{inspect(kind)} " <>
            "(#{inspect({catch_kind, Redact.error_summary(reason)})})"
        )

        {:error, :conversion_failed}
    end
  end

  defp to_ocel_event(kind, _measurements, %{receipt: %AshA2A.Receipt{} = receipt}, _time)
       when kind in [:receipt_committed, :receipt_outboxed] do
    AshA2A.SemanticProjection.ocel_event(receipt)
  end

  defp to_ocel_event(:dispatch_stop, measurements, metadata, time)
       when is_map(measurements) and is_map(metadata) do
    DispatchEvent.stop(measurements, metadata, time)
  end

  defp to_ocel_event(:dispatch_exception, measurements, metadata, time)
       when is_map(measurements) and is_map(metadata) do
    DispatchEvent.exception(measurements, metadata, time)
  end

  defp to_ocel_event(_kind, _measurements, _metadata, _time), do: nil

  # -- sink resolution -----------------------------------------------------------------

  defp resolve_sinks(opts) do
    endpoints = opts |> Keyword.get(:endpoints, []) |> List.wrap()

    default_platform =
      case Keyword.get(opts, :platform, @default_platform) do
        platform when is_atom(platform) and not is_nil(platform) and not is_boolean(platform) ->
          platform

        _other ->
          @default_platform
      end

    Enum.flat_map(endpoints, fn
      {platform, config} = spec
      when is_atom(platform) and not is_nil(platform) and not is_boolean(platform) and
             is_list(config) ->
        if Keyword.keyword?(config) do
          [{platform, config}]
        else
          unrecognised_sink(spec)
        end

      spec when is_list(spec) and spec != [] ->
        if Keyword.keyword?(spec) do
          case Keyword.fetch(spec, :platform) do
            {:ok, platform}
            when is_atom(platform) and not is_nil(platform) and not is_boolean(platform) ->
              [{platform, Keyword.delete(spec, :platform)}]

            _other ->
              unrecognised_sink(spec)
          end
        else
          unrecognised_sink(spec)
        end

      endpoint when is_binary(endpoint) and endpoint != "" ->
        [{default_platform, [endpoint: endpoint]}]

      other ->
        unrecognised_sink(other)
    end)
  end

  defp unrecognised_sink(spec) do
    detail =
      if Keyword.keyword?(spec) do
        %{shape: :keyword, keys: Keyword.keys(spec)}
      else
        %{shape: Redact.term_shape(spec)}
      end

    Logger.warning(
      "AshA2A.Telemetry.OcelBroadcaster: ignoring unrecognised SIEM sink spec (#{inspect(detail)})"
    )

    []
  end
end
