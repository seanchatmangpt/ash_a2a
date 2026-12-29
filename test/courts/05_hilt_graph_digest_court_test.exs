# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.HiltGraphDigestCourtTest do
  @moduledoc """
  Court C05: `AshA2A.Hilt.WorkOrder` graph-digest checkpoint is fail-closed.

  A work order carrying a valid graph digest bound to a command whose
  semantic subject carries the same digest is admitted. A nil work-order
  digest, a nil subject digest, and a mismatched pair are each refused with a
  typed error. Digest format (sha256 prefix, 64 lowercase hex) is enforced at
  construction.
  """

  use ExUnit.Case, async: true

  alias AshA2A.{Command, SemanticSubject}
  alias AshA2A.Hilt.WorkOrder

  @ga "sha256:" <> String.duplicate("a", 64)
  @gb "sha256:" <> String.duplicate("b", 64)
  @gc "sha256:" <> String.duplicate("c", 64)
  @gd "sha256:" <> String.duplicate("d", 64)

  defp subject(graph_digest) do
    %SemanticSubject{
      graph_digest: graph_digest,
      projection_digest: @gb,
      manufacturer_digest: @gc,
      ephemeral?: false
    }
  end

  defp command(subject, id) do
    Command.new("AshA2A.Test.Fixture.Echo.read",
      command_id: id,
      agent_id: "agent-1",
      principal_id: "anonymous",
      task_id: "court-c05-task-#{id}",
      semantic_subject: subject,
      input: %{},
      metadata: %{candidate_digest: "sha256:court-c05-candidate"}
    )
  end

  defp order(command, extra) do
    WorkOrder.for_command!(
      command,
      :observe,
      [
        work_order_id: "court-c05-wo",
        observation_bounds: %{resources: ["echo"], max_items: 1},
        action_bounds: %{actions: [command.capability_id], max_external_requests: 0},
        authority_ceiling: :observe,
        process_evidence: %{ocel_required: true},
        falsifier: %{refuse_on: [:stale_graph_identity]},
        metadata: %{}
      ] ++ extra
    )
  end

  describe "admission" do
    test "valid graph digest bound to matching subject digest is admitted" do
      cmd = command(subject(@ga), "ok")
      wo = order(cmd, graph_digest: @ga)

      assert :ok = WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
    end

    test "RED WITNESS: mismatched digests are refused with a typed error" do
      cmd = command(subject(@ga), "mismatch")
      wo = order(cmd, graph_digest: @gd)

      assert {:error, :stale_graph_identity} =
               WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
    end

    test "nil work-order digest is refused" do
      cmd = command(subject(@ga), "nil-order")
      wo = order(cmd, graph_digest: nil)
      assert %WorkOrder{graph_digest: nil} = wo

      assert {:error, :graph_digest_missing} =
               WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
    end

    test "nil subject digest is refused" do
      cmd = command(subject(nil), "nil-subject")
      wo = order(cmd, graph_digest: @ga)

      assert {:error, :graph_digest_missing} =
               WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
    end

    test "both digests nil is refused" do
      cmd = command(subject(nil), "both-nil")
      wo = order(cmd, [])
      assert %WorkOrder{graph_digest: nil} = wo

      assert {:error, :graph_digest_missing} =
               WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
    end
  end

  describe "checkpoint_graph_digest/2" do
    test "equal digests pass; nil or differing digests are typed errors" do
      assert :ok = WorkOrder.checkpoint_graph_digest(@ga, @ga)
      assert {:error, :graph_digest_missing} = WorkOrder.checkpoint_graph_digest(nil, @ga)
      assert {:error, :graph_digest_missing} = WorkOrder.checkpoint_graph_digest(@ga, nil)
      assert {:error, :graph_digest_missing} = WorkOrder.checkpoint_graph_digest(nil, nil)
      assert {:error, :stale_graph_identity} = WorkOrder.checkpoint_graph_digest(@ga, @gb)
    end
  end

  describe "digest format" do
    setup do
      %{cmd: command(subject(@ga), "format")}
    end

    test "sha256 prefix with 64 lowercase hex is accepted", %{cmd: cmd} do
      assert %WorkOrder{graph_digest: @ga} = order(cmd, graph_digest: @ga)
    end

    for {label, value} <- [
          {"wrong prefix", "md5:" <> String.duplicate("a", 64)},
          {"missing prefix", String.duplicate("a", 64)},
          {"63 hex chars", "sha256:" <> String.duplicate("a", 63)},
          {"65 hex chars", "sha256:" <> String.duplicate("a", 65)},
          {"non-hex chars", "sha256:" <> String.duplicate("g", 64)},
          {"uppercase hex", "sha256:" <> String.duplicate("A", 64)},
          {"empty string", ""},
          {"non-binary", 42}
        ] do
      test "rejects #{label}", %{cmd: cmd} do
        assert_raise ArgumentError, ~r/graph_digest/, fn ->
          order(cmd, graph_digest: unquote(Macro.escape(value)))
        end
      end
    end
  end

  describe "projection seal (AshA2A.Genesis.ProjectionSeal)" do
    alias AshA2A.Genesis.{DigestCanon, ProjectionSeal}

    @seal_content "genesis-projection-seal-court-c05"

    defp canon_digest(content) do
      {:ok, canon} = AshA2A.Genesis.DigestCanon.encode_canon(:crypto.hash(:sha512, content))
      canon
    end

    defp manifest(digest) do
      %{
        "source_graph_sha512" => digest,
        "dcat_enabled" => false,
        "crypto_profile" => "NIST-CNSA-2.0-PQC",
        "digest_alg" => "SHA-512"
      }
    end

    defp one_byte_tamper(digest) do
      "ni:///sha-512;" <> body = digest
      "ni:///sha-512;" <> ("+" <> binary_part(body, 1, 85))
    end

    test "positive: real SHA-512 digest round-trips through DigestCanon and is admitted" do
      digest = canon_digest(@seal_content)

      assert {:ok, raw} = DigestCanon.decode(digest)
      assert {:ok, ^digest} = DigestCanon.encode_canon(raw)

      assert :ok = ProjectionSeal.verify(manifest(digest), expected_digest: digest)
      assert :ok = ProjectionSeal.verify(manifest(digest))
    end

    test "RED WITNESS: one-byte tamper of the sealed digest refuses 0xE811" do
      digest = canon_digest(@seal_content)
      tampered = one_byte_tamper(digest)

      assert tampered != digest

      tampered_result = ProjectionSeal.verify(manifest(tampered), expected_digest: digest)

      assert {:error, {:"0xE811", {:malformed_source_graph_digest, ^tampered}}} = tampered_result

      # canonical-form tamper: valid ni form, different raw bytes than the pin
      alt = canon_digest(@seal_content <> "-alt")
      alt_result = ProjectionSeal.verify(manifest(alt), expected_digest: digest)

      assert {:error, {:"0xE811", {:digest_mismatch, ^alt}}} = alt_result

      # dcat_enabled not exactly false lands in the same 0xE811 band
      warm = %{manifest(digest) | "dcat_enabled" => true}
      warm_result = ProjectionSeal.verify(warm)

      assert {:error, {:"0xE811", {:invalid_field, {"dcat_enabled", true}}}} = warm_result
    end

    test "RED WITNESS: mixed or unknown crypto profiles refuse 0xE824" do
      digest = canon_digest(@seal_content)
      profiles = ProjectionSeal.crypto_profiles()

      mixed_result = ProjectionSeal.verify(%{manifest(digest) | "crypto_profile" => profiles})

      assert {:error, {:"0xE824", {:mixed_crypto_profiles, ^profiles}}} = mixed_result

      unknown_result =
        ProjectionSeal.verify(%{manifest(digest) | "crypto_profile" => "RSA-2048-classical"})

      assert {:error, {:"0xE824", {:unknown_crypto_profile, "RSA-2048-classical"}}} =
               unknown_result
    end

    test "RED WITNESS: SHA-384 and BLAKE3 digest_alg classes refuse 0xE820" do
      digest = canon_digest(@seal_content)
      warm_384 = %{manifest(digest) | "digest_alg" => "SHA-384"}
      warm_blake3 = %{manifest(digest) | "digest_alg" => "BLAKE3"}

      assert {:error, {:"0xE820", {:unsupported_digest_alg, "SHA-384"}}} =
               ProjectionSeal.verify(warm_384)

      assert {:error, {:"0xE820", {:unsupported_digest_alg, "BLAKE3"}}} =
               ProjectionSeal.verify(warm_blake3)
    end

    test "RED WITNESS non-vacuity: the same code path admits the untampered twin" do
      # The refusal legs above share verify/2 with this leg; a manifest built
      # identically except for the mutation must admit.
      digest = canon_digest(@seal_content)
      assert :ok = ProjectionSeal.verify(manifest(digest), expected_digest: digest)
    end

    doctest AshA2A.Genesis.ProjectionSeal
  end
end
