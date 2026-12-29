# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Sovereign.BcrEhtMembrane do
  @moduledoc """
  `RFC-BCR-0001` Core (`BCR-E001`..`BCR-E015`) + Amendment `A2` EHT VLBI
  Executive Capacity Estimator (`BCR-E022`..`BCR-E025`) (`W-C2` / `COURT-02`).

  Strictly scoped to `W-C2`: contains ZERO `RFC-BCR-0001-A1` V-TAS / 1-Safe
  Petri / T6 UI / deferred OSIRIS band code (deferred to `W-C3` / `B-9`).
  Pure exact-integer arithmetic everywhere (zero floats).
  """

  alias AshA2A.Genesis.Ingress
  alias AshA2A.Sovereign.ReceiptSeal

  @g_shadow "urn:oid:2.999.2.1"

  @valid_eht_stations MapSet.new([
                        "urn:oid:2.999.eht.station.StatutoryRegistry",
                        "urn:oid:2.999.eht.station.RegulatoryDisclosure",
                        "urn:oid:2.999.eht.station.JudicialDocket",
                        "urn:oid:2.999.eht.station.PublicInfrastructure",
                        "urn:oid:2.999.eht.station.GovernanceNetwork",
                        "urn:oid:2.999.eht.station.TemporalCadence"
                      ])

  @legacy_bcr_tokens [
    "whatsapp",
    "salesforce",
    "hubspot",
    "servicetitan",
    "quickbooks",
    "form2553",
    "form8832",
    "form1040",
    "form1120",
    "form990",
    "irs_portal"
  ]

  # ============================================================================
  # 1. CORE RFC-BCR-0001 (BCR-E001 .. BCR-E015)
  # ============================================================================

  @doc "Evaluates a core `RFC-BCR-0001` commercial transition (`BCR-E001`..`BCR-E015`)."
  @spec admit_bcr_transition(map(), map(), keyword()) :: {:ok, map()} | {:error, atom()} | {:error, atom(), map()}
  def admit_bcr_transition(tx, ctx, opts \\ []) when is_map(tx) and is_map(ctx) do
    pinned_vocab = Map.get(ctx, :pinned_vocab_ni)

    curr_epoch =
      case Map.fetch(ctx, :current_epoch_seq) do
        {:ok, e} when is_integer(e) and e >= 0 -> e
        _ -> nil
      end

    prev_ni = Map.get(ctx, :prev_receipt_ni)
    stature_points = Map.get(tx, :equal_business_stature_points, 0)
    denom =
      case Map.fetch(tx, :metering_denominator) do
        {:ok, d} -> d
        :error -> nil
      end

    cond do
      ReceiptSeal.contains_float?(tx) or not is_integer(denom) or denom <= 0 ->
        {:error, :bcr_e012}

      not valid_predicate_iris?(tx) ->
        {:error, :bcr_e001}

      not (is_binary(pinned_vocab) and pinned_vocab != "" and
               Map.get(tx, :loaded_vocab_ni) == pinned_vocab) ->
        {:error, :bcr_e002}

      not is_integer(curr_epoch) or Map.fetch(tx, :proposed_epoch_seq) != {:ok, curr_epoch + 1} ->
        {:error, :bcr_e003}

      Map.fetch(tx, :digest_alg) !== {:ok, "SHA-512"} or
          Map.fetch(tx, :sig_alg) !== {:ok, "ML-DSA-87"} ->
        {:error, :bcr_e004}

      not certified_earl?(tx) ->
        {:error, :bcr_e005}

      Map.get(tx, :sovereign_delta_source) == @g_shadow or
          Map.get(tx, :live_r2rml_verified, false) != true ->
        {:error, :bcr_e006}

      Map.get(tx, :legacy_attachment_indicator, false) == true or
        Map.get(tx, :detachment_attestation_valid, false) != true or
          ((not is_integer(stature_points) or stature_points < 4) and
             Map.get(tx, :outbound_dossier_requested, false) != true) ->
        {:error, :bcr_e007, %{disposition: :attached_parked, stature_points: stature_points}}

      Map.get(tx, :outbound_dossier_requested, false) == true and
          (Map.get(tx, :pull_or_warm_intro_verified, false) != true or
             not is_integer(stature_points) or stature_points < 4) ->
        {:error, :bcr_e008}

      Map.get(tx, :declared_license) != "urn:oid:2.999.lic.P28SIL" and
          Map.get(tx, :declared_license) != "urn:oid:2.999.lic.P28SIL_V3" ->
        {:error, :bcr_e009}

      Map.fetch(tx, :custody_balance_minor_units) !== {:ok, 0} or
          Map.get(tx, :pricing_model) != :flat_capability_lease ->
        {:error, :bcr_e010}

      Map.get(tx, :powl_acyclic, false) != true or
          Map.get(tx, :has_settlement_timeout_rollback, false) != true ->
        {:error, :bcr_e011}

      Map.get(tx, :shadow_contains_non_public_pii, false) == true or
          Map.get(tx, :dossier_contains_compartment_internal, false) == true ->
        {:error, :bcr_e013}

      legacy_token_present?(Map.get(tx, :artifact_tag, "")) ->
        {:error, :bcr_e014}

      Map.get(tx, :settlement_raw_artifact_anchored, false) != true or
          not valid_settlement_amounts?(tx) ->
        {:error, :bcr_e015}

      true ->
        ReceiptSeal.seal_receipt(
          "RFC-BCR-0001|RECEIPT|v1|",
          %{
            "spec_id" => "RFC-BCR-0001",
            "lease" => %{"epoch_seq" => curr_epoch + 1, "prev_receipt_ni" => prev_ni},
            "custody_balance_minor_units" => 0,
            "sovereign_authority" => true
          },
          opts
        )
    end
  end

  # ============================================================================
  # 2. AMENDMENT A2: EHT VLBI EXECUTIVE CAPACITY ESTIMATOR (BCR-E022 .. BCR-E025)
  # ============================================================================

  @doc """
  Computes exact-integer 3-station closure phase discrepancy `Δψ_ijk ∈ [0..5000]`
  from skew-symmetric phase observations `φ_ij, φ_jk, φ_ki ∈ Z_10000`.
  Gain-invariant under arbitrary station phase offsets `θ_m -> θ_m + Δθ`.
  """
  @spec closure_phase_ticks(integer(), integer(), integer()) :: non_neg_integer()
  def closure_phase_ticks(phi_ij, phi_jk, phi_ki)
      when is_integer(phi_ij) and is_integer(phi_jk) and is_integer(phi_ki) do
    psi = Integer.mod(phi_ij + phi_jk + phi_ki, 10_000)
    min(psi, 10_000 - psi)
  end

  @doc """
  Computes exact-integer reduced rational 4-station closure amplitude
  `A_ijkl = {num/gcd, den/gcd}` and ceiling basis-point deviation `δ_ijkl ∈ [0..10000]`.
  Gain-invariant under arbitrary positive integer station amplitude gains `|g_m| -> k*|g_m|`.
  """
  @spec closure_amplitude(pos_integer(), pos_integer(), pos_integer(), pos_integer()) ::
          %{rational: {pos_integer(), pos_integer()}, dev_bps: non_neg_integer()}
  def closure_amplitude(v_ij, v_kl, v_ik, v_jl)
      when is_integer(v_ij) and v_ij > 0 and is_integer(v_kl) and v_kl > 0 and
             is_integer(v_ik) and v_ik > 0 and is_integer(v_jl) and v_jl > 0 do
    num = v_ij * v_kl
    den = v_ik * v_jl
    g = Integer.gcd(num, den)
    r_num = div(num, g)
    r_den = div(den, g)
    mx = max(num, den)
    dev_bps = div(10_000 * abs(num - den) + mx - 1, mx)
    %{rational: {r_num, r_den}, dev_bps: dev_bps}
  end

  @doc """
  Evaluates a multi-station EHT shadow capacity assay (`BCR-E022`..`BCR-E024`).
  Returns `{:ok, assay_result}` with `"RFC-BCR-0001-A2|SHADOW-CAPACITY|v1|"`
  receipt, or `{:error, :bcr_e022 | :bcr_e023 | :bcr_e024 | :bcr_e012, detail}`.
  """
  @spec evaluate_eht_capacity(map(), keyword()) :: {:ok, map()} | {:error, atom(), map()}
  def evaluate_eht_capacity(assay, opts \\ []) when is_map(assay) do
    stations = Map.get(assay, :stations, [])
    baselines = Map.get(assay, :baselines, %{})
    triangles = Map.get(assay, :triangles, [])
    quadrangles = Map.get(assay, :quadrangles, [])
    b_total = Map.get(assay, :b_total_min_per_week)
    u_gap = Map.get(assay, :u_gap_min_per_week)
    delta_e = Map.get(assay, :delta_e_cutover_min_per_week)
    base_mass = Map.get(assay, :base_entity_mass_min_per_week)
    epoch_seq = Map.get(assay, :epoch_seq)
    turnaround = Map.get(assay, :turnaround_delegation)
    valid_stations_shape? = is_list(stations) and Enum.all?(stations, &is_map/1)
    n_stations = if valid_stations_shape?, do: length(stations), else: 0
    total_baselines = div(n_stations * (n_stations - 1), 2)

    station_ids = if valid_stations_shape?, do: Enum.map(stations, &Map.get(&1, :id)), else: []
    station_id_set = MapSet.new(station_ids)
    unique_station_ids? = Enum.all?(station_ids, &(not is_nil(&1))) and length(Enum.uniq(station_ids)) == n_stations

    station_oids = if valid_stations_shape?, do: Enum.map(stations, &Map.get(&1, :station_oid)), else: []
    unique_station_oids? = length(Enum.uniq(station_oids)) == n_stations
    all_public_stations? = Enum.all?(station_oids, &MapSet.member?(@valid_eht_stations, &1))

    distinct_authorities =
      if valid_stations_shape? do
        stations |> Enum.map(&Map.get(&1, :authority_root)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
      else
        []
      end

    valid_triangles? =
      is_list(triangles) and triangles != [] and
        Enum.all?(triangles, fn
          {i, j, k} ->
            length(Enum.uniq([i, j, k])) == 3 and
              Enum.all?([i, j, k], &MapSet.member?(station_id_set, &1))

          _ ->
            false
        end)

    valid_quadrangles? =
      is_list(quadrangles) and quadrangles != [] and
        Enum.all?(quadrangles, fn
          {i, j, k, l} ->
            length(Enum.uniq([i, j, k, l])) == 4 and
              Enum.all?([i, j, k, l], &MapSet.member?(station_id_set, &1))

          _ ->
            false
        end)

    cond do
      ReceiptSeal.contains_float?(assay) ->
        {:error, :bcr_e012, %{reason: :float_in_eht_assay}}

      # BCR-E024: Single-station bypass, B_total > 3600, or missing/negative/non-integer capacity bounds
      Map.get(assay, :uses_raw_single_station_score, false) == true or
        not is_integer(b_total) or b_total <= 0 or b_total > 3600 or
        not is_integer(u_gap) or u_gap < 0 or
        not is_integer(base_mass) or base_mass < 0 or
          not is_integer(delta_e) or delta_e <= 0 ->
        {:error, :bcr_e024, %{reason: :single_station_or_gap_honesty_violation}}

      # BCR-E024: Required non-negative integer epoch_seq
      not is_integer(epoch_seq) or epoch_seq < 0 ->
        {:error, :bcr_e024, %{reason: :missing_or_invalid_epoch_seq}}

      # BCR-E023: N >= 4 independent public stations with unique station_oid/id, distinct authority roots, valid triangles & >= 1 closed quadrangle
      not valid_stations_shape? or n_stations < 4 or not unique_station_ids? or
        not unique_station_oids? or not all_public_stations? or
          length(distinct_authorities) < n_stations or not valid_triangles? or not valid_quadrangles? ->
        {:error, :bcr_e023, %{reason: :insufficient_independent_stations}}

      true ->
        case canonicalize_baselines(baselines, station_id_set) do
          {:error, reason} ->
            {:error, :bcr_e024, %{reason: reason}}

          {:ok, norm_baselines} ->
            sampled_baselines = map_size(norm_baselines)

            if (sampled_baselines < total_baselines and u_gap <= 0) or
                 not required_edges_present?(norm_baselines, triangles, quadrangles) do
              {:error, :bcr_e024, %{reason: :single_station_or_gap_honesty_violation}}
            else
              phase_discs =
                Enum.map(triangles, fn {i, j, k} ->
                  phi_ij = fetch_phase(norm_baselines, i, j)
                  phi_jk = fetch_phase(norm_baselines, j, k)
                  phi_ki = fetch_phase(norm_baselines, k, i)
                  closure_phase_ticks(phi_ij, phi_jk, phi_ki)
                end)

              amp_results =
                Enum.map(quadrangles, fn {i, j, k, l} ->
                  closure_amplitude(
                    fetch_amp(norm_baselines, i, j),
                    fetch_amp(norm_baselines, k, l),
                    fetch_amp(norm_baselines, i, k),
                    fetch_amp(norm_baselines, j, l)
                  )
                end)

              max_phase = if phase_discs == [], do: 0, else: Enum.max(phase_discs)
              max_amp_dev = if amp_results == [], do: 0, else: Enum.max(Enum.map(amp_results, & &1.dev_bps))

              l_obs = base_mass + div(max_phase * 2, 5) + div(max_amp_dev, 5)

              eta_min_bps = div(10_000 * l_obs, b_total)
              eta_max_bps = div(10_000 * (l_obs + u_gap) + b_total - 1, b_total)
              b_free_max = max(0, b_total - l_obs)
              b_free_min = max(0, b_total - (l_obs + u_gap))

              trapped? = eta_min_bps >= 10_000 or b_free_max < delta_e

              op_b_free = if is_map(turnaround), do: Map.get(turnaround, :operator_b_free_min, 0), else: 0
              op_authority = if is_map(turnaround), do: Map.get(turnaround, :authority_root), else: nil

              valid_turnaround? =
                is_map(turnaround) and Map.get(turnaround, :signed_by_independent_operator, false) == true and
                  is_integer(op_b_free) and op_b_free > 0 and op_b_free <= 3600 and
                  op_b_free >= delta_e and
                  is_binary(op_authority) and String.trim(op_authority) != "" and
                  not Enum.member?(distinct_authorities, op_authority)

              classification =
                cond do
                  trapped? and not valid_turnaround? -> :horizon_trapped
                  eta_max_bps < 7000 and b_free_min >= delta_e -> :escape_velocity_eligible
                  true -> :indeterminate_gap_bound
                end

              summary = %{
                classification: classification,
                sovereign_authority: false,
                assurance_tier: "urn:oid:2.999.obs.tier.SHADOW_ADVISORY_ONLY",
                closure_phases: phase_discs,
                closure_amplitudes: amp_results,
                max_closure_phase_ticks: max_phase,
                max_closure_amp_dev_bps: max_amp_dev,
                l_obs_min_per_week: l_obs,
                u_gap_min_per_week: u_gap,
                eta_min_bps: eta_min_bps,
                eta_max_bps: eta_max_bps,
                b_free_max_min: b_free_max,
                b_free_min_min: b_free_min
              }

              if classification == :horizon_trapped do
                {:error, :bcr_e022, summary}
              else
                case ReceiptSeal.seal_receipt(
                       "RFC-BCR-0001-A2|SHADOW-CAPACITY|v1|",
                       %{
                         "spec_id" => "RFC-BCR-0001-A2",
                         "lease" => %{
                           "epoch_seq" => epoch_seq,
                           "prev_receipt_ni" => Map.get(assay, :prev_assay_ni)
                         },
                         "sovereign_authority" => false,
                         "classification" => Atom.to_string(classification),
                         "eta_min_bps" => eta_min_bps,
                         "eta_max_bps" => eta_max_bps
                       },
                       opts
                     ) do
                  {:ok, receipt} -> {:ok, Map.put(summary, :receipt, receipt)}
                  {:error, reason} -> {:error, reason, Map.put(summary, :reason, reason)}
                end
              end
            end
        end
    end
  end

  @doc "Enforces `BCR-E025`: refuses promoting any `SHADOW-CAPACITY` envelope into `O*_E` or bypassing 4/4 Equal Business Stature."
  @spec admit_sovereign_from_shadow(map(), map()) :: :ok | {:error, atom()}
  def admit_sovereign_from_shadow(envelope, gate_ctx) when is_map(envelope) and is_map(gate_ctx) do
    stature = Map.get(gate_ctx, :equal_business_stature_points)

    cond do
      ReceiptSeal.contains_float?(envelope) or ReceiptSeal.contains_float?(gate_ctx) ->
        {:error, :bcr_e012}

      shadow_envelope?(envelope) or not sovereign_authority_granted?(envelope) or
          not sovereign_domain_separator?(envelope) ->
        {:error, :bcr_e025}

      not is_integer(stature) or stature < 4 or
          Map.get(gate_ctx, :pull_or_warm_intro_verified) !== true ->
        {:error, :bcr_e025}

      true ->
        :ok
    end
  end

  # ---- internal helpers ----

  defp sovereign_authority_granted?(env) when is_map(env) do
    case {Map.fetch(env, :sovereign_authority), Map.fetch(env, "sovereign_authority")} do
      {{:ok, true}, :error} -> true
      {:error, {:ok, true}} -> true
      {{:ok, true}, {:ok, true}} -> true
      _ -> false
    end
  end

  defp sovereign_domain_separator?(env) when is_map(env) do
    case {Map.fetch(env, :domain_separator), Map.fetch(env, "domain_separator")} do
      {{:ok, sep}, :error} -> valid_sovereign_separator?(sep)
      {:error, {:ok, sep}} -> valid_sovereign_separator?(sep)
      {{:ok, sep}, {:ok, sep}} -> valid_sovereign_separator?(sep)
      _ -> false
    end
  end

  defp valid_sovereign_separator?(sep) do
    is_binary(sep) and
      sep in ["RFC-BCR-0001|RECEIPT|v1|", "RFC-HOR-0001|ORACLE-RECEIPT|v1|"]
  end

  defp shadow_envelope?(env) when is_map(env) do
    Map.get(env, "domain_separator") == "RFC-BCR-0001-A2|SHADOW-CAPACITY|v1|" or
      Map.get(env, :domain_separator) == "RFC-BCR-0001-A2|SHADOW-CAPACITY|v1|" or
      Map.get(env, "assurance_tier") == "urn:oid:2.999.obs.tier.SHADOW_ADVISORY_ONLY" or
      Map.get(env, :assurance_tier) == "urn:oid:2.999.obs.tier.SHADOW_ADVISORY_ONLY" or
      Map.get(env, "sovereign_authority") == false or
      Map.get(env, :sovereign_authority) == false or
      Enum.any?([Map.get(env, :receipt), Map.get(env, "receipt")], &(is_map(&1) and shadow_envelope?(&1)))
  end

  defp canonical_pair(a, b), do: if(a <= b, do: {a, b}, else: {b, a})

  defp canonicalize_baselines(baselines, station_id_set) when is_map(baselines) do
    Enum.reduce_while(baselines, {:ok, %{}}, fn
      {{a, b}, %{phi: phi, v: v}}, {:ok, acc}
      when a != b and is_integer(phi) and is_integer(v) and v > 0 ->
        if MapSet.member?(station_id_set, a) and MapSet.member?(station_id_set, b) do
          pair = canonical_pair(a, b)
          norm_phi = if a <= b, do: phi, else: -phi

          if Map.has_key?(acc, pair) do
            {:halt, {:error, :duplicate_undirected_baseline}}
          else
            {:cont, {:ok, Map.put(acc, pair, %{phi: norm_phi, v: v})}}
          end
        else
          {:halt, {:error, :unknown_baseline_station}}
        end

      _, _acc ->
        {:halt, {:error, :invalid_baseline_entry}}
    end)
  end

  defp canonicalize_baselines(_, _station_id_set), do: {:error, :invalid_baselines}

  defp required_edges_present?(norm_baselines, triangles, quadrangles) do
    tri_edges = Enum.flat_map(triangles, fn {i, j, k} -> [{i, j}, {j, k}, {k, i}] end)
    quad_edges = Enum.flat_map(quadrangles, fn {i, j, k, l} -> [{i, j}, {k, l}, {i, k}, {j, l}] end)

    Enum.all?(tri_edges ++ quad_edges, fn {a, b} ->
      Map.has_key?(norm_baselines, canonical_pair(a, b))
    end)
  end

  defp fetch_phase(baselines, i, j) do
    if i <= j do
      Map.fetch!(baselines, {i, j}).phi
    else
      -Map.fetch!(baselines, {j, i}).phi
    end
  end

  defp fetch_amp(baselines, i, j) do
    Map.fetch!(baselines, canonical_pair(i, j)).v
  end

  defp valid_predicate_iris?(tx) do
    case Map.fetch(tx, :predicate_iris) do
      {:ok, iris} when is_list(iris) and iris != [] ->
        Enum.all?(iris, &ReceiptSeal.public_iri?/1)

      _ ->
        false
    end
  end

  defp valid_settlement_amounts?(tx) do
    case {Map.fetch(tx, :settled_amount_minor_units), Map.fetch(tx, :agreed_fee_minor_units)} do
      {{:ok, settled}, {:ok, agreed}}
      when is_integer(settled) and is_integer(agreed) and agreed > 0 and settled >= agreed ->
        true

      _ ->
        false
    end
  end

  defp certified_earl?(tx) do
    case Map.get(tx, :earl_admission) do
      admission when is_map(admission) -> match?({:admit, _}, Ingress.quarantine(admission))
      _ -> false
    end
  end

  defp legacy_token_present?(tag) do
    s = String.downcase(to_string(tag))
    Enum.any?(@legacy_bcr_tokens, &String.contains?(s, &1))
  end
end
