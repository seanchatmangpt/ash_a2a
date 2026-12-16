# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Vtas.Proxies do
  @moduledoc """
  `RFC-BCR-0001` Amendment `A1` Domain Governance Proxies (S13.10) and the
  1-safe Petri-net OCEL 2.0 guard matrix (S13.9) (`W-C3` lane `L2-PROXIES`).

  Pure, closed-world, exact-integer policy evaluation: zero clocks, zero
  network, zero floats. Any float (or non-integer) operand is a typed
  `:bcr_e012` precision refusal; any custodial balance is a `:bcr_e010`
  refusal; any violated invariant or Petri guard is a typed `BCR-E018`-class
  refusal carrying the exact deterministic counter-bound computed purely from
  the violated inequality (S13.10 "deterministic counter-bound") via div-based
  integer ceilings -- zero division rounding, zero LLM guesswork.
  """

  import Bitwise

  @cooldown_floor_minutes 15
  @shift_hard_ceiling_minutes 720
  @shift_default_ceiling_minutes 480
  @wip_hard_cap 8
  @wip_default_cap 3
  @sla_exposure_default_cap_bps 1500
  @max_utilization_default_bps 8500

  # ==========================================================================
  # Commercial Margin Proxy (INV-CM-01..04)
  # ==========================================================================

  @doc """
  Evaluates a candidate sandbox rule delta through the Commercial Margin Proxy
  (S13.10 `INV-CM-01..04`).

  Delta fields (integer minor units only): `:revenue_minor` (required, > 0),
  optional `:cost_labor_minor`, `:cost_parts_minor`, `:cost_travel_minor`,
  `:cost_sla_minor` (summed into `C_tot`), optional `:custody_minor`
  (must be 0), optional `:sla_penalty_bps` (evaluates `INV-CM-02`), optional
  `:scope_steps` (list of `%{parts_minor:, labor_minor:, billed_minor:}`
  maps; evaluates `INV-CM-03`).

  Opts: `:margin_floor_bps` (required, 1..9999), `:sla_exposure_cap_bps`
  (default #{@sla_exposure_default_cap_bps}).

  Admission: `{:ok, :margin_admitted}`. Refusals name the violated invariant
  plus the exact counter-bound.
  """
  @spec margin_proxy(map(), keyword()) ::
          {:ok, :margin_admitted} | {:error, :bcr_e010 | {:bcr_e012, atom()} | {:bcr_e018, atom(), map()}}
  def margin_proxy(delta, opts) when is_map(delta) and is_list(opts) do
    with {:ok, floor_bps} <- required_bps_opt(opts, :margin_floor_bps),
         {:ok, cap_bps} <- opt_bps_opt(opts, :sla_exposure_cap_bps, @sla_exposure_default_cap_bps),
         {:ok, r} <- positive_int_field(delta, :revenue_minor),
         {:ok, c_labor} <- non_neg_int_field(delta, :cost_labor_minor, 0),
         {:ok, c_parts} <- non_neg_int_field(delta, :cost_parts_minor, 0),
         {:ok, c_travel} <- non_neg_int_field(delta, :cost_travel_minor, 0),
         {:ok, c_sla_res} <- non_neg_int_field(delta, :cost_sla_minor, 0),
         {:ok, steps} <- scope_steps(delta),
         :ok <- custody_zero(delta) do
      c_tot = c_labor + c_parts + c_travel + c_sla_res
      billed = Enum.reduce(steps, 0, &(&2 + &1.billed_minor))
      unbilled_cost = Enum.reduce(steps, 0, &(&2 + &1.parts_minor + &1.labor_minor))
      r_eff = r + billed
      c_eff = c_tot + unbilled_cost

      with :ok <- check_cm_01(r_eff, c_eff, floor_bps, unbilled_cost > 0) do
        check_cm_02(r_eff, c_eff, delta, cap_bps)
      end
    end
  end

  defp check_cm_01(r, c, floor_bps, unbilled_step?) do
    gp = r - c

    if 10_000 * gp >= floor_bps * r do
      :ok
    else
      invariant = if unbilled_step?, do: :inv_cm_03, else: :inv_cm_01
      uplift = ceil_div(floor_bps * r - 10_000 * gp, 10_000 - floor_bps)
      {:error, {:bcr_e018, invariant, %{min_revenue_uplift_minor: uplift}}}
    end
  end

  defp check_cm_02(r, c, delta, cap_bps) do
    case Map.fetch(delta, :sla_penalty_bps) do
      :error ->
        {:ok, :margin_admitted}

      {:ok, p_sla} when is_integer(p_sla) and p_sla >= 0 ->
        gp = r - c

        # CM-01 passed, so gp > 0 and r > 0: floor division is exact and safe.
        if p_sla * r <= cap_bps * gp do
          {:ok, :margin_admitted}
        else
          {:error, {:bcr_e018, :inv_cm_02, %{max_penalty_bps: div(cap_bps * gp, r)}}}
        end

      {:ok, _} ->
        {:error, {:bcr_e012, :sla_penalty_bps}}
    end
  end

  defp custody_zero(delta) do
    case Map.fetch(delta, :custody_minor) do
      :error -> :ok
      {:ok, 0} -> :ok
      {:ok, v} when is_integer(v) -> {:error, :bcr_e010}
      {:ok, _} -> {:error, {:bcr_e012, :custody_minor}}
    end
  end

  defp scope_steps(delta) do
    case Map.fetch(delta, :scope_steps) do
      :error ->
        {:ok, []}

      {:ok, steps} when is_list(steps) ->
        Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, acc} ->
          with {:ok, parts} <- non_neg_int_opt_field(step, :parts_minor),
               {:ok, labor} <- non_neg_int_opt_field(step, :labor_minor),
               {:ok, billed} <- non_neg_int_opt_field(step, :billed_minor) do
            {:cont, {:ok, [%{parts_minor: parts, labor_minor: labor, billed_minor: billed} | acc]}}
          else
            err -> {:halt, err}
          end
        end)

      {:ok, _} ->
        {:error, {:bcr_e012, :scope_steps}}
    end
  end

  # ==========================================================================
  # Operational Workload Proxy (INV-OW-01..04)
  # ==========================================================================

  @doc """
  Evaluates a candidate sandbox rule delta through the Operational Workload
  Proxy (S13.10 `INV-OW-01..04`). Each invariant group is evaluated when its
  marker fields are present; at least one group must be present.

  Groups: `INV-OW-01` via `:peak_daily_arrivals` + `:mean_job_minutes` +
  `:active_crew_count` + `:shift_minutes`; `INV-OW-02` via `:crews` (list of
  `%{work_minutes:, cooldown_minutes:}`); `INV-OW-03` via
  `:proposed_sla_minutes` + `:mobilization_minutes` + `:transit_p95_minutes`;
  `INV-OW-04` via `:crew_wip`.

  Opts: `:max_utilization_bps` (default #{@max_utilization_default_bps}),
  `:shift_ceiling_minutes` (default #{@shift_default_ceiling_minutes}, hard
  max #{@shift_hard_ceiling_minutes}), `:crew_wip_cap` (default
  #{@wip_default_cap}, hard max #{@wip_hard_cap}).
  """
  @spec workload_proxy(map(), keyword()) ::
          {:ok, :workload_admitted} | {:error, {:bcr_e012, atom()} | {:bcr_e018, atom(), map()}}
  def workload_proxy(delta, opts) when is_map(delta) and is_list(opts) do
    with {:ok, u_max} <- opt_bps_opt(opts, :max_utilization_bps, @max_utilization_default_bps),
         {:ok, shift_ceiling} <- shift_ceiling(opts),
         {:ok, wip_cap} <- wip_cap(opts),
         :ok <- ow_01(delta, u_max),
         :ok <- ow_02(delta, shift_ceiling),
         :ok <- ow_03(delta),
         :ok <- ow_04(delta, wip_cap),
         :ok <- at_least_one_group(delta) do
      {:ok, :workload_admitted}
    end
  end

  defp ow_01(delta, u_max) do
    if Map.has_key?(delta, :peak_daily_arrivals) do
      with {:ok, lambda} <- non_neg_int_field(delta, :peak_daily_arrivals, nil),
           {:ok, w_job} <- non_neg_int_field(delta, :mean_job_minutes, nil),
           {:ok, n_crew} <- positive_int_field(delta, :active_crew_count),
           {:ok, h_shift} <- positive_int_field(delta, :shift_minutes) do
        lhs = 10_000 * (lambda * w_job)
        rhs = u_max * (n_crew * h_shift)

        if lhs <= rhs do
          :ok
        else
          # S13.10 counter-bound: N_crew_min = ceil(10000*lambda*W_job / (U_max*H_shift)),
          # i.e. against the per-crew capacity, not the current fleet's total capacity.
          {:error, {:bcr_e018, :inv_ow_01, %{min_crew_count: ceil_div(lhs, u_max * h_shift)}}}
        end
      end
    else
      :ok
    end
  end

  defp ow_02(delta, shift_ceiling) do
    case Map.fetch(delta, :crews) do
      :error ->
        :ok

      {:ok, crews} when is_list(crews) ->
        Enum.reduce_while(crews, :ok, fn crew, :ok ->
          with {:ok, work} <- non_neg_int_field(crew, :work_minutes, nil),
               {:ok, cooldown} <- non_neg_int_field(crew, :cooldown_minutes, nil) do
            cond do
              work > shift_ceiling ->
                {:halt, {:error, {:bcr_e018, :inv_ow_02, %{max_shift_minutes: shift_ceiling}}}}

              cooldown < @cooldown_floor_minutes ->
                {:halt, {:error, {:bcr_e018, :inv_ow_02, %{min_cooldown_minutes: @cooldown_floor_minutes}}}}

              true ->
                {:cont, :ok}
            end
          else
            err -> {:halt, err}
          end
        end)

      {:ok, _} ->
        {:error, {:bcr_e012, :crews}}
    end
  end

  defp ow_03(delta) do
    if Map.has_key?(delta, :proposed_sla_minutes) do
      with {:ok, t_sla} <- non_neg_int_field(delta, :proposed_sla_minutes, nil),
           {:ok, t_mob} <- non_neg_int_field(delta, :mobilization_minutes, nil),
           {:ok, t_transit} <- non_neg_int_field(delta, :transit_p95_minutes, nil) do
        min_feasible = t_mob + t_transit

        if t_sla >= min_feasible do
          :ok
        else
          {:error, {:bcr_e018, :inv_ow_03, min_feasible}}
        end
      end
    else
      :ok
    end
  end

  defp ow_04(delta, wip_cap) do
    case Map.fetch(delta, :crew_wip) do
      :error ->
        :ok

      {:ok, wip} when is_integer(wip) ->
        if wip >= 1 and wip <= wip_cap do
          :ok
        else
          {:error, {:bcr_e018, :inv_ow_04, wip_cap}}
        end

      {:ok, _} ->
        {:error, {:bcr_e012, :crew_wip}}
    end
  end

  defp at_least_one_group(delta) do
    if Enum.any?(
         [:peak_daily_arrivals, :crews, :proposed_sla_minutes, :crew_wip],
         &Map.has_key?(delta, &1)
       ) do
      :ok
    else
      {:error, {:bcr_e012, :no_evaluable_invariant}}
    end
  end

  # ==========================================================================
  # 1-safe Petri-net guard matrix (S13.9)
  # ==========================================================================

  @doc """
  Evaluates one transition of the 1-safe Petri-net guard matrix (S13.9)
  against a bit-packed marking.

  Spec: `%{places: %{place_name => bit}, transitions: %{t_name => %{pre:,
  post:, inh:}}, marking: m}`. Enabled iff `(M & PRE) == PRE and (M & INH) == 0
  and (M & (POST & ~PRE)) == 0`; firing yields `M_next = (M & ~PRE) | POST`.

  Admission: `{:ok, new_marking}`. A guard violation is a typed
  `{:bcr_e018, {:petri_pre_missing | :petri_inhibited | :petri_contact_violation, place}}`
  refusal naming the blocking place; malformed input is `{:bcr_e012, key}`.
  """
  @spec petri(map(), atom()) :: {:ok, non_neg_integer()} | {:error, {:bcr_e012, atom()} | {:bcr_e018, {atom(), atom()}}}
  def petri(spec, transition) when is_map(spec) and is_atom(transition) do
    with {:ok, places} <- places_map(spec),
         {:ok, marking} <- marking(spec),
         {:ok, guard} <- transition_guard(spec, transition) do
      m = marking

      cond do
        band(m, guard.pre) != guard.pre ->
          {:error, {:bcr_e018, {:petri_pre_missing, name_missing_place(places, guard.pre, m)}}}

        band(m, guard.inh) != 0 ->
          {:error, {:bcr_e018, {:petri_inhibited, name_place(places, guard.inh, m)}}}

        band(m, band(guard.post, bnot(guard.pre))) != 0 ->
          {:error,
           {:bcr_e018,
            {:petri_contact_violation, name_place(places, band(guard.post, bnot(guard.pre)), m)}}}

        true ->
          {:ok, bor(band(m, bnot(guard.pre)), guard.post)}
        end
    end
  end

  defp places_map(spec) do
    case Map.fetch(spec, :places) do
      {:ok, places} when is_map(places) ->
        if Enum.all?(places, fn {name, bit} -> is_atom(name) and is_integer(bit) and bit > 0 end) do
          {:ok, places}
        else
          {:error, {:bcr_e012, :places}}
        end

      _ ->
        {:error, {:bcr_e012, :places}}
    end
  end

  defp marking(spec) do
    case Map.fetch(spec, :marking) do
      {:ok, m} when is_integer(m) and m >= 0 -> {:ok, m}
      _ -> {:error, {:bcr_e012, :marking}}
    end
  end

  defp transition_guard(spec, transition) do
    case spec |> Map.get(:transitions, %{}) |> Map.fetch(transition) do
      {:ok, %{pre: pre, post: post} = guard} when is_integer(pre) and is_integer(post) ->
        inh = Map.get(guard, :inh, 0)

        if is_integer(inh) and inh >= 0 do
          {:ok, %{pre: pre, post: post, inh: inh}}
        else
          {:error, {:bcr_e012, :inh}}
        end

      _ ->
        {:error, {:bcr_e012, :transition}}
    end
  end

  # Deterministic place naming: lowest blocking bit wins.
  defp name_place(places, mask, m) do
    places
    |> Enum.sort_by(fn {_name, bit} -> bit end)
    |> Enum.find_value(fn {name, bit} ->
      if band(mask, bit) != 0 and band(m, bit) != 0, do: name
    end)
  end

  # Same, for a starved PRE place: bit demanded by the mask but not held by M.
  defp name_missing_place(places, mask, m) do
    places
    |> Enum.sort_by(fn {_name, bit} -> bit end)
    |> Enum.find_value(fn {name, bit} ->
      if band(mask, bit) != 0 and band(m, bit) == 0, do: name
    end)
  end

  # ==========================================================================
  # Shared exact-integer plumbing
  # ==========================================================================

  defp required_bps_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, v} when is_integer(v) and v >= 1 and v <= 9999 -> {:ok, v}
      _ -> {:error, {:bcr_e012, key}}
    end
  end

  defp opt_bps_opt(opts, key, default) do
    case Keyword.fetch(opts, key) do
      :error -> {:ok, default}
      {:ok, v} -> if is_integer(v) and v >= 1 and v <= 10000, do: {:ok, v}, else: {:error, {:bcr_e012, key}}
    end
  end

  defp shift_ceiling(opts) do
    case Keyword.fetch(opts, :shift_ceiling_minutes) do
      :error ->
        {:ok, @shift_default_ceiling_minutes}

      {:ok, v} ->
        if is_integer(v) and v >= 1 and v <= @shift_hard_ceiling_minutes do
          {:ok, v}
        else
          {:error, {:bcr_e012, :shift_ceiling_minutes}}
        end
    end
  end

  defp wip_cap(opts) do
    case Keyword.fetch(opts, :crew_wip_cap) do
      :error ->
        {:ok, @wip_default_cap}

      {:ok, v} ->
        if is_integer(v) and v >= 1 and v <= @wip_hard_cap do
          {:ok, v}
        else
          {:error, {:bcr_e012, :crew_wip_cap}}
        end
    end
  end

  defp positive_int_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, v} when is_integer(v) and v > 0 -> {:ok, v}
      _ -> {:error, {:bcr_e012, key}}
    end
  end

  # `default: nil` form: the key is required but the value may be 0.
  defp non_neg_int_field(map, key, nil) do
    case Map.fetch(map, key) do
      {:ok, v} when is_integer(v) and v >= 0 -> {:ok, v}
      _ -> {:error, {:bcr_e012, key}}
    end
  end

  defp non_neg_int_field(map, key, default) do
    case Map.fetch(map, key) do
      :error -> {:ok, default}
      {:ok, v} -> if is_integer(v) and v >= 0, do: {:ok, v}, else: {:error, {:bcr_e012, key}}
    end
  end

  defp non_neg_int_opt_field(map, key) do
    case Map.fetch(map, key) do
      :error -> {:ok, 0}
      {:ok, v} -> if is_integer(v) and v >= 0, do: {:ok, v}, else: {:error, {:bcr_e012, key}}
    end
  end

  # Exact div-based ceiling for non-negative numerator, positive denominator.
  defp ceil_div(a, b) when a >= 0 and b > 0, do: div(a + b - 1, b)
end
