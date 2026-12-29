# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.FinOps.BudgetStore do
  @moduledoc """
  ETS-backed hard budget ceilings for `ash_a2a` FinOps (ARD v26.10.4 §3.5,
  PRD FR-05.2).

  Tracks real-time token/compute consumption partitioned by
  `budget_account_id` inside fixed billing windows, against a configured
  hard ceiling per account. Storage is a `:protected` `:ets` set owned by a
  minimal GenServer; **reservations are serialized through that owner**
  so a check-and-reserve is one atomic transition: the cumulative
  consumption recorded for a window never exceeds the ceiling, and every
  `record/3` verdict (admit/refuse) is exact -- no request is admitted
  past the hard ceiling, and a refused request leaves consumption
  untouched (chargeback data is never inflated by a refusal).

  Why not a lock-free `:ets.update_counter` threshold increment: on OTP
  26+ the `{pos, incr, threshold, set_value}` op *saturates silently*
  (returns the ceiling and overwrites the counter) instead of raising,
  so a breach is indistinguishable from an exact fit at 100% quota
  without a racy pre-read. Exact verdicts need check-and-reserve to be
  atomic, and atomic check-and-reserve needs a serializer. The table
  is `:protected` -- only the owner process writes, while chargeback readers
  (`usage/2`, `total/2`, telemetry subscribers) read directly and never
  serialize behind the writer.

  Billing windows are fixed buckets: usage is keyed
  `{:usage, account_id, window_ms, bucket}` with `bucket = div(now_ms, window_ms)`,
  so a window rotation is implicit in the clock -- no timer process, no
  reset storm. Lifetime consumption across all windows is readable via
  `total/2`.

  ## Usage

      {:ok, store} = AshA2A.FinOps.BudgetStore.start_link(
        budgets: [{"cc-prod-invoice", ceiling: 1_000_000}]
      )

      AshA2A.FinOps.BudgetStore.record(store, "cc-prod-invoice", 900)
      #=> {:ok, %{consumed: 900, ceiling: 1_000_000, ...}}

      AshA2A.FinOps.BudgetStore.record(store, "cc-prod-invoice", 900)
      #=> {:error, %{code: :budget_exceeded, detail: %{...}}}

  The refusal shape is the CommandBus `%{code: ..., detail: ...}` shape,
  liftable into the S42 taxonomy via `AshA2A.Semantic.Refusal.from_error/2`
  (`:budget_exceeded` -> `:refused_bounds` -- the PRD's
  `:REFUSED_BUDGET_EXCEEDED`; `:missing_evidence` -> `:refused_provenance`).
  """

  use GenServer

  @default_window_ms 3_600_000
  @default_retention_windows 1

  @enforce_keys [:table]
  defstruct [:table, retention_windows: @default_retention_windows, last_prune_ms: nil, prune_interval_ms: nil]

  defguardp valid_account_id?(account_id)
            when (is_binary(account_id) and byte_size(account_id) > 0) or
                   (is_atom(account_id) and not is_nil(account_id) and not is_boolean(account_id))

  @typedoc "The store handle: any `GenServer.server()` reference."
  @type store :: GenServer.server()
  @type account_id :: String.t() | atom()
  @type record_ok :: %{
          required(:consumed) => non_neg_integer(),
          required(:ceiling) => pos_integer(),
          required(:window_started_at) => integer(),
          required(:window_ms) => pos_integer()
        }
  @type record_error :: %{
          required(:code) => :budget_exceeded | :missing_evidence,
          required(:detail) => map()
        }

  # -- supervision --

  @doc """
  Starts a store owning a public ETS table. Opts:

    * `:name` -- GenServer registration name (default `__MODULE__`).
    * `:budgets` -- initial budgets, `[{account_id, [ceiling: n, window_ms: n]}]`.
    * `:retention_windows` -- non-negative integer prior windows retained alongside
      the current window before archiving into `{:archived_total, account_id}` (default `1`).
  """
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) do
    validate_keyword_opts!(opts, "start_link opts")
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Supervisor child spec. The child id includes the `:name` so several
  stores (one per billing domain) can share a supervision tree.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.get(opts, :name, __MODULE__)},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @doc """
  A standalone store for tests and embedded use: starts an unregistered
  owner process linked to the caller and returns the pid as the handle.
  """
  @spec new(keyword()) :: pid()
  def new(opts \\ []) do
    validate_keyword_opts!(opts, "new opts")
    {:ok, pid} = GenServer.start_link(__MODULE__, opts)
    pid
  end

  # -- budget configuration --

  @doc """
  Configures (or reconfigures) the hard `ceiling` for `account_id`.

  Reconfiguration takes effect on the next reservation; consumption
  already recorded is kept. Returns `{:error, :window_change_with_active_usage}`
  if `window_ms` is changed while the account has active usage in the current
  window. Raises `ArgumentError` on a non-positive or non-integer
  ceiling/window -- programmer error, not a runtime refusal.
  """
  @spec set_budget(store(), account_id(), pos_integer(), keyword()) ::
          :ok | {:error, :window_change_with_active_usage}
  def set_budget(store, account_id, ceiling, opts \\ []) do
    unless valid_account_id?(account_id) do
      raise ArgumentError,
            "account_id must be a non-empty binary or non-boolean non-nil atom, got: #{describe_type(account_id)}"
    end

    unless is_integer(ceiling) and ceiling > 0 do
      raise ArgumentError, "ceiling must be a positive integer, got: #{describe_type(ceiling)}"
    end

    validate_keyword_opts!(opts, "set_budget opts")

    window_ms = Keyword.get(opts, :window_ms, @default_window_ms)

    unless is_integer(window_ms) and window_ms > 0 do
      raise ArgumentError,
            "window_ms must be a positive integer, got: #{describe_type(window_ms)}"
    end

    GenServer.call(store, {:set_budget, account_id, ceiling, window_ms})
  end

  @doc "The configured hard ceiling for `account_id`, if any."
  @spec ceiling(store(), account_id()) :: {:ok, pos_integer()} | :error
  def ceiling(store, account_id) do
    case :ets.lookup(table(store), {:budget, account_id}) do
      [{{:budget, ^account_id}, {ceiling, _window_ms}}]
      when is_integer(ceiling) and ceiling > 0 ->
        {:ok, ceiling}

      _ ->
        :error
    end
  end

  @doc """
  Current-window consumption for `account_id` (`0` for an unconfigured
  account -- reads never refuse).
  """
  @spec usage(store(), account_id()) :: non_neg_integer()
  def usage(store, account_id) do
    table = table(store)

    case :ets.lookup(table, {:budget, account_id}) do
      [{{:budget, ^account_id}, {_ceiling, window_ms}}]
      when is_integer(window_ms) and window_ms > 0 ->
        bucket_usage(
          table,
          account_id,
          window_ms,
          current_bucket(System.system_time(:millisecond), window_ms)
        )

      _ ->
        0
    end
  end

  @doc "Lifetime consumption for `account_id` across all billing windows."
  @spec total(store(), account_id()) :: non_neg_integer()
  def total(store, account_id) do
    GenServer.call(store, {:total, account_id})
  end

  @doc """
  Archives expired usage buckets into `{:archived_total, account_id}` and
  deletes their `{:usage, ...}` rows, retaining the current bucket plus
  `retention_windows` prior buckets (default `1`).

  Opts:
    * `:now_ms` (or `:now`) -- non-negative integer timestamp in ms (defaults
      to current system time).
    * `:retention_windows` -- non-negative integer prior windows to retain
      alongside the current window (defaults to the store's configured
      `:retention_windows`, `1`).
  """
  @spec prune(store(), keyword() | non_neg_integer()) :: :ok
  def prune(store, opts \\ [])

  def prune(store, now_ms) when is_integer(now_ms) and now_ms >= 0 do
    prune(store, now_ms: now_ms)
  end

  def prune(store, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      validate_prune_opts!(opts)
      GenServer.call(store, {:prune, opts})
    else
      raise ArgumentError, "prune opts must be a keyword list, got: #{describe_type(opts)}"
    end
  end

  def prune(_store, invalid) do
    raise ArgumentError,
          "prune opts must be a keyword list or non-negative integer timestamp, got: #{describe_type(invalid)}"
  end

  # -- reservation --

  @doc """
  Atomically checks `amount` against the account's hard ceiling and, when
  the window's cumulative consumption would stay within it, records the
  reservation. Verdicts are exact and ordering is total (all reservations
  serialize through the owner).

  Returns `{:ok, record_ok()}` on admission, `{:error, record_error()}`
  on breach (code `:budget_exceeded`) or an unconfigured account
  (code `:missing_evidence` -- fail-closed: no ceiling is not unlimited).
  """
  @spec record(store(), account_id(), non_neg_integer()) ::
          {:ok, record_ok()}
          | {:error, record_error() | :invalid_amount | :invalid_account_id}
  def record(store, account_id, amount)
      when valid_account_id?(account_id) and is_integer(amount) and amount >= 0 do
    GenServer.call(store, {:record, account_id, amount})
  end

  def record(_store, account_id, _amount) when not valid_account_id?(account_id) do
    {:error, :invalid_account_id}
  end

  def record(_store, _account_id, _amount) do
    {:error, :invalid_amount}
  end

  @doc """
  Unconditionally records non-negative post-dispatch actual consumption delta
  for `account_id` in the target billing window.

  Rejects negative or non-integer deltas with `{:error, :invalid_delta}` and
  invalid account IDs with `{:error, :invalid_account_id}` without modifying
  consumption, and skips the ETS write when `delta == 0`.

  Opts:
    * `:window_started_at` -- non-negative integer window start timestamp in ms
      used to attribute `delta` to `bucket = div(window_started_at, target_window_ms)`
      (falls back to current time when omitted).
    * `:window_ms` -- positive integer window size in ms (falls back to the
      account's configured `window_ms` when omitted).

  If the target bucket is older than the retention horizon, `delta` is folded
  into `{:archived_total, account_id}` instead of resurrecting an expired
  `{:usage, ...}` row. For `delta > 0`, applies the update first so chargeback
  reflects true consumption, then returns `{:ok, record_ok()}` when within
  ceiling or `{:error, %{code: :budget_exceeded, ...}}` after recording if the
  recorded total exceeds the configured ceiling.
  """
  @spec record_actual(store(), account_id(), integer(), keyword()) ::
          {:ok, record_ok()}
          | {:error,
             record_error()
             | :invalid_delta
             | :invalid_account_id
             | :invalid_opts
             | :invalid_window_started_at
             | :invalid_window_ms}
  def record_actual(store, account_id, delta, opts \\ [])

  def record_actual(store, account_id, delta, opts)
      when valid_account_id?(account_id) and is_integer(delta) and delta >= 0 and is_list(opts) do
    with :ok <- validate_record_actual_opts(opts) do
      GenServer.call(store, {:record_actual, account_id, delta, opts})
    end
  end

  def record_actual(_store, account_id, _delta, _opts)
      when not valid_account_id?(account_id) do
    {:error, :invalid_account_id}
  end

  def record_actual(_store, _account_id, delta, _opts)
      when not is_integer(delta) or delta < 0 do
    {:error, :invalid_delta}
  end

  def record_actual(_store, _account_id, _delta, _opts) do
    {:error, :invalid_opts}
  end

  # -- GenServer --

  @impl true
  def init(opts) do
    retention_windows = Keyword.get(opts, :retention_windows, @default_retention_windows)

    if is_integer(retention_windows) and retention_windows >= 0 do
      case validate_budgets(Keyword.get(opts, :budgets, [])) do
        {:ok, validated_budgets} ->
          table =
            :ets.new(:finops_budget_store, [
              :protected,
              :set,
              read_concurrency: true,
              write_concurrency: true
            ])

          prune_interval_ms =
            Enum.reduce(validated_budgets, nil, fn {account_id, ceiling, window_ms}, acc ->
              do_set_budget(table, account_id, ceiling, window_ms)
              merge_prune_interval(acc, window_ms)
            end)

          {:ok,
           %__MODULE__{
             table: table,
             retention_windows: retention_windows,
             prune_interval_ms: prune_interval_ms
           }}

        {:error, reason} ->
          {:stop, {:invalid_budget_config, reason}}
      end
    else
      {:stop,
       {:invalid_budget_config,
        %{
          field: :retention_windows,
          value: retention_windows,
          reason: "retention_windows must be a non-negative integer"
        }}}
    end
  end

  @impl true
  def handle_call(
        {:set_budget, account_id, ceiling, window_ms},
        _from,
        %__MODULE__{table: table} = state
      )
      when valid_account_id?(account_id) and is_integer(ceiling) and ceiling > 0 and
             is_integer(window_ms) and window_ms > 0 do
    case do_set_budget(table, account_id, ceiling, window_ms) do
      :ok ->
        next_interval = merge_prune_interval(state.prune_interval_ms, window_ms)
        {:reply, :ok, %{state | prune_interval_ms: next_interval}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:set_budget, account_id, ceiling, window_ms}, _from, state) do
    {:reply,
     {:error,
      {:invalid_budget_config,
       %{budget_account_id: account_id, ceiling: ceiling, window_ms: window_ms}}}, state}
  end

  def handle_call({:record, account_id, amount}, _from, %__MODULE__{} = state)
      when valid_account_id?(account_id) and is_integer(amount) and amount >= 0 do
    now = System.system_time(:millisecond)
    state = maybe_prune(state, now)
    {:reply, do_record(state.table, account_id, amount, now), state}
  end

  def handle_call({:record, account_id, _amount}, _from, state)
      when not valid_account_id?(account_id) do
    {:reply, {:error, :invalid_account_id}, state}
  end

  def handle_call({:record, _account_id, _amount}, _from, state) do
    {:reply, {:error, :invalid_amount}, state}
  end

  def handle_call({:record_actual, account_id, delta}, from, state) do
    handle_call({:record_actual, account_id, delta, []}, from, state)
  end

  def handle_call({:record_actual, account_id, delta, opts}, _from, %__MODULE__{} = state)
      when valid_account_id?(account_id) and is_integer(delta) and delta >= 0 and is_list(opts) do
    case validate_record_actual_opts(opts) do
      :ok ->
        now = System.system_time(:millisecond)
        state = maybe_prune(state, now)

        reply =
          do_record_actual(
            state.table,
            account_id,
            delta,
            now,
            opts,
            state.retention_windows
          )

        {:reply, reply, state}

      {:error, _reason} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:record_actual, account_id, _delta, _opts}, _from, state)
      when not valid_account_id?(account_id) do
    {:reply, {:error, :invalid_account_id}, state}
  end

  def handle_call({:record_actual, _account_id, delta, _opts}, _from, state)
      when not is_integer(delta) or delta < 0 do
    {:reply, {:error, :invalid_delta}, state}
  end

  def handle_call({:record_actual, _account_id, _delta, _opts}, _from, state) do
    {:reply, {:error, :invalid_opts}, state}
  end

  def handle_call({:prune, opts}, _from, %__MODULE__{table: table} = state) do
    explicit_now? = Keyword.has_key?(opts, :now_ms) or Keyword.has_key?(opts, :now)

    now_ms =
      Keyword.get(opts, :now_ms, Keyword.get(opts, :now, System.system_time(:millisecond)))

    retention_windows = Keyword.get(opts, :retention_windows, state.retention_windows)
    :ok = prune_expired(table, now_ms, retention_windows)

    next_state =
      if explicit_now? do
        state
      else
        %{state | last_prune_ms: now_ms}
      end

    {:reply, :ok, next_state}
  end

  def handle_call({:total, account_id}, _from, %__MODULE__{table: table} = state) do
    {:reply, do_total(table, account_id), state}
  end

  def handle_call(:table, _from, %__MODULE__{table: table} = state), do: {:reply, table, state}

  # -- internals --

  defp validate_budgets(budgets) when is_list(budgets) do
    Enum.reduce_while(budgets, {:ok, []}, fn entry, {:ok, acc} ->
      case validate_budget_entry(entry) do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, validated} -> {:ok, Enum.reverse(validated)}
      {:error, _} = err -> err
    end
  end

  defp validate_budgets(invalid) do
    {:error, %{value: invalid, reason: "budgets must be a list"}}
  end

  defp validate_budget_entry({account_id, conf}) do
    cond do
      not valid_account_id?(account_id) ->
        {:error,
         %{
           budget_account_id: account_id,
           field: :budget_account_id,
           value: account_id,
           reason: "account_id must be a non-empty binary or non-boolean non-nil atom"
         }}

      not Keyword.keyword?(conf) ->
        {:error,
         %{
           budget_account_id: account_id,
           value: conf,
           reason: "budget config must be a keyword list"
         }}

      true ->
        ceiling = Keyword.get(conf, :ceiling)
        window_ms = Keyword.get(conf, :window_ms, @default_window_ms)

        cond do
          not (is_integer(ceiling) and ceiling > 0) ->
            {:error,
             %{
               budget_account_id: account_id,
               field: :ceiling,
               value: ceiling,
               reason: "ceiling must be a positive integer"
             }}

          not (is_integer(window_ms) and window_ms > 0) ->
            {:error,
             %{
               budget_account_id: account_id,
               field: :window_ms,
               value: window_ms,
               reason: "window_ms must be a positive integer"
             }}

          true ->
            {:ok, {account_id, ceiling, window_ms}}
        end
    end
  end

  defp validate_budget_entry(entry) do
    {:error, %{value: entry, reason: "budget entry must be a {account_id, keyword} tuple"}}
  end

  defp do_set_budget(table, account_id, ceiling, window_ms)
       when valid_account_id?(account_id) and is_integer(ceiling) and ceiling > 0 and
              is_integer(window_ms) and window_ms > 0 do
    case :ets.lookup(table, {:budget, account_id}) do
      [{{:budget, ^account_id}, {_old_ceiling, old_window_ms}}]
      when is_integer(old_window_ms) and old_window_ms > 0 and old_window_ms != window_ms ->
        bucket = current_bucket(System.system_time(:millisecond), old_window_ms)
        active_usage = bucket_usage(table, account_id, old_window_ms, bucket)

        if is_integer(active_usage) and active_usage > 0 do
          {:error, :window_change_with_active_usage}
        else
          :ets.insert(table, {{:budget, account_id}, {ceiling, window_ms}})
          :ok
        end

      _ ->
        :ets.insert(table, {{:budget, account_id}, {ceiling, window_ms}})
        :ok
    end
  end

  defp do_record(table, account_id, amount, now)
       when valid_account_id?(account_id) and is_integer(amount) and amount >= 0 do
    with {:ok, ceiling, window_ms} <- lookup_budget(table, account_id) do
      bucket = current_bucket(now, window_ms)
      key = {:usage, account_id, window_ms, bucket}
      current = current_window_usage(table, key)

      if current >= ceiling or current + amount > ceiling do
        budget_exceeded(account_id, amount, current, ceiling, bucket, window_ms)
      else
        consumed = :ets.update_counter(table, key, amount, {key, 0})
        record_ok(consumed, ceiling, bucket, window_ms)
      end
    end
  end

  defp do_record(_table, account_id, _amount, _now) when not valid_account_id?(account_id) do
    {:error, :invalid_account_id}
  end

  defp do_record(_table, _account_id, _amount, _now) do
    {:error, :invalid_amount}
  end

  defp do_record_actual(
         table,
         account_id,
         delta,
         now,
         opts,
         retention_windows
       )
       when valid_account_id?(account_id) and is_integer(delta) and delta >= 0 do
    with {:ok, ceiling, configured_window_ms} <- lookup_budget(table, account_id) do
      target_window_ms = Keyword.get(opts, :window_ms, configured_window_ms)

      bucket =
        case Keyword.fetch(opts, :window_started_at) do
          {:ok, window_started_at} -> div(window_started_at, target_window_ms)
          :error -> current_bucket(now, target_window_ms)
        end

      retention_horizon = current_bucket(now, target_window_ms) - retention_windows

      if bucket < retention_horizon do
        if delta > 0 do
          archived_key = {:archived_total, account_id}
          :ets.update_counter(table, archived_key, delta, {archived_key, 0})
        end

        if delta > ceiling do
          budget_exceeded(account_id, delta, delta, ceiling, bucket, target_window_ms)
        else
          record_ok(delta, ceiling, bucket, target_window_ms)
        end
      else
        key = {:usage, account_id, target_window_ms, bucket}

        consumed =
          if delta == 0 do
            current_window_usage(table, key)
          else
            :ets.update_counter(table, key, delta, {key, 0})
          end

        if consumed > ceiling do
          budget_exceeded(account_id, delta, consumed, ceiling, bucket, target_window_ms)
        else
          record_ok(consumed, ceiling, bucket, target_window_ms)
        end
      end
    end
  end

  defp do_record_actual(_table, account_id, _delta, _now, _opts, _retention_windows)
       when not valid_account_id?(account_id) do
    {:error, :invalid_account_id}
  end

  defp do_record_actual(_table, _account_id, _delta, _now, _opts, _retention_windows) do
    {:error, :invalid_delta}
  end

  defp prune_expired(table, opts_or_now, retention_windows \\ @default_retention_windows)

  defp prune_expired(table, opts, default_retention_windows) when is_list(opts) do
    now_ms =
      Keyword.get(opts, :now_ms, Keyword.get(opts, :now, System.system_time(:millisecond)))

    retention_windows = Keyword.get(opts, :retention_windows, default_retention_windows)
    prune_expired(table, now_ms, retention_windows)
  end

  defp prune_expired(table, now_ms, retention_windows)
       when is_integer(now_ms) and now_ms >= 0 and is_integer(retention_windows) and
              retention_windows >= 0 do
    table
    |> :ets.match_object({{:usage, :_, :_, :_}, :_})
    |> Enum.each(fn
      {{:usage, acct, row_window_ms, row_bucket} = key, n}
      when is_integer(row_window_ms) and row_window_ms > 0 and is_integer(row_bucket) ->
        horizon = current_bucket(now_ms, row_window_ms) - retention_windows

        if row_bucket < horizon do
          if is_integer(n) and n > 0 do
            archived_key = {:archived_total, acct}
            :ets.update_counter(table, archived_key, n, {archived_key, 0})
          end

          :ets.delete(table, key)
        end

      _other ->
        :ok
    end)

    :ok
  end

  defp maybe_prune(%__MODULE__{prune_interval_ms: nil} = state, _now), do: state

  defp maybe_prune(
         %__MODULE__{last_prune_ms: nil, table: table, retention_windows: retention_windows} =
           state,
         now
       ) do
    now_ms = max(now, 0)
    :ok = prune_expired(table, now_ms, retention_windows)
    %{state | last_prune_ms: now_ms}
  end

  defp maybe_prune(
         %__MODULE__{
           last_prune_ms: last_prune_ms,
           prune_interval_ms: interval_ms,
           table: table,
           retention_windows: retention_windows
         } = state,
         now
       ) do
    now_ms = max(now, 0)
    interval_ms = max(interval_ms, 1_000)

    if div(now_ms, interval_ms) != div(last_prune_ms, interval_ms) or
         now_ms - last_prune_ms >= 1_000 do
      :ok = prune_expired(table, now_ms, retention_windows)
      %{state | last_prune_ms: now_ms}
    else
      state
    end
  end

  defp merge_prune_interval(nil, window_ms), do: window_ms
  defp merge_prune_interval(current, window_ms), do: Integer.gcd(current, window_ms)

  defp validate_record_actual_opts(opts) do
    if Keyword.keyword?(opts) do
      with :ok <- validate_opt_non_neg_int(opts, :window_started_at, :invalid_window_started_at) do
        validate_opt_pos_int(opts, :window_ms, :invalid_window_ms)
      end
    else
      {:error, :invalid_opts}
    end
  end

  defp validate_opt_non_neg_int(opts, key, error_code) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, val} when is_integer(val) and val >= 0 -> :ok
      {:ok, _bad} -> {:error, error_code}
    end
  end

  defp validate_opt_pos_int(opts, key, error_code) do
    case Keyword.fetch(opts, key) do
      :error -> :ok
      {:ok, val} when is_integer(val) and val > 0 -> :ok
      {:ok, _bad} -> {:error, error_code}
    end
  end

  defp validate_prune_opts!(opts) do
    for key <- [:now_ms, :now, :retention_windows] do
      case Keyword.fetch(opts, key) do
        :error ->
          :ok

        {:ok, val} when is_integer(val) and val >= 0 ->
          :ok

        {:ok, bad} ->
          raise ArgumentError, "#{key} must be a non-negative integer, got: #{describe_type(bad)}"
      end
    end

    :ok
  end

  defp lookup_budget(table, account_id) do
    case :ets.lookup(table, {:budget, account_id}) do
      [{{:budget, ^account_id}, {ceiling, window_ms}}]
      when is_integer(ceiling) and ceiling > 0 and is_integer(window_ms) and window_ms > 0 ->
        {:ok, ceiling, window_ms}

      [] ->
        {:error,
         %{
           code: :missing_evidence,
           detail: %{budget_account_id: account_id, reason: "no hard ceiling configured"}
         }}

      _invalid ->
        {:error,
         %{
           code: :missing_evidence,
           detail: %{budget_account_id: account_id, reason: "invalid hard ceiling configured"}
         }}
    end
  end

  defp record_ok(consumed, ceiling, bucket, window_ms) do
    {:ok,
     %{
       consumed: consumed,
       ceiling: ceiling,
       window_started_at: bucket * window_ms,
       window_ms: window_ms
     }}
  end

  defp budget_exceeded(account_id, requested, consumed, ceiling, bucket, window_ms) do
    {:error,
     %{
       code: :budget_exceeded,
       detail: %{
         budget_account_id: account_id,
         requested: requested,
         consumed: consumed,
         ceiling: ceiling,
         window_started_at: bucket * window_ms
       }
     }}
  end

  defp current_window_usage(table, key) do
    case :ets.lookup(table, key) do
      [{^key, n}] when is_integer(n) -> n
      [] -> 0
    end
  end

  defp bucket_usage(table, account_id, window_ms, bucket) do
    key = {:usage, account_id, window_ms, bucket}

    case :ets.lookup(table, key) do
      [{^key, n}] when is_integer(n) -> n
      _ -> 0
    end
  end

  defp current_bucket(now, window_ms), do: div(now, window_ms)

  defp validate_keyword_opts!(opts, label) do
    unless is_list(opts) and Keyword.keyword?(opts) do
      raise ArgumentError, "#{label} must be a keyword list, got: #{describe_type(opts)}"
    end

    :ok
  end

  defp describe_type(nil), do: "nil"
  defp describe_type(val) when is_boolean(val), do: "boolean"
  defp describe_type(val) when is_atom(val), do: "atom"
  defp describe_type(val) when is_binary(val), do: "binary (byte_size=#{byte_size(val)})"
  defp describe_type(val) when is_integer(val), do: "integer"
  defp describe_type(val) when is_float(val), do: "float"
  defp describe_type(val) when is_list(val), do: "list"
  defp describe_type(val) when is_map(val), do: "map"
  defp describe_type(val) when is_tuple(val), do: "tuple"
  defp describe_type(val) when is_pid(val), do: "pid"
  defp describe_type(val) when is_reference(val), do: "reference"
  defp describe_type(val) when is_port(val), do: "port"
  defp describe_type(val) when is_function(val), do: "function"
  defp describe_type(val) when is_bitstring(val), do: "bitstring"
  defp describe_type(_other), do: "term"

  defp do_total(table, account_id) do
    archived =
      case :ets.lookup(table, {:archived_total, account_id}) do
        [{{:archived_total, ^account_id}, n}] when is_integer(n) -> n
        _ -> 0
      end

    active =
      table
      |> :ets.match_object({{:usage, :_, :_, :_}, :_})
      |> Enum.reduce(0, fn
        {{:usage, key_account_id, _window_ms, _bucket}, n}, acc
        when key_account_id === account_id and is_integer(n) ->
          acc + n

        _other, acc ->
          acc
      end)

    archived + active
  end

  defp table(store) do
    GenServer.call(store, :table)
  end
end
