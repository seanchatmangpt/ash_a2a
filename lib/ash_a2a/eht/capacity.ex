# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.EHT.Capacity do
  @moduledoc """
  `RFC-BCR-0001` Amendment A2 exact-integer executive capacity estimator
  (`W-C2` lane L3-EHT; sections 14.3-14.5, refusal classes `BCR-E022`..`BCR-E025`
  with `BCR-E012` precision law).

  Pure exact-integer arithmetic everywhere (zero floats, zero clocks, zero
  I/O). Every ill-formed input is a typed refusal, never an exception and
  never a silent pass:

  - any float anywhere in the inputs -> `{:error, %{code: :bcr_e012, ...}}`
    (registered in `AshA2A.ConsequenceKernel.RefusalCodes`);
  - `b_total` beyond the statutory 3600 min/week conservation cap, a
    non-positive `b_total`, a negative `l_obs`/`u_gap`, or `u_gap <= 0`
    whenever `sampled_baselines < total_baselines` (gap honesty) ->
    `{:error, %{code: :bcr_e024, ...}}`;
  - fewer than 4 stations or two stations sharing one self-reported
    authority root -> `{:error, %{code: :bcr_e023, ...}}` via
    `classify/2` (`stations_ok?/1` is the boolean twin used by callers that
    only need the predicate);
  - `sovereign_authority: true` in `classify/2` opts -> `{:error,
    %{code: :bcr_e025, ...}}` (shadow capacity never promotes into `O*_E`).

  Gain-invariance law: per-station amplitude gains `|g_i|` and phase biases
  `θ_i` corrupt every baseline incident to station `i` (measured
  `φ_ij = true_ij + θ_i − θ_j`, `V_ij *= |g_i|·|g_j|`), and the closure
  phase/amplitude discrepancies cancel those gains identically — corrupting
  one station leaves every output of this module bit-identical.
  """

  @moduledoc since: "26.12.15"

  @phase_modulus 10_000
  @b_total_statutory_cap 3_600
  @escape_velocity_ceiling_bps 7_000
  @horizon_bps 10_000

  @typedoc "Typed refusal carrying a registered typed-atom code plus a detail atom."
  @type refusal :: {:error, %{code: atom(), detail: atom()}}

  @typedoc "One public observation station carrying a self-reported authority root."
  @type station :: %{optional(atom()) => term()}

  @typedoc """
  Exact-integer horizon params: `l_obs` ∈ Z≥0, `u_gap` ∈ Z≥0,
  `b_total` ∈ Z+ (cap 3600), sampled/total baseline counts.
  """
  @type horizon_params :: %{
          required(:l_obs) => non_neg_integer(),
          required(:u_gap) => non_neg_integer(),
          required(:b_total) => pos_integer(),
          required(:sampled_baselines) => non_neg_integer(),
          required(:total_baselines) => non_neg_integer()
        }

  @typedoc "Reduced rational closure amplitude pair plus its basis-point deviation."
  @type amplitude :: %{rational: {pos_integer(), pos_integer()}, delta_bps: 0..10_000}

  @doc """
  `BCR-E023` station-independence predicate: `true` iff there are at least
  4 stations AND every station carries a distinct self-reported authority
  root. Two stations sharing one root (or both missing a root) is `false`.

      iex> four = [%{authority_root: "ra"}, %{authority_root: "rb"}, %{authority_root: "rc"}, %{authority_root: "rd"}]
      iex> AshA2A.EHT.Capacity.stations_ok?(four)
      true

      iex> AshA2A.EHT.Capacity.stations_ok?(List.replace_at(four, 3, %{authority_root: "ra"}))
      false

      iex> AshA2A.EHT.Capacity.stations_ok?(Enum.take(four, 3))
      false

      iex> AshA2A.EHT.Capacity.stations_ok?(:not_a_list)
      false
  """
  @doc since: "26.12.15"
  @spec stations_ok?(term()) :: boolean()
  def stations_ok?(stations) when is_list(stations) do
    roots = Enum.map(stations, &station_root/1)
    length(stations) >= 4 and length(Enum.uniq(roots)) == length(roots)
  end

  def stations_ok?(_other), do: false

  @doc """
  Exact-integer 3-station closure phase discrepancy over one closed
  triangle: `ψ = (φ_ij + φ_jk + φ_ki) mod 10000`,
  `Δψ = min(ψ, 10000 − ψ) ∈ [0..5000]`.

  Accepts a 3-element list or 3-tuple of exact integers (any sign; the
  skew-symmetric `φ_ji ≡ −φ_ij` convention is lawful input). A float
  anywhere is a `BCR-E012` precision refusal.

      iex> AshA2A.EHT.Capacity.closure_phase([1000, 2333, 3667])
      {:ok, 3000}

      iex> AshA2A.EHT.Capacity.closure_phase([3330, 3330, 3330])
      {:ok, 10}

      iex> AshA2A.EHT.Capacity.closure_phase([1500, 2300, -3800])
      {:ok, 0}

      iex> AshA2A.EHT.Capacity.closure_phase([1000, 2333.5, 3667])
      {:error, %{code: :bcr_e012, detail: :closure_phase_not_exact_integers}}
  """
  @doc since: "26.12.15"
  @spec closure_phase([integer(), ...] | {integer(), integer(), integer()}) ::
          {:ok, 0..5000} | refusal()
  def closure_phase(phases) when is_list(phases) and length(phases) == 3 do
    closure_phase(List.to_tuple(phases))
  end

  def closure_phase({phi_ij, phi_jk, phi_ki}) do
    case exact_integers?([phi_ij, phi_jk, phi_ki]) do
      true ->
        psi = Integer.mod(phi_ij + phi_jk + phi_ki, @phase_modulus)
        {:ok, min(psi, @phase_modulus - psi)}

      false ->
        {:error, %{code: :bcr_e012, detail: :closure_phase_not_exact_integers}}
    end
  end

  def closure_phase(_other) do
    {:error, %{code: :bcr_e012, detail: :closure_phase_not_three_phases}}
  end

  @doc """
  Exact-integer 4-station closure amplitude over one closed quadrangle:
  `d = gcd(V_ij·V_kl, V_ik·V_jl)`, reduced rational pair
  `A = (V_ij·V_kl / d, V_ik·V_jl / d)`, and ceiling basis-point deviation
  from coherent unity `δ = ⌈10000·|V_ij·V_kl − V_ik·V_jl| / max(...)⌉`
  computed by integer cross-multiplication (`div`-based, zero floats).

  `v` carries the four strictly positive integer visibilities under keys
  `:v_ij`, `:v_kl`, `:v_ik`, `:v_jl`. A float anywhere (or a zero/negative
  visibility) is a `BCR-E012` precision refusal.

      iex> AshA2A.EHT.Capacity.closure_amplitude(%{v_ij: 100, v_kl: 100, v_ik: 200, v_jl: 50})
      {:ok, %{delta_bps: 0, rational: {1, 1}}}

      iex> AshA2A.EHT.Capacity.closure_amplitude(%{v_ij: 300, v_kl: 200, v_ik: 250, v_jl: 200})
      {:ok, %{delta_bps: 1667, rational: {6, 5}}}

      iex> AshA2A.EHT.Capacity.closure_amplitude(%{v_ij: 300.0, v_kl: 200, v_ik: 250, v_jl: 200})
      {:error, %{code: :bcr_e012, detail: :closure_amplitude_not_positive_exact_integers}}
  """
  @doc since: "26.12.15"
  @spec closure_amplitude(%{v_ij: term(), v_kl: term(), v_ik: term(), v_jl: term()}) ::
          {:ok, amplitude()} | refusal()
  def closure_amplitude(%{v_ij: v_ij, v_kl: v_kl, v_ik: v_ik, v_jl: v_jl}) do
    if positive_exact_integers?([v_ij, v_kl, v_ik, v_jl]) do
      num = v_ij * v_kl
      den = v_ik * v_jl
      d = Integer.gcd(num, den)
      mx = max(num, den)

      {:ok,
       %{
         rational: {div(num, d), div(den, d)},
         delta_bps: div(@horizon_bps * abs(num - den) + mx - 1, mx)
       }}
    else
      {:error, %{code: :bcr_e012, detail: :closure_amplitude_not_positive_exact_integers}}
    end
  end

  def closure_amplitude(_other) do
    {:error, %{code: :bcr_e012, detail: :closure_amplitude_missing_visibility_keys}}
  end

  @doc """
  Exact-integer regularized posterior horizon bounds per RFC §14.3:
  `η_min_bps = ⌊10000·L_obs / B_total⌋`, `η_max_bps =
  ⌈10000·(L_obs + U_gap) / B_total⌉`, `B_free_max = max(0, B_total − L_obs)`,
  `B_free_min = max(0, B_total − (L_obs + U_gap))`.

  `params` is a `horizon_params()` map; `opts` is reserved for callers
  (currently unconsumed; must be a keyword list). Refusals:

  - float anywhere -> `BCR-E012`;
  - `b_total` non-positive or beyond the statutory 3600 min/week cap ->
    `BCR-E024`;
  - `l_obs`/`u_gap` negative, `sampled_baselines` out of `[0..total]`, or
    `u_gap <= 0` whenever `sampled_baselines < total_baselines` (gap
    honesty) -> `BCR-E024`.

      iex> {:ok, b} = AshA2A.EHT.Capacity.horizon_bounds(%{l_obs: 1200, u_gap: 300, b_total: 3000, sampled_baselines: 5, total_baselines: 6})
      iex> {b.eta_min_bps, b.eta_max_bps, b.b_free_max, b.b_free_min}
      {4000, 5004, 1800, 1500}

      iex> AshA2A.EHT.Capacity.horizon_bounds(%{l_obs: 3180, u_gap: 0, b_total: 3000, sampled_baselines: 6, total_baselines: 6})
      {:ok, %{b_free_max: 0, b_free_min: 0, b_total: 3000, eta_max_bps: 10600, eta_min_bps: 10600, l_obs: 3180, sampled_baselines: 6, total_baselines: 6, u_gap: 0}}

      iex> AshA2A.EHT.Capacity.horizon_bounds(%{l_obs: 1200, u_gap: 0, b_total: 3000, sampled_baselines: 5, total_baselines: 6})
      {:error, %{code: :bcr_e024, detail: :gap_honesty_u_gap_not_positive}}
  """
  @doc since: "26.12.15"
  @spec horizon_bounds(horizon_params(), keyword()) :: {:ok, map()} | refusal()
  def horizon_bounds(params, opts \\ [])
  def horizon_bounds(params, opts) when is_map(params) and is_list(opts) do
    l_obs = Map.get(params, :l_obs)
    u_gap = Map.get(params, :u_gap)
    b_total = Map.get(params, :b_total)
    sampled = Map.get(params, :sampled_baselines)
    total = Map.get(params, :total_baselines)

    cond do
      not exact_integers?([l_obs, u_gap, b_total, sampled, total]) ->
        {:error, %{code: :bcr_e012, detail: :horizon_bounds_not_exact_integers}}

      not is_integer(b_total) or b_total <= 0 or b_total > @b_total_statutory_cap ->
        {:error, %{code: :bcr_e024, detail: :b_total_statutory_cap_violation}}

      l_obs < 0 ->
        {:error, %{code: :bcr_e024, detail: :l_obs_negative}}

      u_gap < 0 ->
        {:error, %{code: :bcr_e024, detail: :u_gap_negative}}

      not is_integer(sampled) or not is_integer(total) or sampled < 0 or sampled > total ->
        {:error, %{code: :bcr_e024, detail: :baseline_counts_invalid}}

      sampled < total and u_gap <= 0 ->
        {:error, %{code: :bcr_e024, detail: :gap_honesty_u_gap_not_positive}}

      true ->
        eta_min_bps = div(@horizon_bps * l_obs, b_total)
        eta_max_bps = div(@horizon_bps * (l_obs + u_gap) + b_total - 1, b_total)

        {:ok,
         %{
           eta_min_bps: eta_min_bps,
           eta_max_bps: eta_max_bps,
           b_free_max: max(0, b_total - l_obs),
           b_free_min: max(0, b_total - (l_obs + u_gap)),
           l_obs: l_obs,
           u_gap: u_gap,
           b_total: b_total,
           sampled_baselines: sampled,
           total_baselines: total
         }}
    end
  end

  def horizon_bounds(_other, _opts) do
    {:error, %{code: :bcr_e012, detail: :horizon_params_or_opts_invalid}}
  end

  @doc """
  Normative 4-state capacity classification per RFC §14.3 (routing columns)
  and §14.5 gate 1. `assay` is a `horizon_params()` map extended with
  `:stations` (>= 4 independent stations, distinct authority roots) and
  `:delta_e_cutover` (strictly positive integer minutes/week). Opts:

  - `:sovereign_authority` — `true` is an unconditional `BCR-E025`
    authority-leak refusal (shadow capacity never promotes into `O*_E`);
  - `:turnaround_attestation` — `%{verified: true, operator_b_free_min: n}`
    with `n >= delta_e` converts a trapped predicate into non-trapped
    (external TurnaroundDelegationAttestation), per RFC §14.9.

  Returns `{:ok, summary}` with `:classification` in
  `:horizon_trapped | :escape_velocity_eligible | :indeterminate_gap_bound`.

      iex> assay = %{l_obs: 1200, u_gap: 300, b_total: 3000, sampled_baselines: 5, total_baselines: 6, delta_e_cutover: 360, stations: [%{authority_root: "ra"}, %{authority_root: "rb"}, %{authority_root: "rc"}, %{authority_root: "rd"}]}
      iex> {:ok, s} = AshA2A.EHT.Capacity.classify(assay)
      iex> s.classification
      :escape_velocity_eligible

      iex> trapped = %{assay | l_obs: 3180, u_gap: 0, sampled_baselines: 6}
      iex> {:ok, s} = AshA2A.EHT.Capacity.classify(trapped)
      iex> {s.classification, s.eta_min_bps, s.horizon_trapped?}
      {:horizon_trapped, 10600, true}
  """
  @doc since: "26.12.15"
  @spec classify(horizon_params(), keyword()) :: {:ok, map()} | refusal()
  def classify(assay, opts \\ [])
  def classify(assay, opts) when is_map(assay) and is_list(opts) do
    if opts[:sovereign_authority] == true do
      {:error, %{code: :bcr_e025, detail: :sovereign_authority_leak}}
    else
      with {:ok, bounds} <- horizon_bounds(assay, opts),
           delta_e = Map.get(assay, :delta_e_cutover),
           :ok <- positive_delta_e(delta_e),
           :ok <- stations_independent(Map.get(assay, :stations)) do
        trapped_predicate? = bounds.eta_min_bps >= @horizon_bps or bounds.b_free_max < delta_e
        attestation_verified? = turnaround_verified?(opts[:turnaround_attestation], delta_e)
        trapped? = trapped_predicate? and not attestation_verified?

        classification =
          cond do
            trapped? ->
              :horizon_trapped

            bounds.eta_max_bps < @escape_velocity_ceiling_bps and bounds.b_free_min >= delta_e ->
              :escape_velocity_eligible

            true ->
              :indeterminate_gap_bound
          end

        {:ok,
         %{
           classification: classification,
           horizon_trapped?: trapped?,
           trapped_predicate?: trapped_predicate?,
           eta_min_bps: bounds.eta_min_bps,
           eta_max_bps: bounds.eta_max_bps,
           b_free_max: bounds.b_free_max,
           b_free_min: bounds.b_free_min,
           delta_e_cutover: delta_e,
           turnaround_attestation_verified: attestation_verified?,
           sovereign_authority: false
         }}
      end
    end
  end

  def classify(_other, _opts) do
    {:error, %{code: :bcr_e012, detail: :assay_or_opts_invalid}}
  end

  # ---- internal helpers ----------------------------------------------------

  defp station_root(%{} = station), do: Map.get(station, :authority_root)
  defp station_root(_other), do: nil

  defp exact_integers?(values), do: Enum.all?(values, &is_integer/1)

  defp positive_exact_integers?(values),
    do: Enum.all?(values, fn v -> is_integer(v) and v > 0 end)

  defp positive_delta_e(delta_e) when is_integer(delta_e) and delta_e > 0, do: :ok

  defp positive_delta_e(_other),
    do: {:error, %{code: :bcr_e012, detail: :delta_e_cutover_not_positive_exact_integer}}

  defp stations_independent(stations) do
    if stations_ok?(stations),
      do: :ok,
      else: {:error, %{code: :bcr_e023, detail: :insufficient_or_correlated_stations}}
  end

  defp turnaround_verified?(%{verified: true, operator_b_free_min: n}, delta_e)
       when is_integer(n) and n >= delta_e,
       do: true

  defp turnaround_verified?(_attestation, _delta_e), do: false
end
