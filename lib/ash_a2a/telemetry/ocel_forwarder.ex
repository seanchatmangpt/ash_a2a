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

  alias AshA2A.Telemetry.DispatchEvent

  @pending_key :ash_a2a_ocel_pending_dispatch
  @dispatch_handler_id {__MODULE__, :dispatch_stop}
  @receipt_handler_id {__MODULE__, :receipt_committed}
  @outboxed_handler_id {__MODULE__, :receipt_outboxed}
  @exception_handler_id {__MODULE__, :dispatch_exception}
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
    :ok = attach(@dispatch_handler_id, [:ash_a2a, :dispatch, :stop])
    :ok = attach(@exception_handler_id, [:ash_a2a, :dispatch, :exception])
    :ok = attach(@receipt_handler_id, [:ash_a2a, :receipt, :committed])
    :ok = attach(@outboxed_handler_id, [:ash_a2a, :receipt, :outboxed])
    :ok
  end

  @spec detach() :: :ok | {:error, :not_found}
  def detach do
    results = [
      :telemetry.detach(@dispatch_handler_id),
      :telemetry.detach(@exception_handler_id),
      :telemetry.detach(@receipt_handler_id),
      :telemetry.detach(@outboxed_handler_id)
    ]

    if :ok in results, do: :ok, else: {:error, :not_found}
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
        [:ash_a2a, :receipt, :committed],
        _measurements,
        %{receipt: %AshA2A.Receipt{} = receipt},
        _config
      ) do
    cfg = snapshot()

    case cfg.url do
      nil -> :ok
      url -> post_receipt(cfg, url, receipt)
    end
  end

  def handle_event(
        [:ash_a2a, :receipt, :outboxed],
        _measurements,
        %{receipt: %AshA2A.Receipt{} = receipt},
        _config
      ) do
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

  def handle_event(_event, _measurements, _metadata, _config), do: count_ignored()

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

  defp attach(handler_id, event) do
    case :telemetry.attach(handler_id, event, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc "Configured OCEL ingest URL: `config :ash_a2a, :ocel_ingest_url` (default `nil` = forwarding disabled)."
  @spec ingest_url() :: String.t() | nil
  def ingest_url, do: Application.get_env(:ash_a2a, :ocel_ingest_url)

  defp async_post_event(cfg, url, event) do
    # OBS-12: Task.Supervisor children do not inherit Logger metadata; carry
    # the dispatching process's correlation keys into the POST task.
    logger_metadata = Logger.metadata()

    result =
      try do
        Task.Supervisor.start_child(cfg.supervisor, fn ->
          Logger.metadata(logger_metadata)
          post_event(cfg, url, event)
        end)
      rescue
        error -> {:error, {:task_supervisor_error, error}}
      catch
        :exit, reason -> {:error, {:task_supervisor_exit, reason}}
      end

    case result do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        shed_event(url, reason)
        :ok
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
    :counters.add(counters(), @shed_ix, 1)

    :telemetry.execute([:ash_a2a, :ocel, :shed], %{count: 1}, %{
      endpoint: AshA2A.Telemetry.Redact.endpoint(url),
      reason: reason
    })

    :ok
  end

  defp post_event(cfg, url, event) do
    endpoint = AshA2A.Telemetry.Redact.endpoint(url)
    started = System.monotonic_time()

    outcome =
      try do
        case AshA2A.Egress.EndpointPolicy.admit(url, [allow_userinfo: true] ++ cfg.egress_policy) do
          {:ok, admitted} ->
            AshA2A.Egress.EndpointPolicy.request_options(admitted, "/ocel/events")
            |> Keyword.merge(json: %{"events" => [event]}, receive_timeout: cfg.timeout_ms)
            |> Req.post()

          {:error, code, _detail} ->
            {:refused, code}
        end
      rescue
        error -> {:raised, error}
      catch
        kind, _reason -> {:raised, kind}
      end

    duration = System.monotonic_time() - started
    account(cfg, outcome, endpoint, duration)
  end

  defp account(cfg, {:refused, code}, endpoint, duration) do
    failed(cfg, endpoint, duration, nil, code, fn ->
      "OCEL egress to #{endpoint} refused by endpoint policy: #{code}"
    end)
  end

  defp account(_cfg, {:ok, %Req.Response{status: status}}, endpoint, duration)
       when status in 200..299 do
    :counters.add(counters(), @delivered_ix, 1)

    :telemetry.execute([:ash_a2a, :ocel, :delivered], %{duration: duration}, %{endpoint: endpoint})

    :ok
  end

  defp account(cfg, {:ok, %Req.Response{status: status, body: body}}, endpoint, duration) do
    failed(cfg, endpoint, duration, status, :non_2xx, fn ->
      "ingest at #{endpoint} returned non-2xx status #{status}#{body_excerpt(cfg, body)}"
    end)
  end

  defp account(cfg, {:error, reason}, endpoint, duration) do
    code = transport_reason(reason)

    failed(cfg, endpoint, duration, nil, code, fn ->
      "failed to forward OCEL event to #{endpoint}: #{code}"
    end)
  end

  defp account(cfg, {:raised, error}, endpoint, duration) do
    failed(cfg, endpoint, duration, nil, :raised, fn ->
      "unexpected error forwarding OCEL event to #{endpoint}: " <>
        inspect(AshA2A.Telemetry.Redact.error_summary(error))
    end)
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
    {:ok, receipt_event(cfg, receipt)}
  rescue
    _ -> :error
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

  defp same_command?(%{command_id: dispatch_cmd}, %AshA2A.Receipt{command_id: receipt_cmd})
       when not is_nil(dispatch_cmd) and not is_nil(receipt_cmd) do
    command_value(receipt_cmd) == command_value(dispatch_cmd)
  end

  defp same_command?(_metadata, _receipt), do: true

  # Dispatch metadata carries the bare command id string; receipts carry an
  # `%AshA2A.Identity{}`.
  defp command_value(%AshA2A.Identity{value: value}), do: value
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
