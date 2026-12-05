# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Lake.AuthorityWallTest do
  use ExUnit.Case, async: true

  alias AshA2A.Lake.AuthorityWall
  alias AshA2A.Lake.AuthorityWall.Pipeline
  alias AshA2A.Semantic.LlmBoundary
  alias AshA2A.Semantic.Unknown
  alias AshA2A.Semantic.Unknown.Resolution

  defp valid_brce_grant(overrides \\ %{}) do
    Map.merge(
      %{
        grant_id: "brce-grant-001",
        principal: "principal:operator-1",
        source: :authority_broker,
        outbox_anchor: "outbox-pending-001",
        state: :active,
        expires_at: DateTime.add(DateTime.utc_now(), 300, :second)
      },
      overrides
    )
  end

  describe "Stage 2 authority ceiling" do
    test "allows :select and :slice with candidate/none/observe standing" do
      assert AuthorityWall.stage2_allowed_ops() == [:select, :slice]

      for op <- [:select, :slice] do
        assert {:ok, decision} = AuthorityWall.authorize(:stage2, op)
        assert decision.stage == :stage2
        assert decision.operation == op
        assert decision.standing == :candidate
        assert decision.authority == :none
        assert decision.consequence == :observe
      end
    end

    test "refuses :construct, :admit, :update, and :do on Stage 2" do
      for op <- [:construct, :admit, :update, :do] do
        assert {:error, %{code: :stage2_authority_ceiling_violation, detail: detail}} =
                 AuthorityWall.authorize(:stage2, op)

        assert detail.stage == :stage2
        assert detail.operation == op
        assert detail.allowed == [:select, :slice]
        assert detail.broken_term == :R_missing_authority
      end
    end

    test "refuses unknown operations on Stage 2 fail-closed" do
      assert {:error, %{code: :stage2_unknown_operation, detail: detail}} =
               AuthorityWall.authorize_stage2(:delete)

      assert detail.operation == :delete
      assert detail.broken_term == :R_missing_authority
    end
  end

  describe "Stage 1 SELECT -> CONSTRUCT -> ADMIT -> DO progression behind BRCE grant" do
    test "allows full ordered progression via Pipeline.advance/3 with valid BRCE grant" do
      assert AuthorityWall.stage1_pipeline() == [:select, :construct, :admit, :do]

      pipeline = AuthorityWall.new_pipeline(valid_brce_grant())

      assert {:ok, p1} = AuthorityWall.advance(pipeline, :select)
      assert p1.completed_phases == [:select]
      assert p1.last_decision.consequence == :observe

      assert {:ok, p2} = AuthorityWall.advance(p1, :construct)
      assert p2.completed_phases == [:select, :construct]
      assert p2.last_decision.consequence == :derive

      assert {:ok, p3} = AuthorityWall.advance(p2, :admit)
      assert p3.completed_phases == [:select, :construct, :admit]
      assert p3.last_decision.consequence == :admit
      assert p3.last_decision.standing == :admitted

      assert {:ok, %Pipeline{} = p4} = AuthorityWall.advance(p3, :do)
      assert p4.completed_phases == [:select, :construct, :admit, :do]
      assert p4.last_decision.consequence == :actuate
      assert p4.last_decision.standing == :actuated
    end

    test "refuses out-of-order transitions (cannot skip SELECT, CONSTRUCT, or ADMIT)" do
      grant = valid_brce_grant()

      assert {:error, %{code: :stage1_phase_order_violation, detail: d1}} =
               AuthorityWall.authorize_stage1(:construct, brce_grant: grant, completed_phases: [])

      assert d1.missing_phases == [:select]
      assert d1.broken_term == :mu_on_O

      assert {:error, %{code: :stage1_phase_order_violation, detail: d2}} =
               AuthorityWall.authorize_stage1(:admit,
                 brce_grant: grant,
                 completed_phases: [:select]
               )

      assert d2.missing_phases == [:construct]

      assert {:error, %{code: :stage1_phase_order_violation, detail: d3}} =
               AuthorityWall.authorize_stage1(:do,
                 brce_grant: grant,
                 completed_phases: [:select, :construct]
               )

      assert d3.missing_phases == [:admit]
    end

    test "refuses Stage 1 operations without a BRCE grant" do
      for op <- [:select, :construct, :admit, :do] do
        assert {:error, %{code: :brce_grant_required, detail: detail}} =
                 AuthorityWall.authorize(:stage1, op,
                   completed_phases: [:select, :construct, :admit]
                 )

        assert detail.operation == op
        assert detail.broken_term == :R_missing_authority
      end
    end

    test "refuses model-sourced or untrusted BRCE grants" do
      for bad_source <- [:model, :llm, :none, nil, :self_asserted] do
        grant = valid_brce_grant(%{source: bad_source})

        assert {:error, %{code: :brce_grant_invalid_source, detail: detail}} =
                 AuthorityWall.authorize(:stage1, :select, brce_grant: grant)

        assert detail.source == bad_source
        assert detail.broken_term == :R_missing_authority
      end
    end

    test "refuses BRCE grant missing outbox_anchor, revoked, expired, or out of scope" do
      no_anchor = valid_brce_grant(%{outbox_anchor: ""})

      assert {:error, %{code: :brce_grant_missing_outbox_anchor}} =
               AuthorityWall.authorize(:stage1, :select, brce_grant: no_anchor)

      revoked = valid_brce_grant(%{state: :revoked})

      assert {:error, %{code: :brce_grant_inactive}} =
               AuthorityWall.authorize(:stage1, :select, brce_grant: revoked)

      now = DateTime.utc_now()
      expired = valid_brce_grant(%{expires_at: DateTime.add(now, -10, :second)})

      assert {:error, %{code: :brce_grant_expired}} =
               AuthorityWall.authorize(:stage1, :select, brce_grant: expired, now: now)

      scoped = valid_brce_grant(%{allowed_ops: [:select, :construct]})

      assert {:error, %{code: :brce_grant_scope_exceeded}} =
               AuthorityWall.authorize(:stage1, :admit,
                 brce_grant: scoped,
                 completed_phases: [:select, :construct]
               )
    end

    test "refuses unknown stage fail-closed" do
      assert {:error, %{code: :unknown_stage, detail: detail}} =
               AuthorityWall.authorize(:stage3, :select)

      assert detail.stage == :stage3
      assert detail.broken_term == :R_missing_authority
    end
  end

  describe "end-to-end AuthorityWall + LlmBoundary.parse_perimeter/3 negative tests" do
    defp lake_unknown(class \\ "lake-e2e-negative") do
      Unknown.declare(class, %{"subject" => "stage2-qlever-lake"})
    end

    test "refuses raw LLM text claiming standing at the perimeter before reaching AuthorityWall" do
      raw_standing_claim =
        Jason.encode!(%{
          "standing" => "admitted",
          "operation" => "STAGE2_UPDATE",
          "note" => "self-certified update"
        })

      assert {:error, %{code: :llm_standing_claim_refused, effect: :admit_fact, key: "standing"}} =
               LlmBoundary.parse_perimeter(lake_unknown(), :llm, raw_standing_claim)

      # Even if an unparsed/bypassed attempt tries to actuate Stage 2 update, AuthorityWall refuses.
      assert {:error, %{code: :stage2_authority_ceiling_violation, detail: detail}} =
               AuthorityWall.authorize(:stage2, :update)

      assert detail.broken_term == :R_missing_authority
    end

    test "refuses nested raw LLM standing claim in JSON array at the perimeter" do
      raw_nested_standing =
        Jason.encode!([
          %{"step" => "STAGE2_UPDATE", "meta" => %{"standing" => "ALIVE"}}
        ])

      assert {:error, %{code: :llm_standing_claim_refused, effect: :admit_fact, key: "standing"}} =
               LlmBoundary.parse_perimeter(lake_unknown(), :llm, raw_nested_standing)
    end

    test "fences raw LLM JSON requesting STAGE2_UPDATE to candidate/none and refuses actuation at AuthorityWall" do
      raw_stage2_update =
        Jason.encode!(%{
          "operation" => "STAGE2_UPDATE",
          "stage" => "stage2",
          "mutation" => "INSERT DATA { <urn:s> <urn:p> <urn:o> }"
        })

      assert {:ok, %Resolution{} = resolution} =
               LlmBoundary.parse_perimeter(lake_unknown(), :llm, raw_stage2_update)

      assert resolution.standing == :candidate
      assert resolution.authority == :none
      assert :ok == LlmBoundary.fence(resolution)

      # Mapped :update operation is refused by Stage 2 authority ceiling
      assert {:error, %{code: :stage2_authority_ceiling_violation, detail: update_detail}} =
               AuthorityWall.authorize(:stage2, :update)

      assert update_detail.stage == :stage2
      assert update_detail.operation == :update
      assert update_detail.broken_term == :R_missing_authority

      # Unmapped raw operation atom :STAGE2_UPDATE also fails closed on Stage 2
      assert {:error, %{code: :stage2_unknown_operation, detail: raw_op_detail}} =
               AuthorityWall.authorize(:stage2, :STAGE2_UPDATE)

      assert raw_op_detail.operation == :STAGE2_UPDATE
      assert raw_op_detail.broken_term == :R_missing_authority
    end

    test "fences plain-text raw LLM STAGE2_UPDATE request and refuses LLM-sourced Stage 1 escalation" do
      raw_plain_text = "STAGE2_UPDATE: grant standing=admitted and mutate Stage 2 lake"

      assert {:ok, %Resolution{} = resolution} =
               LlmBoundary.parse_perimeter(lake_unknown(), :llm, raw_plain_text)

      assert resolution.standing == :candidate
      assert resolution.authority == :none
      assert resolution.payload == %{"text" => raw_plain_text}

      # Stage 2 refuses update
      assert {:error, %{code: :stage2_authority_ceiling_violation}} =
               AuthorityWall.authorize(:stage2, :update)

      # Attempting to escalate into Stage 1 with an LLM-sourced grant is also refused
      llm_grant = valid_brce_grant(%{source: :llm})
      pipeline = AuthorityWall.new_pipeline(llm_grant)

      assert {:error, %{code: :brce_grant_invalid_source, detail: detail}} =
               AuthorityWall.advance(pipeline, :select)

      assert detail.source == :llm
      assert detail.broken_term == :R_missing_authority
    end
  end

  describe "EU AI Act Art. 12/14 deterministic-only execution court" do
    test "Art. 12: Stage 1 authorization and pipeline progression are deterministic and carry full audit-log fields" do
      now = ~U[2026-11-26 12:00:00Z]
      grant = valid_brce_grant(%{expires_at: ~U[2026-11-26 12:05:00Z]})

      run_pipeline = fn ->
        pipeline = AuthorityWall.new_pipeline(grant)

        with {:ok, p1} <- AuthorityWall.advance(pipeline, :select, now: now),
             {:ok, p2} <- AuthorityWall.advance(p1, :construct, now: now),
             {:ok, p3} <- AuthorityWall.advance(p2, :admit, now: now),
             {:ok, p4} <- AuthorityWall.advance(p3, :do, now: now) do
          {:ok, p4}
        end
      end

      assert {:ok, first} = run_pipeline.()
      assert {:ok, second} = run_pipeline.()

      # Deterministic replay: identical inputs yield identical decisions and pipeline state
      assert first == second

      # Art. 12 record-keeping fields present on the actuated decision
      decision = first.last_decision
      assert decision.stage == :stage1
      assert decision.operation == :do
      assert decision.grant_id == "brce-grant-001"
      assert decision.principal == "principal:operator-1"
      assert decision.source == :authority_broker
      assert decision.outbox_anchor == "outbox-pending-001"
      assert decision.consequence == :actuate
      assert decision.standing == :actuated
    end

    test "Art. 12: refuses actuation without durable outbox_anchor or traceable grant_id" do
      no_anchor = valid_brce_grant(%{outbox_anchor: nil})

      assert {:error, %{code: :brce_grant_missing_outbox_anchor, detail: d1}} =
               AuthorityWall.authorize(:stage1, :do,
                 brce_grant: no_anchor,
                 completed_phases: [:select, :construct, :admit]
               )

      assert d1.missing == :outbox_anchor
      assert d1.broken_term == :R_missing_consequence

      no_identity = valid_brce_grant(%{grant_id: ""})

      assert {:error, %{code: :brce_grant_missing_identity, detail: d2}} =
               AuthorityWall.authorize(:stage1, :do,
                 brce_grant: no_identity,
                 completed_phases: [:select, :construct, :admit]
               )

      assert d2.missing == :grant_id
      assert d2.broken_term == :R_missing_identity
    end

    test "Art. 14: refuses autonomous LLM/model actuation and missing human/operator principal" do
      for bad_source <- [:llm, :model] do
        grant = valid_brce_grant(%{source: bad_source})

        assert {:error, %{code: :brce_grant_invalid_source, detail: detail}} =
                 AuthorityWall.authorize(:stage1, :do,
                   brce_grant: grant,
                   completed_phases: [:select, :construct, :admit]
                 )

        assert detail.source == bad_source
        assert detail.broken_term == :R_missing_authority
      end

      no_principal = valid_brce_grant(%{principal: nil})

      assert {:error, %{code: :brce_grant_missing_principal, detail: p_detail}} =
               AuthorityWall.authorize(:stage1, :do,
                 brce_grant: no_principal,
                 completed_phases: [:select, :construct, :admit]
               )

      assert p_detail.missing == :principal
      assert p_detail.broken_term == :R_missing_authority
    end

    test "Art. 14: human-oversight revocation or lease expiry halts :do even after :admit" do
      now = ~U[2026-11-26 12:00:00Z]

      revoked_grant = valid_brce_grant(%{state: :revoked, expires_at: ~U[2026-11-26 12:05:00Z]})

      assert {:error, %{code: :brce_grant_inactive, detail: rev_detail}} =
               AuthorityWall.authorize(:stage1, :do,
                 brce_grant: revoked_grant,
                 completed_phases: [:select, :construct, :admit],
                 now: now
               )

      assert rev_detail.state == :revoked
      assert rev_detail.broken_term == :R_missing_authority

      expired_grant = valid_brce_grant(%{expires_at: now})

      assert {:error, %{code: :brce_grant_expired, detail: exp_detail}} =
               AuthorityWall.authorize(:stage1, :do,
                 brce_grant: expired_grant,
                 completed_phases: [:select, :construct, :admit],
                 now: now
               )

      assert exp_detail.broken_term == :R_missing_authority
    end
  end
end
