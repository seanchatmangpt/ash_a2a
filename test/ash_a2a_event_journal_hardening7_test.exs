# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.EventJournalHardening7Test do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.EventJournal
  alias AshA2A.TaskStore.{EventJournalEkv, EventJournalEts}

  describe "M7: EKV exits become typed errors" do
    test "append/replay/trim against an EKV instance that is not running return errors, caller survives" do
      name = :"no_such_ekv_#{System.unique_integer([:positive])}"

      assert {:error, _} = EventJournalEkv.append(name, "t1", 1, %{"a" => 1})
      assert {:error, _} = EventJournalEkv.replay_after(name, "t1", 0)
      assert {:error, _} = EventJournalEkv.trim(name, "t1", 1)
      assert Process.alive?(self())
    end
  end

  describe "M8: table owner restart is reported as a gap" do
    test "replay after owner restart returns a journalGap marker, not an empty ok" do
      Process.flag(:trap_exit, true)
      table = :"journal7_#{System.unique_integer([:positive])}"

      {:ok, pid} = EventJournalEts.start_link(name: table)
      assert :ok = EventJournalEts.append(table, "t1", 1, %{"e" => 1})
      assert :ok = EventJournalEts.append(table, "t1", 2, %{"e" => 2})
      assert {:ok, [%{"e" => 2}]} = EventJournalEts.replay_after(table, "t1", 1)

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000

      {:ok, _pid2} = EventJournalEts.start_link(name: table)

      assert {:ok, [marker]} = EventJournalEts.replay_after(table, "t1", 2)
      assert EventJournal.gap_marker?(marker)

      # A fresh cursor needs nothing, so no gap is claimed.
      assert {:ok, []} = EventJournalEts.replay_after(table, "t1", 0)
    end

    test "a first boot never reports a gap" do
      table = :"journal7_fresh_#{System.unique_integer([:positive])}"
      start_supervised!({EventJournalEts, name: table})
      assert {:ok, []} = EventJournalEts.replay_after(table, "t1", 5)
    end
  end

  describe "L4: eviction counter" do
    test "max_tasks cap still evicts oldest after deletes keep the counter exact" do
      table = :"journal7_cap_#{System.unique_integer([:positive])}"
      start_supervised!({EventJournalEts, name: table, max_tasks: 2})

      :ok = EventJournalEts.append(table, "a", 1, %{"e" => "a"})
      :ok = EventJournalEts.append(table, "b", 1, %{"e" => "b"})
      :ok = EventJournalEts.delete_task(table, "a")
      :ok = EventJournalEts.append(table, "c", 1, %{"e" => "c"})

      # a was deleted, so b and c both fit under the cap of 2.
      assert {:ok, [%{"e" => "b"}]} = EventJournalEts.replay_after(table, "b", 0)
      assert {:ok, [%{"e" => "c"}]} = EventJournalEts.replay_after(table, "c", 0)

      :ok = EventJournalEts.append(table, "d", 1, %{"e" => "d"})
      assert {:ok, []} = EventJournalEts.replay_after(table, "b", 0)
      assert {:ok, [%{"e" => "d"}]} = EventJournalEts.replay_after(table, "d", 0)
    end
  end
end
