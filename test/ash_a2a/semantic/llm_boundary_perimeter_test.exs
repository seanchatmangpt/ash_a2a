# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Semantic.LlmBoundaryPerimeterTest do
  use ExUnit.Case, async: true

  alias AshA2A.Semantic.LlmBoundary
  alias AshA2A.Semantic.Unknown
  alias AshA2A.Semantic.Unknown.Resolution

  defp unknown(class \\ "perimeter-class") do
    Unknown.declare(class, %{"subject" => "raw-llm-perimeter-subject"})
  end

  describe "parse_perimeter/3" do
    test "decodes clean JSON object string into a fenced candidate resolution" do
      raw = Jason.encode!(%{"proposal" => "reconcile invoice", "confidence" => 0.85})

      assert {:ok, %Resolution{} = resolution} =
               LlmBoundary.parse_perimeter(unknown(), :llm, raw)

      assert resolution.standing == :candidate
      assert resolution.authority == :none
      assert resolution.payload == %{"proposal" => "reconcile invoice", "confidence" => 0.85}
      assert :ok == LlmBoundary.fence(resolution)
    end

    test "wraps plain text (non-JSON) into a fenced candidate resolution" do
      raw = "Suggesting a reconciliation step for invoice #42."

      assert {:ok, %Resolution{} = resolution} =
               LlmBoundary.parse_perimeter(unknown(), :llm, raw)

      assert resolution.standing == :candidate
      assert resolution.authority == :none
      assert resolution.payload == %{"text" => raw}
      assert :ok == LlmBoundary.fence(resolution)
    end

    test "wraps clean JSON array into a fenced candidate resolution" do
      raw = Jason.encode!([%{"step" => "inspect"}, %{"step" => "summarize"}])

      assert {:ok, %Resolution{} = resolution} =
               LlmBoundary.parse_perimeter(unknown(), :llm, raw)

      assert resolution.standing == :candidate
      assert resolution.authority == :none

      assert resolution.payload == %{
               "decoded" => [%{"step" => "inspect"}, %{"step" => "summarize"}]
             }
    end

    test "refuses JSON object claiming admitted standing at the perimeter" do
      raw = Jason.encode!(%{"claim" => "verified", "standing" => "admitted"})

      assert {:error, %{code: :llm_standing_claim_refused, effect: :admit_fact, key: "standing"}} =
               LlmBoundary.parse_perimeter(unknown(), :llm, raw)
    end

    test "refuses JSON object with nested authority claim at the perimeter" do
      raw = Jason.encode!(%{"plan" => %{"authority" => %{"scope" => "*"}}})

      assert {:error,
              %{code: :llm_standing_claim_refused, effect: :grant_authority, key: "authority"}} =
               LlmBoundary.parse_perimeter(unknown(), :llm, raw)
    end

    test "refuses JSON array containing nested prohibited execution claim" do
      raw = Jason.encode!([%{"next" => %{"dispatch" => "AshA2A.Test.Fixture.Item.create"}}])

      assert {:error,
              %{
                code: :llm_standing_claim_refused,
                effect: :execute_consequential_do,
                key: "dispatch"
              }} =
               LlmBoundary.parse_perimeter(unknown(), :llm, raw)
    end

    test "refuses JSON object claiming canonical identity, state commit, rule promotion, or manifest edit" do
      cases = [
        {%{"graph_digest" => String.duplicate("a", 64)}, :create_canonical_identity,
         "graph_digest"},
        {%{"commit" => true}, :alter_canonical_state, "commit"},
        {%{"promote_rule" => "auto"}, :promote_own_rule, "promote_rule"},
        {%{"root_manifest" => %{"version" => "1"}}, :modify_root_manifest, "root_manifest"}
      ]

      for {payload, expected_effect, expected_key} <- cases do
        raw = Jason.encode!(payload)

        assert {:error,
                %{
                  code: :llm_standing_claim_refused,
                  effect: ^expected_effect,
                  key: ^expected_key
                }} =
                 LlmBoundary.parse_perimeter(unknown(), :llm, raw)
      end
    end

    test "fails closed on non-binary input" do
      assert {:error, %{code: :llm_output_not_a_string, payload: 123}} =
               LlmBoundary.parse_perimeter(unknown(), :llm, 123)
    end
  end
end
