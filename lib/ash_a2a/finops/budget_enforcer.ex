# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.FinOps.BudgetEnforcer do
  @moduledoc """
  The FR-05 pre-dispatch budget gate (PRD §4.5, ARD §3.5).

  `authorize/3` runs BEFORE dispatch and is the only thing standing
  between a wire request and downstream LLM spend:

    1. **Attribution (FR-05.1)** -- resolves the organizational
       `cost_center` and `budget_account_id` for the request: explicit
       request metadata first (`:cost_center` / `"cost_center"` /
       `"x-cost-center"` header forms, same three shapes for
       `budget_account_id`), then the configured defaults under
       `Application.get_env(:ash_a2a, :finops)`
       (`default_cost_center:` / `default_budget_account_id:`).
       Unresolvable attribution is a typed refusal (`:invalid_request`,
       S42 `:refused_structure`) -- never a silent default.
    2. **Hard-ceiling reservation (FR-05.2/05.3)** -- reserves the
       request's estimated token cost against the account's ceiling via
       `AshA2A.FinOps.BudgetStore.record/3`. A request that would push
       the billing window past 100% of quota is refused with
       `:budget_exceeded` (S42 `:refused_bounds`, the PRD's
       `:REFUSED_BUDGET_EXCEEDED`) **before any downstream execution** --
       the caller dispatches only on `{:ok, tag}`, so a breach consumes
       zero downstream LLM tokens. An account with no configured ceiling
       is also refused fail-closed (`:missing_evidence`,
       S42 `:refused_provenance`): no ceiling is not unlimited.
    3. **Chargeback tagging** -- on every verdict (admit or refuse) a
       `[:ash_a2a, :finops, :chargeback]` telemetry event fires carrying
       the billing metadata (`cost_center`, `budget_account_id`,
       `ceiling`, `window_started_at`, `admitted`, `code`) for FinOps
       chargeback ingestion (ARD §3.5: "Tags all outbound telemetry with
       billing metadata").

  `settle/3` records post-dispatch actual consumption: when the real
  token count exceeds the estimate reserved at authorization, the delta
  is charged to the same account/window (chargeback accuracy).

  The refusal shape is the CommandBus `%{code: ..., detail: ...}` shape,
  liftable via `AshA2A.Semantic.Refusal.from_error/2`.
  """

  @chargeback_event [:ash_a2a, :finops, :chargeback]
  @min_estimated_tokens 1

  @typedoc "Any request-ish term carrying metadata: a map (atom or string keys)."
  @type request :: map()

  alias AshA2A.FinOps.BudgetStore
  alias AshA2A.FinOps.Chargeback

  @doc "The chargeback telemetry event name."
  @spec chargeback_event() :: [:ash_a2a | :finops | :chargeback, ...]
  def chargeback_event, do: @chargeback_event

  @doc """
  Resolves attribution, reserves the estimated cost against the hard
  ceiling, and -- on admission -- returns the `AshA2A.FinOps.Chargeback`
  tag to carry on the dispatch. Refuses typed before any downstream
  effect on breach, unconfigured budget, or unresolvable attribution.

  Opts:

    * `:estimated_tokens` -- the server-configured minimum reservation floor
      (default `0`, clamped to at least `#{@min_estimated_tokens}` so 0-token
      reservations cannot bypass the pre-dispatch ceiling gate); untrusted
      request `:estimated_tokens` / `:tokens` metadata may raise the
      estimate (`max(server_est, client_est)`) but cannot lower it below
      this floor.
  """
  @spec authorize(BudgetStore.store(), request(), keyword()) ::
          {:ok, Chargeback.t()} | {:error, %{code: atom(), detail: term()}}
  def authorize(store, request, opts \\ []) do
    now = System.system_time(:millisecond)

    case resolve_attribution(request) do
      {:ok, {cost_center, budget_account_id}} ->
        case reserve(store, request, budget_account_id, opts) do
          {:ok, reservation} ->
            tag = %Chargeback{
              cost_center: cost_center,
              budget_account_id: budget_account_id,
              ceiling: reservation.ceiling,
              window_started_at: reservation.window_started_at,
              window_ms: reservation.window_ms,
              requested: reservation.requested,
              consumed: reservation.consumed
            }

            emit(tag, now, true, nil)
            {:ok, tag}

          {:error, refusal} ->
            emit_partial(refusal, now, false, cost_center)
            {:error, refusal}
        end

      {:error, refusal} ->
        emit_partial(refusal, now, false, nil)
        {:error, refusal}
    end
  end

  @doc """
  Records post-dispatch actual consumption. Charges only the delta above
  what `authorize/3` already reserved; returns the store's record result
  or `:ok` when the actual came in at or under the estimate.
  """
  @spec settle(BudgetStore.store(), Chargeback.t() | term(), term()) ::
          :ok | {:ok, map()} | {:error, map()}
  def settle(store, %Chargeback{} = tag, actual_tokens)
      when is_integer(actual_tokens) and actual_tokens >= 0 do
    now = System.system_time(:millisecond)
    reserved = if is_integer(tag.requested) and tag.requested >= 0, do: tag.requested, else: 0
    delta = actual_tokens - reserved

    if delta > 0 do
      window_opts = settlement_window_opts(tag)

      try do
        case BudgetStore.record_actual(store, tag.budget_account_id, delta, window_opts) do
          {:ok, settled} ->
            emit_settled(tag, settled, delta, actual_tokens, now)
            {:ok, settled}

          {:error, %{code: _} = refusal} ->
            emit_partial(refusal, now, false, tag.cost_center, tag.window_ms)
            {:error, refusal}

          {:error, reason} ->
            wrapped = %{
              code: :invalid_request,
              reason: reason,
              detail: %{
                budget_account_id: tag.budget_account_id,
                requested: delta,
                reason: reason
              }
            }

            emit_partial(wrapped, now, false, tag.cost_center, tag.window_ms)
            {:error, wrapped}
        end
      catch
        :exit, reason ->
          refusal = %{
            code: :missing_evidence,
            detail: %{
              budget_account_id: tag.budget_account_id,
              requested: delta,
              reason: :budget_store_unavailable,
              exit_reason: reason
            }
          }

          emit_partial(refusal, now, false, tag.cost_center, tag.window_ms)
          {:error, refusal}
      end
    else
      emit_settled(tag, %{}, delta, actual_tokens, now)
      :ok
    end
  end

  def settle(_store, %Chargeback{} = tag, actual_tokens) do
    now = System.system_time(:millisecond)

    refusal = %{
      code: :invalid_request,
      reason: :invalid_token_amount,
      value: actual_tokens,
      detail: %{
        budget_account_id: tag.budget_account_id,
        reason: :invalid_token_amount,
        value: actual_tokens
      }
    }

    emit_partial(refusal, now, false, tag.cost_center, tag.window_ms)
    {:error, refusal}
  end

  def settle(_store, invalid_tag, _actual_tokens) do
    now = System.system_time(:millisecond)

    refusal = %{
      code: :invalid_request,
      reason: :invalid_chargeback_tag,
      value: invalid_tag,
      detail: %{
        reason: :invalid_chargeback_tag,
        value: invalid_tag
      }
    }

    emit_partial(refusal, now, false, nil)
    {:error, refusal}
  end

  defp settlement_window_opts(%Chargeback{} = tag) do
    []
    |> maybe_put_opt(:window_ms, tag.window_ms, &(is_integer(&1) and &1 > 0))
    |> maybe_put_opt(:window_started_at, tag.window_started_at, &(is_integer(&1) and &1 >= 0))
  end

  defp maybe_put_opt(opts, key, value, pred) do
    if pred.(value), do: [{key, value} | opts], else: opts
  end

  # -- attribution (FR-05.1) --

  defp resolve_attribution(request) do
    with {:ok, cost_center} <- fetch_field(request, :cost_center, ["x-cost-center"]),
         {:ok, budget_account_id} <-
           fetch_field(request, :budget_account_id, ["x-budget-account-id"]) do
      {:ok, {cost_center, budget_account_id}}
    else
      {:error, field} ->
        {:error,
         %{
           code: :invalid_request,
           detail: %{
             missing: field,
             reason:
               "FR-05.1: no organizational cost attribution on the request and no default configured"
           }
         }}
    end
  end

  defp fetch_field(request, key, header_forms) when is_map(request) do
    case fetch_any(request, header_forms ++ [key, Atom.to_string(key)]) do
      :absent ->
        case default_for(key) do
          nil -> {:error, key}
          value -> {:ok, value}
        end

      {:ok, value} ->
        {:ok, value}

      {:invalid, _raw} ->
        {:error, key}
    end
  end

  defp fetch_field(_request, key, _header_forms), do: {:error, key}

  defp fetch_any(request, keys) do
    results = Enum.map(keys, &fetch_key(request, &1))

    case Enum.find(results, &match?({:invalid, _}, &1)) do
      {:invalid, _} = invalid ->
        invalid

      nil ->
        values = for {:ok, value} <- results, uniq: true, do: value

        case values do
          [] -> :absent
          [value] -> {:ok, value}
          [_ | _] -> {:invalid, :conflicting_values}
        end
    end
  end

  defp fetch_key(request, key) when is_map(request) do
    case Map.fetch(request, key) do
      {:ok, value} ->
        case normalize_attribution(value) do
          nil -> {:invalid, value}
          normalized -> {:ok, normalized}
        end

      :error ->
        :absent
    end
  end

  defp fetch_key(request, _key), do: {:invalid, request}

  defp default_for(key) do
    default_key =
      if key == :cost_center, do: :default_cost_center, else: :default_budget_account_id

    case Application.get_env(:ash_a2a, :finops, []) do
      conf when is_list(conf) ->
        if Keyword.keyword?(conf), do: normalize_attribution(conf[default_key]), else: nil

      %{} = conf ->
        normalize_attribution(Map.get(conf, default_key))

      _other ->
        nil
    end
  end

  defp normalize_attribution(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_attribution(value)
       when is_atom(value) and not is_boolean(value) and not is_nil(value) do
    if String.trim(Atom.to_string(value)) == "", do: nil, else: value
  end

  defp normalize_attribution(_value), do: nil

  # -- reservation (FR-05.2/05.3) --

  defp reserve(store, request, budget_account_id, opts) do
    with {:ok, estimated} <- estimated_tokens(request, opts) do
      try do
        case BudgetStore.record(store, budget_account_id, estimated) do
          {:ok, reservation} ->
            {:ok, Map.put(reservation, :requested, estimated)}

          {:error, %{code: :missing_evidence, detail: detail}} when is_map(detail) ->
            {:error,
             %{
               code: :missing_evidence,
               detail:
                 Map.merge(detail, %{
                   reason: "no hard budget ceiling configured for this account"
                 })
             }}

          {:error, %{code: :budget_exceeded, detail: detail}} when is_map(detail) ->
            {:error, %{code: :budget_exceeded, detail: Map.put(detail, :requested, estimated)}}

          {:error, other} ->
            {:error,
             %{
               code: :missing_evidence,
               detail: %{
                 budget_account_id: budget_account_id,
                 requested: estimated,
                 reason: :budget_store_error,
                 error: other
               }
             }}
        end
      catch
        :exit, reason ->
          {:error,
           %{
             code: :missing_evidence,
             detail: %{
               budget_account_id: budget_account_id,
               requested: estimated,
               reason: :budget_store_unavailable,
               exit_reason: reason
             }
           }}
      end
    else
      {:error, %{code: code, reason: reason, value: raw}} ->
        {:error,
         %{
           code: code,
           reason: reason,
           value: raw,
           detail: %{
             budget_account_id: budget_account_id,
             reason: reason,
             value: raw
           }
         }}

      {:error, other} ->
        {:error,
         %{
           code: :invalid_request,
           detail: %{
             budget_account_id: budget_account_id,
             reason: :invalid_request,
             error: other
           }
         }}
    end
  end

  defp estimated_tokens(request, _opts) when not is_map(request) do
    {:error, %{code: :invalid_request, reason: :invalid_request, value: request}}
  end

  defp estimated_tokens(request, opts) when is_map(request) do
    if Keyword.keyword?(opts) do
      with {:ok, server_est} <- normalize_amount(Keyword.get(opts, :estimated_tokens, 0)),
           {:ok, estimated} <- resolve_client_estimate(request, server_est) do
        {:ok, max(estimated, @min_estimated_tokens)}
      end
    else
      {:error, %{code: :invalid_request, reason: :invalid_opts, value: opts}}
    end
  end

  defp resolve_client_estimate(request, server_est) do
    Enum.reduce_while(
      [:estimated_tokens, :tokens, "estimated_tokens", "tokens"],
      {:ok, server_est},
      fn key, {:ok, max_est} ->
        case Map.fetch(request, key) do
          {:ok, raw_client} ->
            case normalize_amount(raw_client) do
              {:ok, client_est} -> {:cont, {:ok, max(max_est, client_est)}}
              {:error, _} = err -> {:halt, err}
            end

          :error ->
            {:cont, {:ok, max_est}}
        end
      end
    )
  end

  defp normalize_amount(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp normalize_amount(raw) do
    {:error, %{code: :invalid_request, reason: :invalid_token_amount, value: raw}}
  end

  # -- telemetry (chargeback tagging) --

  defp emit(%Chargeback{} = tag, now, admitted, code) do
    :telemetry.execute(@chargeback_event, %{tokens: tag.requested || 0, system_time: now}, %{
      cost_center: tag.cost_center,
      budget_account_id: tag.budget_account_id,
      ceiling: tag.ceiling,
      window_started_at: tag.window_started_at,
      window_ms: tag.window_ms,
      consumed: tag.consumed,
      admitted: admitted,
      code: code
    })
  end

  defp emit_settled(%Chargeback{} = tag, settled, delta, actual_tokens, now) do
    tokens = max(delta, 0)

    :telemetry.execute(
      @chargeback_event,
      %{tokens: tokens, delta: delta, actual_tokens: actual_tokens, system_time: now},
      %{
        cost_center: tag.cost_center,
        budget_account_id: tag.budget_account_id,
        ceiling: Map.get(settled, :ceiling, tag.ceiling),
        window_started_at: Map.get(settled, :window_started_at, tag.window_started_at),
        window_ms: Map.get(settled, :window_ms, tag.window_ms),
        consumed: Map.get(settled, :consumed, tag.consumed),
        admitted: true,
        code: nil,
        delta: delta,
        actual_tokens: actual_tokens,
        phase: :settle
      }
    )
  end

  # A refusal that carries no tag (attribution or budget unresolvable):
  # still chargeback-tagged with whatever attribution resolved.
  defp emit_partial(%{code: code} = refusal, now, admitted, cost_center, window_ms \\ nil) do
    detail = Map.get(refusal, :detail, %{})
    account = detail[:budget_account_id]

    :telemetry.execute(@chargeback_event, %{tokens: detail[:requested] || 0, system_time: now}, %{
      cost_center: cost_center,
      budget_account_id: account,
      ceiling: detail[:ceiling],
      window_started_at: detail[:window_started_at],
      window_ms: window_ms || detail[:window_ms],
      consumed: detail[:consumed],
      admitted: admitted,
      code: code
    })
  end
end
