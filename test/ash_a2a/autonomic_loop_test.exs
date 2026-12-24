# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AutonomicLoopTest do
  @moduledoc """
  ExUnit court for `AshA2A.AutonomicLoop` (`v26.12.19` closed 5-stage autonomic
  cybernetic loop contract and A2A `3 -> 4` admission guard).

  Covers all 16 canonical vectors from `affidavit.autonomic_loop.v1`
  (5 positive transitions + 11 negative refusals), precedence edge cases,
  u64 boundary conditions, and the A2A `3 -> 4` actuation boundary.
  """

  use ExUnit.Case, async: true

  alias AshA2A.ArrowBlackboard
  alias AshA2A.AutonomicLoop

  @u64_max 0xFFFF_FFFF_FFFF_FFFF

  @canonical_vectors [
    # 5 positive transitions
    {:sense_to_plan, 1, 2, 1, 1, 1, :ok},
    {:plan_to_admit, 2, 3, 1, 1, 1, :ok},
    {:admit_to_actuate, 3, 4, 1, 1, 1, :ok},
    {:actuate_to_receipt, 4, 5, 1, 1, 1, :ok},
    {:receipt_wrap_sense, 5, 1, 1, 2, 1, :ok},
    # 11 negative refusals
    {:epoch_zero, 1, 2, 0, 0, 1, {:error, 0xE546}},
    {:stale_epoch_wrap, 5, 1, 1, 1, 1, {:error, 0xE546}},
    {:skipped_epoch_intra, 1, 2, 1, 2, 1, {:error, 0xE546}},
    {:u64_max_wrap_overflow, 5, 1, @u64_max, @u64_max, 1, {:error, 0xE546}},
    {:skip_1_to_4, 1, 4, 1, 1, 1, {:error, 0xE547}},
    {:reverse_4_to_2, 4, 2, 1, 1, 1, {:error, 0xE547}},
    {:self_loop_1_to_1, 1, 1, 1, 1, 1, {:error, 0xE547}},
    {:invalid_stage_6, 5, 6, 1, 1, 1, {:error, 0xE547}},
    {:refuse_at_actuate_0xe812, 3, 4, 1, 1, 2, {:error, 0xE812}},
    {:partial_at_actuate_0xe812, 3, 4, 1, 1, 3, {:error, 0xE812}},
    {:invalid_kappa_0_0xe501, 3, 4, 1, 1, 0, {:error, 0xE501}}
  ]

  describe "canonical contract metadata" do
    test "pins 5 stages, 3 kappa verdicts, existing RefusalCode variants, and standing ceiling" do
      assert AutonomicLoop.contract_version() == "v26.12.19"

      assert AutonomicLoop.stages() == %{
               1 => "Sense(OCEL2)",
               2 => "Plan(HTN-FOND/POWL2)",
               3 => "Admit(Kappa/Lease)",
               4 => "Actuate(A2A/MCP)",
               5 => "Receipt(Feedback)"
             }

      assert AutonomicLoop.kappa_verdicts() == %{
               1 => "Admit",
               2 => "Refuse",
               3 => "Partial"
             }

      assert AutonomicLoop.refusal_codes() == %{
               0xE501 => :E501BadEnvelope,
               0xE546 => :E546StaleOrDestroyedEpoch,
               0xE547 => :E547BrokenCausalLink,
               0xE812 => :E812IfrRefusal,
               0xEB0A => :EB0AEdgeTransportViolation,
               0xEB10 => :EB10BlackboardAlignment
             }

      assert AutonomicLoop.standing_metadata() == %{
               standing: :partial_alive,
               ga_eligible: false,
               implementation_tier: :paper_first_private_impl,
               foss_steward_exemption_claimed: false
             }

      assert AutonomicLoop.stage_name(1) == {:ok, "Sense(OCEL2)"}
      assert AutonomicLoop.stage_name(6) == {:error, 0xE547}
      assert AutonomicLoop.kappa_name(1) == {:ok, "Admit"}
      assert AutonomicLoop.kappa_name(0) == {:error, 0xE501}
    end
  end

  describe "all 16 canonical affidavit.autonomic_loop.v1 vectors" do
    test "validates every one of the 16 canonical vectors (5 positive + 11 negative)" do
      assert length(@canonical_vectors) == 16

      for {id, from_stage, to_stage, from_epoch, to_epoch, kappa, expected} <- @canonical_vectors do
        actual =
          AutonomicLoop.validate_transition(from_stage, to_stage, from_epoch, to_epoch, kappa)

        assert actual == expected,
               "vector #{id} expected #{inspect(expected)}, got #{inspect(actual)}"

        assert AutonomicLoop.validate_loop_transition(
                 from_stage,
                 to_stage,
                 from_epoch,
                 to_epoch,
                 kappa
               ) == expected
      end
    end
  end

  describe "fail-closed precedence and boundary conditions" do
    test "non-3->4 transitions permit Refuse (2) and Partial (3) kappa verdicts" do
      assert AutonomicLoop.validate_transition(1, 2, 2, 2, 2) == :ok
      assert AutonomicLoop.validate_transition(2, 3, 2, 2, 3) == :ok
      assert AutonomicLoop.validate_transition(4, 5, 2, 2, 3) == :ok
      assert AutonomicLoop.validate_transition(5, 1, 2, 3, 2) == :ok
    end

    test "rule precedence: stage bounds -> kappa bounds -> epoch bounds -> intra/wrap -> causal" do
      # Stage invalid overrides bad kappa (0) and zero epochs
      assert AutonomicLoop.validate_transition(0, 2, 0, 0, 0) == {:error, 0xE547}
      assert AutonomicLoop.validate_transition(1, 6, 0, 0, 0) == {:error, 0xE547}
      assert AutonomicLoop.validate_transition(:sense, 2, 1, 1, 1) == {:error, 0xE547}

      # Kappa invalid overrides zero epochs and broken intra-stage links
      assert AutonomicLoop.validate_transition(1, 4, 0, 0, 0) == {:error, 0xE501}
      assert AutonomicLoop.validate_transition(3, 4, 0, 0, 4) == {:error, 0xE501}
      assert AutonomicLoop.validate_transition(1, 2, 1, 1, :admit) == {:error, 0xE501}

      # Zero/out-of-range epochs override broken causal link when stages & kappa are valid
      assert AutonomicLoop.validate_transition(1, 4, 0, 1, 1) == {:error, 0xE546}
      assert AutonomicLoop.validate_transition(1, 2, 1, 0, 1) == {:error, 0xE546}
      assert AutonomicLoop.validate_transition(1, 2, -1, -1, 1) == {:error, 0xE546}
      assert AutonomicLoop.validate_transition(1, 2, @u64_max + 1, @u64_max + 1, 1) ==
               {:error, 0xE546}

      # Intra-epoch mismatch overrides 3->4 kappa refusal
      assert AutonomicLoop.validate_transition(3, 4, 1, 2, 2) == {:error, 0xE546}
    end

    test "u64_max intra-stage and wrap-to-u64_max succeed while u64_max+1 overflows refuse" do
      assert AutonomicLoop.validate_transition(5, 1, @u64_max - 1, @u64_max, 1) == :ok
      assert AutonomicLoop.validate_transition(1, 2, @u64_max, @u64_max, 1) == :ok
      assert AutonomicLoop.validate_transition(3, 4, @u64_max, @u64_max, 1) == :ok
      assert AutonomicLoop.validate_transition(5, 1, @u64_max, @u64_max + 1, 1) == {:error, 0xE546}
    end
  end

  describe "A2A 3 -> 4 admission guard" do
    test "admits valid TLS-terminated kappa=1 transition with aligned 64-byte AOSL header" do
      {:ok, valid_aosl} = ArrowBlackboard.encode_header(192, 4096)

      assert AutonomicLoop.guard_a2a_actuation(true, 1, valid_aosl) == :ok
      assert AutonomicLoop.verify_actuate_stage_allowed(true, 1, valid_aosl) == :ok
      assert AutonomicLoop.guard_a2a_actuation(1, 1, 1, true, valid_aosl) == :ok
    end

    test "refuses missing outer TLS termination with 0xEB0A before AOSL validation" do
      bad_aosl = <<"XXXX", 0::size(480)>>

      assert AutonomicLoop.guard_a2a_actuation(false, 0, bad_aosl) == {:error, 0xEB0A}
      assert AutonomicLoop.guard_a2a_actuation(false, 2, bad_aosl) == {:error, 0xEB0A}
      assert AutonomicLoop.guard_a2a_actuation(nil, 1, bad_aosl) == {:error, 0xEB0A}
      assert AutonomicLoop.guard_a2a_actuation(1, 1, 1, false, bad_aosl) == {:error, 0xEB0A}
    end

    test "refuses bad kappa (0xE501), Refuse/Partial kappa (0xE812), and bad AOSL (0xEB10)" do
      {:ok, valid_aosl} = ArrowBlackboard.encode_header(192, 4096)
      bad_aosl = <<"XXXX", 0::size(480)>>

      assert AutonomicLoop.guard_a2a_actuation(true, 0, bad_aosl) == {:error, 0xE501}
      assert AutonomicLoop.guard_a2a_actuation(true, 4, bad_aosl) == {:error, 0xE501}
      assert AutonomicLoop.guard_a2a_actuation(true, 2, bad_aosl) == {:error, 0xE812}
      assert AutonomicLoop.guard_a2a_actuation(true, 3, bad_aosl) == {:error, 0xE812}
      assert AutonomicLoop.guard_a2a_actuation(true, 1, bad_aosl) == {:error, 0xEB10}
      assert AutonomicLoop.guard_a2a_actuation(true, 1, <<>>) == {:error, 0xEB10}

      assert AutonomicLoop.guard_a2a_actuation(1, 1, 0, true, valid_aosl) == {:error, 0xE501}
      assert AutonomicLoop.guard_a2a_actuation(1, 2, 1, true, valid_aosl) == {:error, 0xE546}
      assert AutonomicLoop.guard_a2a_actuation(1, 1, 2, true, valid_aosl) == {:error, 0xE812}
      assert AutonomicLoop.guard_a2a_actuation(1, 1, 3, true, valid_aosl) == {:error, 0xE812}
      assert AutonomicLoop.guard_a2a_actuation(1, 1, 1, true, bad_aosl) == {:error, 0xEB10}
    end
  end
end
