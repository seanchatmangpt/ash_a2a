# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AutonomicLoop do
  @moduledoc """
  Canonical `v26.12.19` closed 5-stage autonomic cybernetic loop contract and
  A2A `3 -> 4` (`Admit -> Actuate`) admission guard for `AshA2A`.

  Pure Elixir with zero external dependencies and zero `mix.exs` changes.
  Uses existing `RefusalCode` hex variants only:

    * `0xE501` (`E501BadEnvelope`) — `kappa` outside `1..3` or malformed envelope
    * `0xE546` (`E546StaleOrDestroyedEpoch`) — zero/overflowed/mismatched epoch
    * `0xE547` (`E547BrokenCausalLink`) — stage outside `1..5` or illegal stage jump
    * `0xE812` (`E812IfrRefusal`) — `3 -> 4` actuation with `kappa` `Refuse` (`2`) or `Partial` (`3`)
    * `0xEB0A` (`EB0AEdgeTransportViolation`) — missing outer TLS termination at `3 -> 4`
    * `0xEB10` (`EB10BlackboardAlignment`) — invalid 64-byte `AOSL` header at `3 -> 4`

  ## Closed 5-Stage Topology

    1. `1` — `Sense(OCEL2)`
    2. `2` — `Plan(HTN-FOND/POWL2)`
    3. `3` — `Admit(Kappa/Lease)`
    4. `4` — `Actuate(A2A/MCP)`
    5. `5` — `Receipt(Feedback)`

  ## Standing Ceiling

  `PARTIAL_ALIVE`, `ga_eligible = false`, `PAPER_FIRST_PRIVATE_IMPL`,
  `foss_steward_exemption_claimed = false`.
  """

  alias AshA2A.ArrowBlackboard

  @contract_version "v26.12.19"
  @u64_max 0xFFFF_FFFF_FFFF_FFFF

  # Closed 5-stage discriminants (u8)
  @stage_sense 1
  @stage_plan 2
  @stage_admit 3
  @stage_actuate 4
  @stage_receipt 5

  # KappaVerdict discriminants (u8)
  @kappa_admit 1
  @kappa_refuse 2
  @kappa_partial 3

  # Existing RefusalCode hex codes only
  @e501_bad_envelope 0xE501
  @e546_stale_or_destroyed_epoch 0xE546
  @e547_broken_causal_link 0xE547
  @e812_ifr_refusal 0xE812
  @eb0a_edge_transport_violation 0xEB0A
  @eb10_blackboard_alignment 0xEB10

  @stages %{
    @stage_sense => "Sense(OCEL2)",
    @stage_plan => "Plan(HTN-FOND/POWL2)",
    @stage_admit => "Admit(Kappa/Lease)",
    @stage_actuate => "Actuate(A2A/MCP)",
    @stage_receipt => "Receipt(Feedback)"
  }

  @kappa_verdicts %{
    @kappa_admit => "Admit",
    @kappa_refuse => "Refuse",
    @kappa_partial => "Partial"
  }

  @refusal_codes %{
    @e501_bad_envelope => :E501BadEnvelope,
    @e546_stale_or_destroyed_epoch => :E546StaleOrDestroyedEpoch,
    @e547_broken_causal_link => :E547BrokenCausalLink,
    @e812_ifr_refusal => :E812IfrRefusal,
    @eb0a_edge_transport_violation => :EB0AEdgeTransportViolation,
    @eb10_blackboard_alignment => :EB10BlackboardAlignment
  }

  @type stage :: 1 | 2 | 3 | 4 | 5
  @type kappa_verdict :: 1 | 2 | 3
  @type refusal_code :: 0xE501 | 0xE546 | 0xE547 | 0xE812 | 0xEB0A | 0xEB10

  @doc "Canonical contract version (`\"v26.12.19\"`)."
  @spec contract_version() :: binary()
  def contract_version, do: @contract_version

  @doc "Canonical closed 5-stage map (`1..5` -> stage label)."
  @spec stages() :: %{required(stage()) => binary()}
  def stages, do: @stages

  @doc "Canonical `KappaVerdict` map (`1..3` -> verdict label)."
  @spec kappa_verdicts() :: %{required(kappa_verdict()) => binary()}
  def kappa_verdicts, do: @kappa_verdicts

  @doc "Existing `RefusalCode` map (hex code -> variant atom)."
  @spec refusal_codes() :: %{required(refusal_code()) => atom()}
  def refusal_codes, do: @refusal_codes

  @doc "Resolves a stage discriminant (`1..5`) to its canonical label or `{:error, 0xE547}`."
  @spec stage_name(term()) :: {:ok, binary()} | {:error, 0xE547}
  def stage_name(stage) do
    case Map.fetch(@stages, stage) do
      {:ok, name} -> {:ok, name}
      :error -> {:error, @e547_broken_causal_link}
    end
  end

  @doc "Resolves a `KappaVerdict` discriminant (`1..3`) to its label or `{:error, 0xE501}`."
  @spec kappa_name(term()) :: {:ok, binary()} | {:error, 0xE501}
  def kappa_name(kappa) do
    case Map.fetch(@kappa_verdicts, kappa) do
      {:ok, name} -> {:ok, name}
      :error -> {:error, @e501_bad_envelope}
    end
  end

  @doc """
  Standing ceiling metadata for `AshA2A.AutonomicLoop`.

  Pinned to `PARTIAL_ALIVE`, `ga_eligible: false`,
  `PAPER_FIRST_PRIVATE_IMPL`, `foss_steward_exemption_claimed: false`.
  """
  @spec standing_metadata() :: %{
          standing: :partial_alive,
          ga_eligible: false,
          implementation_tier: :paper_first_private_impl,
          foss_steward_exemption_claimed: false
        }
  def standing_metadata do
    %{
      standing: :partial_alive,
      ga_eligible: false,
      implementation_tier: :paper_first_private_impl,
      foss_steward_exemption_claimed: false
    }
  end

  @doc """
  Exact fail-closed transition law for the closed 5-stage autonomic loop:

    1. `from_stage` not in `1..5` or `to_stage` not in `1..5` -> `{:error, 0xE547}` (`E547BrokenCausalLink`)
    2. `kappa` not in `1..3` -> `{:error, 0xE501}` (`E501BadEnvelope`)
    3. `from_epoch == 0` or `to_epoch == 0` (or outside `1..u64_max`) -> `{:error, 0xE546}` (`E546StaleOrDestroyedEpoch`)
    4. `5 -> 1` wrap requires `to_epoch == from_epoch + 1` with no `u64` overflow, else `{:error, 0xE546}`
    5. `to_stage == from_stage + 1` requires `to_epoch == from_epoch` (else `{:error, 0xE546}`), and `3 -> 4` requires `kappa == 1` (else `{:error, 0xE812}` / `E812IfrRefusal`)
    6. Any other transition -> `{:error, 0xE547}` (`E547BrokenCausalLink`)
  """
  @spec validate_transition(term(), term(), term(), term(), term()) ::
          :ok | {:error, refusal_code()}
  def validate_transition(from_stage, to_stage, from_epoch, to_epoch, kappa) do
    cond do
      not valid_stage?(from_stage) or not valid_stage?(to_stage) ->
        {:error, @e547_broken_causal_link}

      not valid_kappa?(kappa) ->
        {:error, @e501_bad_envelope}

      not valid_epoch?(from_epoch) or not valid_epoch?(to_epoch) ->
        {:error, @e546_stale_or_destroyed_epoch}

      from_stage == @stage_receipt and to_stage == @stage_sense ->
        if from_epoch < @u64_max and to_epoch == from_epoch + 1 do
          :ok
        else
          {:error, @e546_stale_or_destroyed_epoch}
        end

      to_stage == from_stage + 1 ->
        cond do
          to_epoch != from_epoch ->
            {:error, @e546_stale_or_destroyed_epoch}

          from_stage == @stage_admit and to_stage == @stage_actuate and kappa != @kappa_admit ->
            {:error, @e812_ifr_refusal}

          true ->
            :ok
        end

      true ->
        {:error, @e547_broken_causal_link}
    end
  end

  @doc "Canonical alias of `validate_transition/5` matching `validate_loop_transition`."
  @spec validate_loop_transition(term(), term(), term(), term(), term()) ::
          :ok | {:error, refusal_code()}
  def validate_loop_transition(from_stage, to_stage, from_epoch, to_epoch, kappa) do
    if valid_stage?(from_stage) and valid_stage?(to_stage) do
      validate_transition(from_stage, to_stage, from_epoch, to_epoch, kappa)
    else
      {:error, @e547_broken_causal_link}
    end
  end

  @doc """
  Fail-closed A2A `3 -> 4` (`Admit(Kappa/Lease) -> Actuate(A2A/MCP)`) admission guard.

  Evaluates in exact precedence:
    1. `outer_tls_terminated? !== true` -> `{:error, 0xEB0A}` (`EB0AEdgeTransportViolation`)
    2. `kappa` not in `1..3` -> `{:error, 0xE501}` (`E501BadEnvelope`)
    3. `kappa != 1` (`Refuse` = `2` or `Partial` = `3`) -> `{:error, 0xE812}` (`E812IfrRefusal`)
    4. Invalid 64-byte `AOSL` header (`AshA2A.ArrowBlackboard.decode_header/1`) -> `{:error, 0xEB10}` (`EB10BlackboardAlignment`)
  """
  @spec guard_a2a_actuation(term(), term(), term()) :: :ok | {:error, refusal_code()}
  def guard_a2a_actuation(outer_tls_terminated?, kappa, aosl_header) do
    cond do
      outer_tls_terminated? !== true ->
        {:error, @eb0a_edge_transport_violation}

      not valid_kappa?(kappa) ->
        {:error, @e501_bad_envelope}

      kappa != @kappa_admit ->
        {:error, @e812_ifr_refusal}

      true ->
        validate_aosl_header(aosl_header)
    end
  end

  @doc """
  Full `3 -> 4` (`Admit -> Actuate`) transition and A2A/blackboard admission guard.

  Enforces outer TLS termination (`0xEB0A`) before
  `validate_transition(3, 4, from_epoch, to_epoch, kappa)` and `AOSL` header
  validation (`0xEB10`), matching `guard_a2a_actuation/3` precedence.
  """
  @spec guard_a2a_actuation(term(), term(), term(), term(), term()) ::
          :ok | {:error, refusal_code()}
  def guard_a2a_actuation(from_epoch, to_epoch, kappa, outer_tls_terminated?, aosl_header) do
    if outer_tls_terminated? === true do
      with :ok <-
             validate_transition(@stage_admit, @stage_actuate, from_epoch, to_epoch, kappa) do
        guard_a2a_actuation(outer_tls_terminated?, kappa, aosl_header)
      end
    else
      {:error, @eb0a_edge_transport_violation}
    end
  end

  @doc "Parity alias of `guard_a2a_actuation/3`."
  @spec verify_actuate_stage_allowed(term(), term(), term()) :: :ok | {:error, refusal_code()}
  def verify_actuate_stage_allowed(outer_tls_terminated?, kappa, aosl_header) do
    if outer_tls_terminated? === true do
      guard_a2a_actuation(outer_tls_terminated?, kappa, aosl_header)
    else
      {:error, @eb0a_edge_transport_violation}
    end
  end

  defp valid_stage?(stage), do: is_integer(stage) and stage in @stage_sense..@stage_receipt

  defp valid_kappa?(kappa), do: is_integer(kappa) and kappa in @kappa_admit..@kappa_partial

  defp valid_epoch?(epoch), do: is_integer(epoch) and epoch >= 1 and epoch <= @u64_max

  defp validate_aosl_header(aosl_header) do
    case ArrowBlackboard.decode_header(aosl_header) do
      {:ok, _decoded} -> :ok
      {:error, _reason} -> {:error, @eb10_blackboard_alignment}
    end
  end
end
