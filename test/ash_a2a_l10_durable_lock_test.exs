# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.L10DurableLockTest do
  @moduledoc """
  Court for the DurableFile directory lock: stale age alone never steals from
  a verified-live holder; a verifiably dead holder (pid gone or recycled), an
  unverifiable holder past the 10x ceiling, or a legacy holder-less lock is
  stolen. Steal restore fails closed. Real files, real second OS processes,
  bounded waits via the store's own lock timeout, no sleeps.
  """
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile, as: Store

  @key :binary.copy(<<5>>, 32)
  @old {{2020, 1, 1}, {0, 0, 0}}

  setup do
    prev = Application.get_env(:ash_a2a, :claim_store_key)
    Application.put_env(:ash_a2a, :claim_store_key, @key)
    Application.put_env(:ash_a2a, :claim_store_lock_timeout_ms, 150)

    on_exit(fn ->
      Application.delete_env(:ash_a2a, :claim_store_lock_timeout_ms)

      if prev,
        do: Application.put_env(:ash_a2a, :claim_store_key, prev),
        else: Application.delete_env(:ash_a2a, :claim_store_key)
    end)

    d =
      Path.join([
        Mix.Project.build_path(),
        "durable_courts",
        "l10_#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(d)
    on_exit(fn -> File.rm_rf!(d) end)
    {:ok, dir: d}
  end

  defp host do
    {:ok, h} = :inet.gethostname()
    List.to_string(h)
  end

  defp write_holder(lock, pid, host, opts \\ []) do
    nonce = Keyword.get(opts, :nonce, "abcd")

    body =
      case Keyword.get(opts, :start, :v1) do
        :v1 -> "v1\n#{pid}\n#{host}\n#{nonce}\n"
        start -> "v2\n#{pid}\n#{host}\n#{nonce}\n#{start}\n"
      end

    File.write!(Path.join(lock, "holder"), body)
    File.touch!(lock, Keyword.get(opts, :mtime, @old))
  end

  defp ago(seconds) do
    {{y, mo, d}, {h, mi, s}} =
      :calendar.system_time_to_universal_time(System.os_time(:second) - seconds, :second)

    {{y, mo, d}, {h, mi, s}}
  end

  defp live_process do
    sh = System.find_executable("sh")

    port =
      Port.open({:spawn_executable, sh}, [:binary, :exit_status, args: ["-c", "echo ready; cat"]])

    assert_receive {^port, {:data, "ready\n"}}, 5_000
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  test "stale lock held by a verified-live OS process is waited on then refused, not stolen",
       %{dir: dir} do
    lock = Path.join(dir, "lock")
    {port, os_pid} = live_process()
    start = Store.process_start(os_pid)
    assert is_binary(start)

    File.mkdir_p!(lock)
    write_holder(lock, os_pid, host(), start: start)

    assert {:error, {:claim_store_lock_held, %{pid: pid}}} = Store.claim("d1", 1, dir)
    assert pid == Integer.to_string(os_pid)
    assert File.dir?(lock)

    Port.close(port)
  end

  test "live pid with a different recorded start time (recycled pid) is stolen", %{dir: dir} do
    lock = Path.join(dir, "lock")
    {port, os_pid} = live_process()

    File.mkdir_p!(lock)
    write_holder(lock, os_pid, host(), start: "Mon Jan 1 00:00:00 2001")

    assert :ok = Store.claim("d1r", 1, dir)
    refute File.exists?(lock)
    Port.close(port)
  end

  test "v1 live holder (unverifiable) is held under the ceiling, reaped past 10x", %{dir: dir} do
    lock = Path.join(dir, "lock")
    {port, os_pid} = live_process()

    File.mkdir_p!(lock)
    write_holder(lock, os_pid, host(), mtime: ago(60))
    assert {:error, {:claim_store_lock_held, %{pid: _}}} = Store.claim("d1v", 1, dir)
    assert File.dir?(lock)

    File.touch!(lock, @old)
    assert :ok = Store.claim("d1v", 1, dir)
    Port.close(port)
  end

  test "stale lock held by a dead OS process is stolen", %{dir: dir} do
    lock = Path.join(dir, "lock")
    {out, 0} = System.cmd("sh", ["-c", "echo $$"])
    dead_pid = String.trim(out)

    File.mkdir_p!(lock)
    write_holder(lock, dead_pid, host())

    assert :ok = Store.claim("d2", 1, dir)
    refute File.exists?(lock)
  end

  test "stale lock from another host is held under the ceiling, reaped past it", %{dir: dir} do
    lock = Path.join(dir, "lock")
    File.mkdir_p!(lock)
    write_holder(lock, "1", host() <> "-other", mtime: ago(60))

    assert {:error, {:claim_store_lock_held, %{host: h}}} = Store.claim("d3", 1, dir)
    assert h == host() <> "-other"

    File.touch!(lock, @old)
    assert :ok = Store.claim("d3", 1, dir)
  end

  test "legacy lock without holder info falls back to age-only steal", %{dir: dir} do
    lock = Path.join(dir, "lock")
    File.mkdir_p!(lock)
    File.touch!(lock, @old)

    assert :ok = Store.claim("d4", 1, dir)
  end

  test "unreadable holder file (a directory) and garbage holder fall back to age-only steal",
       %{dir: dir} do
    lock = Path.join(dir, "lock")
    File.mkdir_p!(Path.join(lock, "holder"))
    File.touch!(lock, @old)
    assert :ok = Store.claim("d4a", 1, dir)

    File.mkdir_p!(lock)
    File.write!(Path.join(lock, "holder"), "garbage\x00\xff")
    File.touch!(lock, @old)
    assert :ok = Store.claim("d4b", 1, dir)
  end

  test "lock is released after a normal operation", %{dir: dir} do
    assert :ok = Store.claim("d5", 1, dir)
    refute File.exists?(Path.join(dir, "lock"))
  end

  test "holder body is v2 and round-trips through parse_holder" do
    body = Store.holder_body("n0nce")
    assert ["v2", pid, h, "n0nce", start] = String.split(body, "\n", trim: true)
    assert pid == System.pid()
    assert h == host()
    assert is_binary(start) and start != ""

    assert {:ok, %{pid: ^pid, host: ^h, nonce: "n0nce", start: ^start}} = Store.parse_holder(body)
    assert {:ok, %{nonce: "x", start: nil}} = Store.parse_holder("v1\n5\nh\nx\n")
    assert :unknown = Store.parse_holder("v3\n5\nh\nx\n")
  end

  test "release with a foreign nonce leaves the lock; own nonce removes it", %{dir: dir} do
    lock = Path.join(dir, "lock")
    File.mkdir_p!(lock)
    write_holder(lock, System.pid(), host(), nonce: "mine", mtime: ago(0))

    assert :ok = Store.release(lock, "theirs")
    assert File.dir?(lock)
    assert File.exists?(Path.join(lock, "holder"))

    Store.release(lock, "mine")
    refute File.exists?(lock)
  end

  test "pid validation rejects non-positive and junk pids, never signals them" do
    for bad <- ["-1", "0", "abc", "12x", "", " 5", -1, 0] do
      assert {:error, :invalid_pid} = Store.pid_state(bad)
      assert nil == Store.process_start(bad)
    end

    assert :alive = Store.pid_state(System.pid())

    {out, 0} = System.cmd("sh", ["-c", "echo $$"])
    assert :dead = Store.pid_state(String.trim(out))
  end

  test "holder with an invalid pid is unverified: held under the ceiling", %{dir: dir} do
    lock = Path.join(dir, "lock")

    for bad <- ["-1", "0"] do
      File.mkdir_p!(lock)
      write_holder(lock, bad, host(), mtime: ago(60))
      assert {:error, {:claim_store_lock_held, %{pid: ^bad}}} = Store.claim("dpv", 1, dir)
      File.rm_rf!(lock)
    end
  end

  test "finish_reap restore fails closed when the lock path is re-occupied", %{dir: dir} do
    lock = Path.join(dir, "lock")
    grave = lock <> ".stale.test"

    File.mkdir_p!(grave)
    write_holder(grave, "1", host(), nonce: "other")
    File.mkdir_p!(lock)
    File.write!(Path.join(lock, "holder"), "v1\n1\n#{host()}\nnew\n")

    # judged nonce differs from the grave's: must restore, but lock is taken
    assert {:error, {:claim_store_lock_held, :changed_during_steal}} =
             Store.finish_reap(lock, grave, %{nonce: "judged"})

    assert File.dir?(grave)
    assert File.read!(Path.join(lock, "holder")) =~ "new"
  end

  test "finish_reap puts a changed or fresh grave back and removes nothing", %{dir: dir} do
    lock = Path.join(dir, "lock")

    # changed holder, lock path free: restored
    grave = lock <> ".stale.a"
    File.mkdir_p!(grave)
    write_holder(grave, "1", host(), nonce: "other")

    assert {:error, {:claim_store_lock_held, :changed_during_steal}} =
             Store.finish_reap(lock, grave, %{nonce: "judged"})

    assert File.exists?(Path.join(lock, "holder"))
    refute File.exists?(grave)
    File.rm_rf!(lock)

    # holder-less grave but fresh mtime (new acquirer mid-creation): restored, not rm_rf'd
    grave2 = lock <> ".stale.b"
    File.mkdir_p!(grave2)

    assert {:error, {:claim_store_lock_held, :changed_during_steal}} =
             Store.finish_reap(lock, grave2, nil)

    assert File.dir?(lock)
    refute File.exists?(grave2)
    File.rm_rf!(lock)

    # holder-less stale grave: reaped
    grave3 = lock <> ".stale.c"
    File.mkdir_p!(grave3)
    File.touch!(grave3, @old)
    assert :ok = Store.finish_reap(lock, grave3, nil)
    refute File.exists?(grave3)
  end
end
