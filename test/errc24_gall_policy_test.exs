# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc24GallPolicyTest do
  use ExUnit.Case, async: true

  alias AshA2A.Gall.Closure.{ProducerPolicy, ReplayGuard, SemanticSubjectPolicy}

  @sha "0123456789abcdef0123456789abcdef01234567"

  describe "SemanticSubjectPolicy" do
    test "refuses nil and empty subject even when allow-list holds nil and empty entries" do
      allowed = [nil, "", "sha256:abc"]

      for subject <- [nil, ""] do
        candidate = %{semantic_subject_digest: subject}

        assert {:error, {:refused_gall, :semantic_subject_policy, :missing_subject}} =
                 SemanticSubjectPolicy.admit(candidate, allowed)
      end

      assert {:error, {:refused_gall, :semantic_subject_policy, :missing_subject}} =
               SemanticSubjectPolicy.admit(%{}, allowed)
    end

    test "admits a listed subject and refuses an unlisted one" do
      candidate = %{semantic_subject_digest: "sha256:abc"}
      assert {:ok, ^candidate} = SemanticSubjectPolicy.admit(candidate, [nil, "sha256:abc"])

      assert {:error,
              {:refused_gall, :semantic_subject_policy, {:subject_not_admitted, "sha256:abc"}}} =
               SemanticSubjectPolicy.admit(candidate, [nil, "sha256:other"])
    end
  end

  describe "ProducerPolicy" do
    test "refuses nil/empty repository even when the allow-list has a nil key" do
      allowed = %{nil => @sha, "" => @sha, "org/repo" => @sha}

      for repo <- [nil, ""] do
        candidate = %{producer_repository: repo, producer_sha: @sha}

        assert {:error, {:refused_gall, :producer_policy, :missing_producer_repository}} =
                 ProducerPolicy.admit(candidate, allowed)
      end
    end

    test "refuses nil/empty sha even when the allow-list pins nil" do
      allowed = %{"org/repo" => nil}

      for sha <- [nil, ""] do
        candidate = %{producer_repository: "org/repo", producer_sha: sha}

        assert {:error, {:refused_gall, :producer_policy, :missing_producer_sha}} =
                 ProducerPolicy.admit(candidate, allowed)
      end
    end

    test "admits exact repo+sha, refuses mismatch and unknown repo" do
      allowed = %{"org/repo" => @sha}
      ok = %{producer_repository: "org/repo", producer_sha: @sha}
      assert {:ok, ^ok} = ProducerPolicy.admit(ok, allowed)

      assert {:error, {:refused_gall, :producer_policy, {:sha_mismatch, @sha, "deadbeef"}}} =
               ProducerPolicy.admit(%{ok | producer_sha: "deadbeef"}, allowed)

      assert {:error, {:refused_gall, :producer_policy, {:repository_not_admitted, "x/y"}}} =
               ProducerPolicy.admit(%{ok | producer_repository: "x/y"}, allowed)
    end
  end

  describe "ReplayGuard" do
    test "refuses a nil idempotency key regardless of the previous receipt" do
      previous = %{command_id: "c1", actuation_id: "a1", idempotency_key: nil}
      current = %{command_id: "c1", actuation_id: "a1", idempotency_key: nil}

      assert {:error, {:refused_gall, :replay_guard, :missing_idempotency_key}} =
               ReplayGuard.classify(previous, current)

      assert {:error, {:refused_gall, :replay_guard, :missing_idempotency_key}} =
               ReplayGuard.classify(%{idempotency_key: "k"}, %{command_id: "c2"})
    end

    test "classifies exact replay, distinct, and conflicting effects" do
      prev = %{command_id: "c1", actuation_id: "a1", idempotency_key: "k1"}

      assert {:ok, :exact_replay} = ReplayGuard.classify(prev, prev)

      assert {:ok, :distinct} =
               ReplayGuard.classify(prev, %{
                 command_id: "c2",
                 actuation_id: "a2",
                 idempotency_key: "k2"
               })

      assert {:error, {:refused_gall, :replay_guard, :command_rebound_to_new_effect}} =
               ReplayGuard.classify(prev, %{
                 command_id: "c1",
                 actuation_id: "a2",
                 idempotency_key: "k2"
               })

      assert {:error, {:refused_gall, :replay_guard, :actuation_identity_conflict}} =
               ReplayGuard.classify(prev, %{
                 command_id: "c2",
                 actuation_id: "a1",
                 idempotency_key: "k2"
               })
    end
  end
end
