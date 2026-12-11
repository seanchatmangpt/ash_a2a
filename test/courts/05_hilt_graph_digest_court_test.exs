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

      assert {:error, _} = WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
    end

    test "nil subject digest is refused" do
      cmd = command(subject(nil), "nil-subject")
      wo = order(cmd, graph_digest: @ga)

      assert {:error, _} = WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
    end

    test "both digests nil is refused" do
      cmd = command(subject(nil), "both-nil")
      wo = order(cmd, [])
      assert %WorkOrder{graph_digest: nil} = wo

      assert {:error, _} = WorkOrder.admit_command(wo, WorkOrder.bind_command(wo, cmd))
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
end
