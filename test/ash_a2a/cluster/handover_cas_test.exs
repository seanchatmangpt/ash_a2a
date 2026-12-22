# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Cluster.HandoverCasTest do
  use ExUnit.Case, async: true

  alias AshA2A.Cluster.Handover

  @stale_epoch :"0xE201"

  describe "cas_epoch_put/4" do
    test "positive control: admits strictly monotonic epoch when current == expected" do
      entry = %{task_id: "task-1", status: :working}
      assert {:ok, {2, ^entry}} = Handover.cas_epoch_put(1, 1, 2, entry)
      assert {:ok, {10, ^entry}} = Handover.cas_epoch_put(3, 3, 10, entry)
    end

    test "red witness: refuses stale expected epoch with 0xE201" do
      entry = %{task_id: "task-1", status: :working}
      assert {:error, @stale_epoch} = Handover.cas_epoch_put(5, 4, 6, entry)
      assert {:error, @stale_epoch} = Handover.cas_epoch_put(2, 3, 4, entry)
    end

    test "red witness: refuses replayed or non-monotonic new_epoch <= expected_epoch with 0xE201" do
      entry = %{task_id: "task-1", status: :working}
      assert {:error, @stale_epoch} = Handover.cas_epoch_put(3, 3, 3, entry)
      assert {:error, @stale_epoch} = Handover.cas_epoch_put(3, 3, 2, entry)
    end

    test "red witness: fails closed on non-integer epochs with 0xE201" do
      entry = %{task_id: "task-1", status: :working}
      assert {:error, @stale_epoch} = Handover.cas_epoch_put(nil, 1, 2, entry)
      assert {:error, @stale_epoch} = Handover.cas_epoch_put(1, "1", 2, entry)
      assert {:error, @stale_epoch} = Handover.cas_epoch_put(1, 1, :next, entry)
    end
  end

  describe "put_if_match/3" do
    test "positive control: updates entry when expected epoch matches and new epoch advances" do
      initial = %{"task-1" => {1, %{status: :suspended}}}
      next_entry = %{status: :claimed, ref: "abc"}

      assert {:ok, updated} = Handover.put_if_match(initial, "task-1", {1, 2, next_entry})
      assert updated["task-1"] == {2, next_entry}
      # Original state map remains unmodified
      assert initial["task-1"] == {1, %{status: :suspended}}
    end

    test "red witness: refuses stale expected epoch without modifying state" do
      initial = %{"task-1" => {4, %{status: :claimed, ref: "winner"}}}
      stale_entry = %{status: :claimed, ref: "late-writer"}

      assert {:error, @stale_epoch} = Handover.put_if_match(initial, "task-1", {3, 5, stale_entry})
      assert initial == %{"task-1" => {4, %{status: :claimed, ref: "winner"}}}
    end

    test "red witness: refuses replayed and regressed new_epoch <= expected_epoch" do
      initial = %{"task-1" => {5, %{status: :claimed, ref: "current"}}}
      entry = %{status: :claimed, ref: "replay"}

      assert {:error, @stale_epoch} = Handover.put_if_match(initial, "task-1", {5, 5, entry})
      assert {:error, @stale_epoch} = Handover.put_if_match(initial, "task-1", {5, 4, entry})
      assert initial == %{"task-1" => {5, %{status: :claimed, ref: "current"}}}
    end

    test "red witness: fails closed on missing task_id or malformed inputs" do
      initial = %{"task-1" => {1, %{status: :suspended}}}
      entry = %{status: :claimed}

      assert {:error, @stale_epoch} = Handover.put_if_match(initial, "missing", {0, 1, entry})
      assert {:error, @stale_epoch} = Handover.put_if_match(:not_a_map, "task-1", {1, 2, entry})
      assert {:error, @stale_epoch} = Handover.put_if_match(initial, "task-1", :bad_transition)
    end
  end
end
