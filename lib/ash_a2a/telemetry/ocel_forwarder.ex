# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Telemetry.OcelForwarder do
  @moduledoc """
  Best-effort OCEL v2 egress for raw dispatch spans and committed AshA2A
  command receipts.

  Dispatch events preserve the existing low-level execution visibility.
  Receipt events add replay/identity/standing evidence from the canonical
  CommandBus without changing command behavior. Both are observational only.

  ## Forwarded events

  Four `:telemetry` events are forwarded when `:ocel_ingest_url` is set:
  `[:ash_a2a, :dispatch, :stop]`, `[:ash_a2a, :dispatch, :exception]`
  (a dispatch that raised inside its span -- OCEL event type
  `<dispatch type>.exception`, carrying `kind`, a redacted `error_code` and
  the duration, never a stacktrace), `[:ash_a2a, :receipt, :committed]` and
  `[:ash_a2a, :receipt, :outboxed]`.

  ## Egress hygiene

  The ingest URL is reduced to a credential-free endpoint
  (`AshA2A.Telemetry.Redact.endpoint/1`) before it reaches any log line or
  telemetry metadata. Error terms in event bodies are redacted summaries
  (`AshA2A.Telemetry.Redact.error_summary/1`). Response bodies are never
  logged unless `config :ash_a2a, :ocel_log_body, true` (then only the first
  200 bytes). Delivery-failure warnings are rate-limited to one per
  `:ocel_log_interval_ms` (default 60_000); the next emitted warning carries
  the number suppressed in between.

  ## Delivery accounting

    * `[:ash_a2a, :ocel, :delivered]` -- `%{duration: native}`,
      `%{endpoint: String.t()}`; counted by `delivered_count/0`.
    * `[:ash_a2a, :ocel, :failed]` -- `%{duration: native}`,
      `%{endpoint: String.t(), status: pos_integer() | nil, reason: atom()}`;
      counted by `failed_count/0`.
    * `[:ash_a2a, :ocel, :shed]` -- `%{count: 1}`, `%{endpoint: String.t(), reason:
      term()}`; counted by `shed_count/0`. (Before OBS-02 this metadata carried
      the raw `:url`; it now carries only the sanitized `:endpoint`.)
  """

  require Logger

  alias AshA2A.Telemetry.{DispatchEvent, OcelConsumer, Redact}

  @pending_key :ash_a2a_ocel_pending_dispatch
  @dispatch_handler_id {__MODULE__, :dispatch_stop}
  @receipt_handler_id {__MODULE__, :receipt_committed}
  @outboxed_handler_id {__MODULE__, :receipt_outboxed}
  @exception_handler_id {__MODULE__, :dispatch_exception}
  @boundary_stages [
    :admission,
    :target,
    :work_order,
    :preflight,
    :kill_switch,
    :lease_gate,
    :conservation_gate
  ]
  # ONE `:persistent_term` key holding `{counters_ref, atomics_ref}`, created
  # exactly once under a `:global.trans/3` lock (see `state/0`). The counters
  # array slots: 1 = delivered, 2 = failed, 3 = warnings suppressed by the
  # log rate limit since the last warning, 4 = shed, 5 = ignored,
  # 6 = unconvertible. The atomics slot is the last-warning timestamp.
  @state_key {__MODULE__, :state}
  @never_warned -9_223_372_036_854_775_808
  @delivered_ix 1
  @failed_ix 2
  @suppressed_ix 3
  @shed_ix 4
  @ignored_ix 5
  @unconvertible_ix 6

  # Race-free lazy init: the fast path is a lock-free `:persistent_term.get/2`;
  # the slow path re-checks under a cluster-wide lock so concurrent first
  # callers all observe the SAME refs and exactly one `put` ever happens.
  defp state do
    case :persistent_term.get(@state_key, nil) do
      nil -> init_state()
      state -> state
    end
  end

  defp init_state do
    :global.trans({{__MODULE__, :init_state}, self()}, fn ->
      case :persistent_term.get(@state_key, nil) do
        nil ->
          counters = :counters.new(6, [:write_concurrency])
          atomic = :atomics.new(1, signed: true)
          :atomics.put(atomic, 1, @never_warned)
          state = {counters, atomic}
          :persistent_term.put(@state_key, state)
          state

        state ->
          state
      end
    end)
  end

  defp counters, do: elem(state(), 0)

  defp read_counter(ix) do
    case :persistent_term.get(@state_key, nil) do
      nil -> 0
      {ref, _atomic} -> :counters.get(ref, ix)
    end
  end

  @doc false
  # Test seam: forgets the shared counter state so the next caller re-runs the
  # lazy initializer. Not for production use.
  @spec reset_state!() :: :ok
  def reset_state! do
    :persistent_term.erase(@state_key)
    :ok
  end

  @typedoc "Per-event snapshot of the application config the hot path needs."
  @type config :: %{
          url: String.t() | nil,
          supervisor: atom() | pid(),
          timeout_ms: non_neg_integer(),
          log_interval_ms: non_neg_integer(),
          log_body?: boolean(),
          egress_policy: keyword(),
          ttl_ms: non_neg_integer()
        }

  @spec snapshot() :: config()
  defp snapshot do
    %{
      url: ingest_url(),
      supervisor: task_supervisor(),
      timeout_ms: ingest_timeout_ms(),
      log_interval_ms: log_interval_ms(),
      log_body?: log_body?(),
      egress_policy: egress_policy(),
      ttl_ms: pending_dispatch_ttl_ms()
    }
  end

  @spec attach!() :: :ok
  def attach! do
    OcelConsumer.attach!(handler_specs(), &__MODULE__.handle_event/4)
  end

  @spec detach() :: :ok | {:error, :not_found}
  def detach do
    handler_specs()
    |> Enum.map(&elem(&1, 0))
    |> OcelConsumer.detach()
  end

  defp handler_specs do
    [
      {@dispatch_handler_id, [:ash_a2a, :dispatch, :stop], nil},
      {@exception_handler_id, [:ash_a2a, :dispatch, :exception], nil},
      {@receipt_handler_id, [:ash_a2a, :receipt, :committed], nil},
      {@outboxed_handler_id, [:ash_a2a, :receipt, :outboxed], nil},
      {{__MODULE__, :cancel_stop}, [:a2a, :agent, :cancel, :stop], nil},
      {{__MODULE__, :observe}, [:ash_a2a, :dispatch, :observe], nil}
      | Enum.map(@boundary_stages, fn stage ->
          {{__MODULE__, :boundary, stage}, [:ash_a2a, :command_bus, stage], nil}
        end)
    ]
  end

  @doc """
  Total OCEL events that could not be admitted to the bounded forwarding task
  supervisor. Every such drop increments this counter and emits one
  `[:ash_a2a, :ocel, :shed]` telemetry event.
  """
  @spec shed_count() :: non_neg_integer()
  def shed_count, do: read_counter(@shed_ix)

  @doc """
  Total OCEL events the ingest accepted with a 2xx status.
  """
  @spec delivered_count() :: non_neg_integer()
  def delivered_count, do: read_counter(@delivered_ix)

  @doc """
  Total OCEL events that were admitted for forwarding but not delivered
  (non-2xx status, transport error, or an unexpected raise). Every such loss
  increments this counter and emits one `[:ash_a2a, :ocel, :failed]` event.
  """
  @spec failed_count() :: non_neg_integer()
  def failed_count, do: read_counter(@failed_ix)

  @doc false
  @spec handle_event(:telemetry.event_name(), :telemetry.event_measurements(), map(), term()) ::
          :ok
  def handle_event([:ash_a2a, :dispatch, :exception], measurements, metadata, _config) do
    Process.delete(@pending_key)
    cfg = snapshot()

    case cfg.url do
      nil -> :ok
      url -> async_post_event(cfg, url, DispatchEvent.exception(measurements, metadata))
    end
  end

  def handle_event([:ash_a2a, :dispatch, :stop], measurements, metadata, _config) do
    if Process.get(:ash_a2a_ocel_command_bus_dispatch) do
      Process.put(@pending_key, {measurements, metadata, System.monotonic_time(:millisecond)})
      :ok
    else
      # A direct (non-CommandBus) dispatch never consumes a stash: clear any
      # leftover from an earlier span that never reached a receipt commit.
      Process.delete(@pending_key)
      cfg = snapshot()

      case cfg.url do
        nil -> :ok
        url -> async_post_event(cfg, url, DispatchEvent.stop(measurements, metadata))
      end
    end
  end

  def handle_event(
        [:ash_a2a, :receipt, stage],
        _measurements,
        %{receipt: %AshA2A.Receipt{} = receipt},
        _config
      )
      when stage in [:committed, :outboxed] do
    cfg = snapshot()

    case cfg.url do
      nil -> :ok
      url -> post_receipt(cfg, url, receipt)
    end
  end

  # A subscribed receipt event whose metadata carries no `%AshA2A.Receipt{}`
  # is counted, never silently dropped.
  def handle_event([:ash_a2a, :receipt, _], _measurements, _metadata, _config) do
    count_unconvertible()
  end

  # --- W08 lifecycle events: admission/refusal, cancel, observe --------------

  def handle_event([:ash_a2a, :command_bus, stage], _measurements, %{outcome: outcome} = meta, _)
      when stage in @boundary_stages do
    case boundary_type(stage, outcome) do
      nil ->
        :ok

      type ->
        command_id = Map.get(meta, :command_id)
        capability_id = Map.get(meta, :capability_id)

        deliver_lifecycle(%{
          type: "ash_a2a.command.#{type}",
          command_id: command_id,
          capability_id: capability_id,
          stage: Atom.to_string(stage),
          seq: 0,
          attributes:
            %{
              "command_id" => command_id,
              "capability_id" => capability_id,
              "principal_id" => Map.get(meta, :principal_id),
              "stage" => Atom.to_string(stage),
              "outcome" => to_string(outcome),
              "code" => meta |> Map.get(:code) |> maybe_string()
            }
            |> reject_nil(),
          objects: [
            {command_id, "ash_a2a_command"},
            {capability_id, "ash_a2a_capability"},
            {Map.get(meta, :principal_id), "ash_a2a_principal"}
          ]
        })
    end
  end

  def handle_event([:a2a, :agent, :cancel, :stop], _measurements, meta, _config) do
    task_id = Map.get(meta, :task_id)
    agent = meta |> Map.get(:agent) |> maybe_string()

    deliver_lifecycle(%{
      type: "ash_a2a.task.cancelled",
      command_id: task_id,
      capability_id: agent,
      stage: "cancelled",
      seq: 0,
      attributes:
        reject_nil(%{
          "task_id" => task_id,
          "agent" => agent,
          "context_id" => Map.get(meta, :context_id)
        }),
      objects: [
        {task_id, "ash_a2a_task"},
        {agent, "ash_a2a_agent"},
        {Map.get(meta, :context_id), "ash_a2a_context"}
      ]
    })
  end

  def handle_event([:ash_a2a, :dispatch, :observe], _measurements, meta, _config) do
    skill = meta |> Map.get(:skill_name) |> maybe_string()

    deliver_lifecycle(%{
      type: "ash_a2a.dispatch.observed",
      command_id: Map.get(meta, :command_id),
      capability_id: skill,
      stage: "observe",
      seq: Map.get(meta, :seq, 0),
      attributes:
        reject_nil(%{
          "skill_name" => skill,
          "task_id" => Map.get(meta, :task_id),
          "context_id" => Map.get(meta, :context_id)
        }),
      objects: [
        {skill, "ash_a2a_capability"},
        {Map.get(meta, :task_id), "ash_a2a_task"}
      ]
    })
  end

  def handle_event(_event, _measurements, _metadata, _config), do: count_ignored()

  defp boundary_type(:admission, :admitted), do: "admitted"
  defp boundary_type(_stage, outcome) when outcome in [:refused, :tripped], do: "refused"
  defp boundary_type(_stage, _outcome), do: nil

  defp maybe_string(nil), do: nil
  defp maybe_string(v) when is_binary(v), do: v
  defp maybe_string(v) when is_atom(v), do: inspect(v) |> String.trim_leading(":")
  defp maybe_string(v), do: inspect(v)

  defp reject_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()

  @doc false
  # Builds the OCEL map with a DETERMINISTIC event_id (see `OcelSink.event_id/4`)
  # and routes it to every configured sink.
  @spec lifecycle_event(map()) :: map()
  def lifecycle_event(%{} = spec) do
    objects =
      spec.objects
      |> Enum.reject(fn {id, _type} -> is_nil(id) or id == "" end)
      |> Enum.uniq()
      |> Enum.map(fn {id, type} -> %{"object_id" => id, "object_type" => type} end)

    %{
      "event_id" =>
        AshA2A.Telemetry.OcelSink.event_id(
          spec.command_id,
          spec.capability_id,
          spec.stage,
          spec.seq
        ),
      "event_type" => spec.type,
      "event_time" => resolve_event_time(spec),
      "attributes" => spec.attributes,
      "relationships" =>
        Enum.map(objects, &%{"object_id" => &1["object_id"], "qualifier" => &1["object_type"]}),
      "objects" => objects
    }
  end

  defp resolve_event_time(spec) do
    case Map.get(spec, :event_time) || Map.get(spec, "event_time") do
      value when is_binary(value) and value != "" -> value
      %DateTime{} = dt -> DateTime.to_iso8601(dt)
      _ -> DispatchEvent.now()
    end
  end

  defp deliver_lifecycle(spec) do
    event =
      spec
      |> Map.put(:event_time, resolve_event_time(spec))
      |> lifecycle_event()
    cfg = snapshot()

    Enum.each(AshA2A.Telemetry.OcelSink.sinks(), fn
      :http ->
        case cfg.url do
          nil -> :ok
          url -> async_post_event(cfg, url, event)
        end

      sink ->
        async_sink_delivery(cfg, sink, event)
    end)

    :ok
  end

  # P5: :jsonl / :accumulator run off the telemetry handler, in the same
  # (bounded) Task.Supervisor as :http. A saturated or absent supervisor sheds
  # the delivery with a rate-limited warning, counter increment, and telemetry
  # event; the handler never raises.
  defp async_sink_delivery(cfg, sink, event) do
    case start_delivery_task(cfg, fn -> deliver_sink(cfg, sink, event) end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        endpoint = sink_endpoint(sink)

        rate_limited_warning(
          fn -> "OCEL sink #{endpoint} shed: #{inspect(Redact.error_summary(reason))}" end,
          cfg.log_interval_ms
        )

        record_shed(endpoint, reason)
    end
  end

  defp deliver_sink(cfg, sink, event) do
    endpoint = sink_endpoint(sink)
    started = System.monotonic_time()

    outcome = OcelConsumer.protect(fn -> AshA2A.Telemetry.OcelSink.deliver(sink, event) end)

    duration = System.monotonic_time() - started

    case outcome do
      {:ok, :ok} ->
        delivered(endpoint, duration)

      {:ok, {:error, reason}} ->
        failed(cfg, endpoint, duration, nil, transport_reason(reason), fn ->
          "OCEL sink #{endpoint} failed: #{inspect(Redact.error_summary(reason))}"
        end)

      {:raised, error} ->
        failed(cfg, endpoint, duration, nil, :raised, fn ->
          "unexpected error in OCEL sink #{endpoint}: " <>
            inspect(raised_summary(error))
        end)

      {:caught, kind, reason} ->
        failed(cfg, endpoint, duration, nil, :caught, fn ->
          "unexpected #{kind} in OCEL sink #{endpoint}: " <>
            inspect(raised_summary({kind, reason}))
        end)
    end
  end

  defp sink_endpoint(:jsonl), do: "sink:jsonl"
  defp sink_endpoint({:jsonl, _path}), do: "sink:jsonl"
  defp sink_endpoint(sink) when is_atom(sink), do: "sink:#{sink}"
  defp sink_endpoint(other), do: "sink:#{AshA2A.Telemetry.Redact.term_shape(other)}"

  @doc """
  Total events delivered to the forwarder that matched no clause (catch-all).
  Each emits `[:ash_a2a, :ocel, :ignored]`.
  """
  @spec ignored_count() :: non_neg_integer()
  def ignored_count, do: read_counter(@ignored_ix)

  defp count_ignored do
    :counters.add(counters(), @ignored_ix, 1)
    :telemetry.execute([:ash_a2a, :ocel, :ignored], %{count: 1}, %{})
    :ok
  end

  @doc """
  Boot-time check: logs one warning when no `:ocel_ingest_url` is configured
  (forwarding disabled). Returns `:ok` when configured, `:disabled` otherwise.
  """
  @spec warn_if_unconfigured() :: :ok | :disabled
  def warn_if_unconfigured do
    case ingest_url() do
      url when is_binary(url) and url != "" ->
        :ok

      _ ->
        Logger.warning(
          "AshA2A.Telemetry.OcelForwarder: no :ocel_ingest_url configured " <>
            "(set ASH_A2A_OCEL_INGEST_URL); OCEL events are NOT being forwarded"
        )

        :disabled
    end
  end

  @doc """
  Total subscribed events that could not be converted to an OCEL event
  (a receipt event with malformed metadata). Each emits
  `[:ash_a2a, :ocel, :unconvertible]`.
  """
  @spec unconvertible_count() :: non_neg_integer()
  def unconvertible_count, do: read_counter(@unconvertible_ix)

  defp count_unconvertible do
    :counters.add(counters(), @unconvertible_ix, 1)
    :telemetry.execute([:ash_a2a, :ocel, :unconvertible], %{count: 1}, %{})
    :ok
  end

  @doc "Configured OCEL ingest URL: `config :ash_a2a, :ocel_ingest_url` (default `nil` = forwarding disabled)."
  @spec ingest_url() :: String.t() | nil
  def ingest_url, do: Application.get_env(:ash_a2a, :ocel_ingest_url)

  defp async_post_event(cfg, url, event) do
    case start_delivery_task(cfg, fn -> post_event(cfg, url, event) end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        shed_event(url, reason)
        :ok
    end
  end

  defp start_delivery_task(cfg, fun) do
    # OBS-12: Task.Supervisor children do not inherit Logger metadata; carry
    # the dispatching process's correlation keys into the delivery task.
    logger_metadata = Logger.metadata()

    try do
      Task.Supervisor.start_child(cfg.supervisor, fn ->
        Logger.metadata(logger_metadata)
        fun.()
      end)
    rescue
      error -> {:error, {:task_supervisor_error, Redact.error_summary(error)}}
    catch
      kind, reason -> {:error, {:task_supervisor_exit, {kind, Redact.error_summary(reason)}}}
    end
  end

  @doc "Concurrent-POST ceiling: `config :ash_a2a, :ocel_max_in_flight` (default `256`)."
  @spec max_in_flight() :: pos_integer() | :infinity
  def max_in_flight, do: Application.get_env(:ash_a2a, :ocel_max_in_flight, 256)

  @doc "Forwarder HTTP timeout: `config :ash_a2a, :ocel_ingest_timeout_ms` (default `2_000`)."
  @spec ingest_timeout_ms() :: non_neg_integer()
  def ingest_timeout_ms, do: Application.get_env(:ash_a2a, :ocel_ingest_timeout_ms, 2_000)

  @doc "Body-logging switch: `config :ash_a2a, :ocel_log_body` (default `false`)."
  @spec log_body?() :: boolean()
  def log_body?, do: Application.get_env(:ash_a2a, :ocel_log_body, false) == true

  @doc "Warning-throttle interval: `config :ash_a2a, :ocel_log_interval_ms` (default `60_000`)."
  @spec log_interval_ms() :: non_neg_integer()
  def log_interval_ms, do: Application.get_env(:ash_a2a, :ocel_log_interval_ms, 60_000)

  @doc "Forwarder task supervisor name: `config :ash_a2a, :ocel_task_supervisor` (default `AshA2A.Telemetry.TaskSupervisor`)."
  @spec task_supervisor() :: atom() | pid()
  def task_supervisor,
    do: Application.get_env(:ash_a2a, :ocel_task_supervisor, AshA2A.Telemetry.TaskSupervisor)

  defp shed_event(url, reason) do
    record_shed(AshA2A.Telemetry.Redact.endpoint(url), reason)
  end

  defp record_shed(endpoint, reason) do
    :counters.add(counters(), @shed_ix, 1)

    :telemetry.execute([:ash_a2a, :ocel, :shed], %{count: 1}, %{
      endpoint: endpoint,
      reason: reason
    })

    :ok
  end

  defp post_event(cfg, url, event) do
    endpoint = AshA2A.Telemetry.Redact.endpoint(url)
    started = System.monotonic_time()

    outcome =
      OcelConsumer.protect(fn ->
        case AshA2A.Egress.EndpointPolicy.admit(
               url,
               Keyword.merge([allow_userinfo: true], cfg.egress_policy)
             ) do
          {:ok, admitted} ->
            AshA2A.Egress.EndpointPolicy.request_options(admitted, "/ocel/events")
            |> Keyword.merge(json: http_payload(event), receive_timeout: cfg.timeout_ms)
            |> Req.post()

          {:error, code, _detail} ->
            {:refused, code}
        end
      end)

    duration = System.monotonic_time() - started
    account(cfg, outcome, endpoint, duration)
  end

  @doc """
  The exact JSON body `post_event/3` POSTs for one OCEL event: the beam4pm
  `POST /ocel/events` batch shape `%{"events" => [event]}` -- one event per
  body, so the 10 000-event batch cap is never reachable -- plus a top-level
  `"objects"` list when the event carries referenced `"objects"`.

  Events carrying referenced "objects" post them alongside; legacy events
  (no "objects" key) keep the exact `%{"events" => [event]}` body.
  """
  @spec http_payload(map()) :: %{
          required(binary()) => term(),
          optional(binary()) => term()
        }
  def http_payload(%{"objects" => [_ | _] = objects} = event),
    do: %{"events" => [Map.delete(event, "objects")], "objects" => objects}

  def http_payload(event), do: %{"events" => [Map.delete(event, "objects")]}

  defp account(cfg, {:ok, {:refused, code}}, endpoint, duration) do
    failed(cfg, endpoint, duration, nil, code, fn ->
      "OCEL egress to #{endpoint} refused by endpoint policy: #{code}"
    end)
  end

  defp account(_cfg, {:ok, {:ok, %Req.Response{status: status}}}, endpoint, duration)
       when status in 200..299 do
    delivered(endpoint, duration)
  end

  defp account(cfg, {:ok, {:ok, %Req.Response{status: status, body: body}}}, endpoint, duration) do
    failed(cfg, endpoint, duration, status, :non_2xx, fn ->
      "ingest at #{endpoint} returned non-2xx status #{status}#{body_excerpt(cfg, body)}"
    end)
  end

  defp account(cfg, {:ok, {:error, reason}}, endpoint, duration) do
    code = transport_reason(reason)

    failed(cfg, endpoint, duration, nil, code, fn ->
      "failed to forward OCEL event to #{endpoint}: #{code}"
    end)
  end

  defp account(cfg, {:raised, error}, endpoint, duration) do
    failed(cfg, endpoint, duration, nil, :raised, fn ->
      "unexpected error forwarding OCEL event to #{endpoint}: " <>
        inspect(raised_summary(error))
    end)
  end

  defp account(cfg, {:caught, kind, reason}, endpoint, duration) do
    failed(cfg, endpoint, duration, nil, :caught, fn ->
      "unexpected #{kind} forwarding OCEL event to #{endpoint}: " <>
        inspect(raised_summary({kind, reason}))
    end)
  end

  defp raised_summary({kind, reason}) when is_atom(kind), do: {kind, raised_summary(reason)}

  defp raised_summary(%{kind: _} = summary)
       when map_size(summary) <= 2 and not is_map_key(summary, :__exception__) do
    if Enum.all?(summary, fn {k, v} -> k in [:kind, :exception, :shape] and is_atom(v) end) do
      summary
    else
      Redact.error_summary(summary)
    end
  end

  defp raised_summary(error), do: Redact.error_summary(error)

  defp delivered(endpoint, duration) do
    :counters.add(counters(), @delivered_ix, 1)

    :telemetry.execute([:ash_a2a, :ocel, :delivered], %{duration: duration}, %{endpoint: endpoint})

    :ok
  end

  defp failed(cfg, endpoint, duration, status, reason, message_fun) do
    :counters.add(counters(), @failed_ix, 1)

    # Log (or count as suppressed) BEFORE announcing :failed, so an observer
    # of the event sees the warning accounting already complete.
    rate_limited_warning(message_fun, cfg.log_interval_ms)

    :telemetry.execute([:ash_a2a, :ocel, :failed], %{duration: duration}, %{
      endpoint: endpoint,
      status: status,
      reason: reason
    })

    :ok
  end

  # `Req.TransportError`/`Mint` reasons are atoms such as `:econnrefused` or
  # `:timeout`; anything else is reduced to its summary kind.
  defp transport_reason(%{reason: reason}) when is_atom(reason), do: reason
  defp transport_reason(reason), do: AshA2A.Telemetry.Redact.error_summary(reason).kind

  defp body_excerpt(cfg, body) do
    if cfg.log_body? do
      text = if is_binary(body), do: body, else: inspect(body, limit: 20)
      ": " <> binary_part(text, 0, min(byte_size(text), 200))
    else
      ""
    end
  end

  @doc false
  # At most one warning per `:ocel_log_interval_ms`; the count of warnings
  # suppressed in between is reported on the next emitted one. Uses a
  # single-slot `:atomics` reference initialized once so rate-limiting is
  # lock-free and never mutates `:persistent_term` on the failure hot path.
  @spec rate_limited_warning((-> String.t()), non_neg_integer()) :: :ok
  def rate_limited_warning(message_fun, interval \\ log_interval_ms()) do
    now = System.monotonic_time(:millisecond)
    {ref, atomic} = state()
    last = :atomics.get(atomic, 1)

    if (last == @never_warned or now - last >= interval) and
         :atomics.compare_exchange(atomic, 1, last, now) == :ok do
      suppressed = :counters.get(ref, @suppressed_ix)
      :counters.sub(ref, @suppressed_ix, suppressed)

      suffix =
        if suppressed > 0, do: " (#{suppressed} similar warnings suppressed)", else: ""

      Logger.warning("AshA2A.Telemetry.OcelForwarder: " <> message_fun.() <> suffix)
    else
      :counters.add(ref, @suppressed_ix, 1)
    end

    :ok
  end

  defp post_receipt(cfg, url, receipt) do
    case safe_receipt_event(cfg, receipt) do
      {:ok, event} -> async_post_event(cfg, url, event)
      :error -> count_unconvertible()
    end
  end

  defp safe_receipt_event(cfg, receipt) do
    case OcelConsumer.protect(fn -> receipt_event(cfg, receipt) end) do
      {:ok, event} ->
        {:ok, event}

      {:raised, error} ->
        Logger.warning(
          "AshA2A.Telemetry.OcelForwarder: OCEL receipt conversion failed " <>
            "(#{inspect(Redact.error_summary(error))})"
        )

        :error

      {:caught, kind, reason} ->
        Logger.warning(
          "AshA2A.Telemetry.OcelForwarder: OCEL receipt conversion exited " <>
            "(#{inspect({kind, Redact.error_summary(reason)})})"
        )

        :error
    end
  end

  defp receipt_event(cfg, receipt) do
    event = AshA2A.SemanticProjection.ocel_event(receipt)

    case take_pending_dispatch(cfg, receipt) do
      {measurements, metadata} ->
        event
        |> Map.update!(
          "attributes",
          &Map.merge(&1, DispatchEvent.stop_attributes(measurements, metadata))
        )
        |> Map.put("relationships", DispatchEvent.relationships(metadata))

      nil ->
        event
    end
  end

  # The stashed dispatch span is consumed only when it is FRESH (younger than
  # `pending_dispatch_ttl_ms/0`) and, when both sides name a command, belongs
  # to this receipt's command. A stale or foreign stash (a dispatch that never
  # reached a receipt commit) is discarded, never merged into an unrelated
  # receipt.
  defp take_pending_dispatch(cfg, receipt) do
    case Process.delete(@pending_key) do
      {measurements, metadata, stashed_at} ->
        fresh? = System.monotonic_time(:millisecond) - stashed_at <= cfg.ttl_ms

        if fresh? and same_command?(metadata, receipt),
          do: {measurements, metadata},
          else: nil

      _ ->
        nil
    end
  end

  defp same_command?(%{command_id: dispatch_cmd}, %AshA2A.Receipt{command_id: receipt_cmd}) do
    case {command_value(receipt_cmd), command_value(dispatch_cmd)} do
      {v, v} when not is_nil(v) and v != "" -> true
      _ -> false
    end
  end

  defp same_command?(_metadata, _receipt), do: true

  # Dispatch metadata carries the bare command id string; receipts carry an
  # `%AshA2A.Identity{}`.
  # Both sides are reduced to the bare value: an `Identity.external/1` form
  # (`"command:<id>"`) on either side must still match the bare id, otherwise
  # the dispatch span is discarded and `skill_name` never reaches the receipt
  # event.
  defp command_value(%AshA2A.Identity{value: value}), do: value
  defp command_value("command:" <> value), do: value
  defp command_value(value), do: value

  @doc "Max age of a stashed CommandBus dispatch span: `config :ash_a2a, :ocel_pending_dispatch_ttl_ms` (default `5_000`)."
  @spec pending_dispatch_ttl_ms() :: non_neg_integer()
  def pending_dispatch_ttl_ms,
    do: Application.get_env(:ash_a2a, :ocel_pending_dispatch_ttl_ms, 5_000)

  # SSRF policy for the ingest URL (CWE-918). Strict by default (https, public
  # addresses only). Override with `config :ash_a2a, :ocel_egress_policy,
  # allow_http: true, allow_cidrs: [...]` for a trusted internal collector.
  # Under Mix env :test the default admits loopback http so the suite's local
  # ingest listeners work; the egress court sets the policy explicitly.
  @default_egress_policy if Mix.env() == :test,
                           do: [allow_http: true, allow_cidrs: ["127.0.0.0/8", "::1/128"]],
                           else: []

  defp egress_policy do
    case Application.fetch_env(:ash_a2a, :ocel_egress_policy) do
      {:ok, policy} when is_list(policy) -> policy
      _ -> @default_egress_policy
    end
  end
end
