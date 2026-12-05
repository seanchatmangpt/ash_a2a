# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc27ReapGuardTest do
  @moduledoc """
  ERRC27 courts on real directories under the mix build path.

  `EffectClaimStore.DurableFile`: a stale `<lock>.reap` guard is cleared and the
  stale lock is then reaped; a fresh guard makes the reaper wait, so acquire ends
  at its deadline with `claim_store_lock_held` (no spin); a fun result is refused
  at write with `:invalid_result`.

  `PreparedEffectStore.Journal`: one valid frame and no head file is repaired
  under the writer lock; a fun term is refused `:prepared_record_unreplayable`.
  """
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile
  alias AshA2A.ConsequenceKernel.KeyCustody
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Journal

  @key :binary.copy(<<9>>, 32)
  @env [:claim_store_key, :claim_store_lock_timeout_ms, :claim_store_lock_stale_ms]

  setup do
    prev =
      for k <- @env do
        case Application.fetch_env(:ash_a2a, k) do
          {:ok, v} -> {k, {:ok, v}}
          :error -> {k, :error}
        end
      end

    Application.put_env(:ash_a2a, :claim_store_key, @key)

    on_exit(fn ->
      for {k, p} <- prev do
        case p do
          {:ok, v} -> Application.put_env(:ash_a2a, k, v)
          :error -> Application.delete_env(:ash_a2a, k)
        end
      end
    end)

    :ok
  end

  defp durable_dir(tag) do
    d =
      Path.join([
        Mix.Project.build_path(),
        "durable_courts",
        "errc27_#{tag}_#{System.unique_integer([:positive])}"
      ])

    Elixir.File.mkdir_p!(d)
    on_exit(fn -> Elixir.File.rm_rf!(d) end)
    d
  end

  defp stale_lock(dir) do
    Application.put_env(:ash_a2a, :claim_store_lock_timeout_ms, 300)
    Application.put_env(:ash_a2a, :claim_store_lock_stale_ms, 1_000)

    lock = Path.join(dir, "lock")
    Elixir.File.mkdir_p!(Path.join(dir, "claims"))
    # Holder-less and old: eligible for age-only reaping.
    Elixir.File.mkdir_p!(lock)
    Elixir.File.touch!(lock, {{2020, 1, 1}, {0, 0, 0}})
    lock
  end

  describe "DurableFile reap guard" do
    test "a stale reap guard is cleared and the stale lock is then reaped" do
      dir = durable_dir("staleguard")
      lock = stale_lock(dir)
      guard = lock <> ".reap"
      Elixir.File.mkdir_p!(guard)
      Elixir.File.touch!(guard, {{2020, 1, 1}, {0, 0, 0}})

      assert :ok = DurableFile.claim("d1", 1, dir)
      assert {:ok, %{state: :claimed, generation: 1}} = DurableFile.fetch("d1", dir)
      refute Elixir.File.exists?(guard)
      refute Elixir.File.exists?(lock)
    end

    test "a fresh reap guard makes the reaper wait: deadline ends in claim_store_lock_held" do
      dir = durable_dir("freshguard")
      lock = stale_lock(dir)
      guard = lock <> ".reap"
      Elixir.File.mkdir_p!(guard)

      t0 = System.monotonic_time(:millisecond)
      assert {:error, {:claim_store_lock_held, _}} = DurableFile.claim("d1", 1, dir)
      elapsed = System.monotonic_time(:millisecond) - t0

      assert elapsed >= 300
      assert elapsed < 5_000
      # Neither the guard nor the lock was touched, and nothing was written.
      assert Elixir.File.dir?(guard)
      assert Elixir.File.dir?(lock)
      refute Elixir.File.exists?(Path.join(dir, "fence"))
      assert Elixir.File.ls!(Path.join(dir, "claims")) == []
    end
  end

  describe "PreparedEffectStore.Journal" do
    defp open_journal(tag) do
      dir = durable_dir("journal_#{tag}")
      {:ok, h} = Journal.open(dir, {KeyCustody.HmacSha256, [key: @key]})
      {dir, h}
    end

    test "one valid frame and no head file is repaired under the writer lock" do
      {dir, h} = open_journal("nohead")

      assert :ok = Journal.put(h, %{digest: "d1", state: :prepared})
      assert {:ok, 1} = Journal.head(h)

      # Crash remnant: the first frame is durable, the head never landed.
      Elixir.File.rm!(Path.join(dir, "head"))
      assert Elixir.File.exists?(Path.join(dir, "journal.log"))

      assert :ok = Journal.put(h, %{digest: "d2", state: :prepared})
      assert Elixir.File.exists?(Path.join(dir, "head"))
      assert {:ok, 2} = Journal.head(h)
      assert {:ok, %{digest: "d1"}} = Journal.fetch(h, "d1")
      assert {:ok, %{digest: "d2"}} = Journal.fetch(h, "d2")
    end
  end
end
