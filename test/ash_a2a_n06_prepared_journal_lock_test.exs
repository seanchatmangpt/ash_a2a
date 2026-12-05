# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.N06PreparedJournalLockTest do
  @moduledoc """
  Court for the holder-aware directory lock of `PreparedEffectStore.Journal`.

  Real files under the build path, a real second OS process (`sleep`) named as
  the lock holder, bounded polling on `kill -0`. A stale lock held by a live
  process is refused; once the process is really dead the lock is stolen.
  """
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.KeyCustody.HmacSha256
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Journal

  @key String.duplicate("k", 32)
  @long_ago {{2020, 1, 1}, {0, 0, 0}}

  defp open_journal do
    d =
      Path.join([
        Mix.Project.build_path(),
        "durable_courts",
        "n06_journal_#{System.unique_integer([:positive])}"
      ])

    on_exit(fn -> File.rm_rf!(d) end)
    File.mkdir_p!(d)
    {:ok, h} = Journal.open(d, {HmacSha256, [key: @key]})
    {d, h}
  end

  defp record(digest),
    do: %{digest: digest, bytes: "bytes-" <> digest, tag: "t", state: :prepared}

  defp host do
    {:ok, h} = :inet.gethostname()
    List.to_string(h)
  end

  setup do
    Application.put_env(:ash_a2a, :journal_lock_wait_ms, 300)
    on_exit(fn -> Application.delete_env(:ash_a2a, :journal_lock_wait_ms) end)
  end

  defp proc_start(pid) do
    {out, 0} = System.cmd("ps", ["-o", "lstart=", "-p", pid])
    String.trim(out)
  end

  # `body` nil plants a holder-less lock; otherwise it is the holder file body.
  defp plant_lock_body(dir, body, mtime \\ @long_ago) do
    lock = Path.join(dir, "lock")
    File.mkdir_p!(lock)
    if body, do: File.write!(Path.join(lock, "holder"), body)
    File.touch!(lock, mtime)
    lock
  end

  defp plant_lock(dir, nil, _host, _nonce), do: plant_lock_body(dir, nil)

  defp plant_lock(dir, os_pid, host, nonce) do
    start = if host == host(), do: proc_start(os_pid), else: "-"
    plant_lock_body(dir, "v2\n#{os_pid}\n#{host}\n#{nonce}\n#{start}\n")
  end

  defp spawn_sleeper do
    exe = System.find_executable("sleep")
    port = Port.open({:spawn_executable, exe}, args: ["120"])
    {:os_pid, pid} = Port.info(port, :os_pid)
    {port, Integer.to_string(pid)}
  end

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  defp await_dead(pid, deadline) do
    cond do
      not alive?(pid) -> :ok
      System.monotonic_time(:millisecond) > deadline -> :still_alive
      true -> await_dead(pid, deadline)
    end
  end

  test "stale lock held by a live process is refused, then stolen once it is dead" do
    {dir, h} = open_journal()
    {port, pid} = spawn_sleeper()
    lock = plant_lock(dir, pid, host(), "livenonce")

    assert {:error, {:journal_lock_held, %{pid: ^pid, nonce: "livenonce"}}} =
             Journal.put(h, record("d1"))

    assert File.dir?(lock)
    assert File.exists?(Path.join(lock, "holder"))

    System.cmd("kill", ["-9", pid])
    assert :ok = await_dead(pid, System.monotonic_time(:millisecond) + 5_000)
    assert is_port(port)

    assert :ok = Journal.put(h, record("d1"))
    assert {:ok, %{digest: "d1"}} = Journal.fetch(h, "d1")
    refute File.exists?(lock)
  end

  test "stale lock held on another host is refused until 10x the stale threshold" do
    {dir, h} = open_journal()
    other = "some-other-host-" <> host()

    # 60s old: past the 30s stale threshold, well under 10x (300s).
    start = "-"
    body = "v2\n1\n#{other}\nn\n#{start}\n"
    lock = plant_lock_body(dir, body, System.os_time(:second) - 60)

    assert {:error, {:journal_lock_held, %{host: "some-other-host-" <> _}}} =
             Journal.put(h, record("d1"))

    assert File.dir?(lock)
  end

  test "ancient lock held on another host (> 10x stale threshold) is reaped" do
    {dir, h} = open_journal()
    lock = plant_lock(dir, "1", "some-other-host-" <> host(), "n")

    assert :ok = Journal.put(h, record("d1"))
    refute File.exists?(lock)
  end

  test "stale legacy lock without a holder file is stolen by age" do
    {dir, h} = open_journal()
    plant_lock(dir, nil, nil, nil)
    assert :ok = Journal.put(h, record("d1"))
  end

  test "live holder past stale age is waited on up to the lock timeout, never stolen" do
    {dir, h} = open_journal()
    {_port, pid} = spawn_sleeper()
    lock = plant_lock(dir, pid, host(), "waitnonce")
    t0 = System.monotonic_time(:millisecond)

    assert {:error, {:journal_lock_held, %{nonce: "waitnonce"}}} = Journal.put(h, record("d1"))
    assert System.monotonic_time(:millisecond) - t0 >= 300
    assert File.exists?(Path.join(lock, "holder"))
    System.cmd("kill", ["-9", pid])
  end

  test "reused pid (start time mismatch) is judged dead and the lock stolen" do
    {dir, h} = open_journal()
    {_port, pid} = spawn_sleeper()
    plant_lock_body(dir, "v2\n#{pid}\n#{host()}\nreused\nThu Jan  1 00:00:00 1970\n")
    assert :ok = Journal.put(h, record("d1"))
    assert alive?(pid)
    System.cmd("kill", ["-9", pid])
  end

  test "v1 holder (no start time) on a live pid is stolen only past 10x stale age" do
    {dir, h} = open_journal()
    {_port, pid} = spawn_sleeper()

    # 60s old: past stale (30s) but below the 300s ceiling -> waited on, refused.
    now = :calendar.universal_time()
    secs = :calendar.datetime_to_gregorian_seconds(now) - 60
    recent = :calendar.gregorian_seconds_to_datetime(secs)
    plant_lock_body(dir, "v1\n#{pid}\n#{host()}\nv1n\n", recent)
    assert {:error, {:journal_lock_held, %{nonce: "v1n"}}} = Journal.put(h, record("d1"))

    # 2020 mtime: far past the ceiling -> stolen.
    File.touch!(Path.join(dir, "lock"), @long_ago)
    assert :ok = Journal.put(h, record("d1"))
    System.cmd("kill", ["-9", pid])
  end

  test "bad pids in the holder file never reach kill and fall back to age-only steal" do
    for bad <- ["-1", "0", "abc", "12x", ""] do
      {dir, h} = open_journal()
      plant_lock_body(dir, "v2\n#{bad}\n#{host()}\nbad\nx\n")
      assert :ok = Journal.put(h, record("d1"))
    end
  end

  test "unreadable holder file (a directory) is treated as unknown and stolen by age" do
    {dir, h} = open_journal()
    lock = plant_lock_body(dir, nil)
    File.mkdir_p!(Path.join(lock, "holder"))
    File.touch!(lock, @long_ago)
    assert :ok = Journal.put(h, record("d1"))
  end

  test "fresh foreign lock is never released or stolen by a timed-out waiter" do
    {dir, h} = open_journal()
    lock = plant_lock_body(dir, "v2\n1\n#{host()}\nforeign\n-\n", :calendar.universal_time())
    assert {:error, :journal_lock_timeout} = Journal.put(h, record("d1"))
    assert %{nonce: "foreign"} = parse_nonce(lock)
  end

  defp parse_nonce(lock) do
    [_, _, _, nonce | _] = lock |> Path.join("holder") |> File.read!() |> String.split("\n")
    %{nonce: nonce}
  end

  test "reap restores a lock whose holder changed during the steal" do
    {dir, _h} = open_journal()
    lock = plant_lock_body(dir, "v2\n1\n#{host()}\nnew\n-\n")

    assert {:wait, {:journal_lock_held, :changed_during_steal}} =
             Journal.__reap__(lock, %{nonce: "old"})

    assert File.read!(Path.join(lock, "holder")) =~ "new"
    assert Path.wildcard(lock <> ".stale.*") == []
  end

  test "reap of a holder-less lock that is fresh restores it instead of deleting" do
    {dir, _h} = open_journal()
    lock = plant_lock_body(dir, nil, :calendar.universal_time())

    assert {:wait, {:journal_lock_held, :changed_during_steal}} = Journal.__reap__(lock, nil)
    assert File.dir?(lock)
    assert Path.wildcard(lock <> ".stale.*") == []
  end

  test "reap of a judged-dead holder whose lock is fresh is restored, not deleted" do
    {dir, _h} = open_journal()
    lock = plant_lock_body(dir, "v2\n1\n#{host()}\nsame\n-\n", :calendar.universal_time())

    assert {:wait, {:journal_lock_held, :changed_during_steal}} =
             Journal.__reap__(lock, %{nonce: "same"})

    assert File.read!(Path.join(lock, "holder")) =~ "same"
    assert Path.wildcard(lock <> ".stale.*") == []
  end

  test "reap of a judged-dead holder whose lock is stale deletes it" do
    {dir, _h} = open_journal()
    lock = plant_lock_body(dir, "v2\n1\n#{host()}\nsame\n-\n")

    assert :ok = Journal.__reap__(lock, %{nonce: "same"})
    refute File.exists?(lock)
    assert Path.wildcard(lock <> ".stale.*") == []
  end

  test "release leaves no lock dir behind after a normal write" do
    {dir, h} = open_journal()
    assert :ok = Journal.put(h, record("d1"))
    refute File.exists?(Path.join(dir, "lock"))
  end
end
