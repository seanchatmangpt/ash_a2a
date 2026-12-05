# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C1W5ClaimStore.FileStoreLockOwnershipTest do
  use ExUnit.Case, async: true

  alias AshA2A.ConsequenceKernel.EffectClaimStore.File, as: Store

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "sa2a_lock_" <> Integer.to_string(System.unique_integer([:positive])) <> ".bin"
      )

    {:ok, s} = Store.start_link(path: path)

    on_exit(fn -> File.rm(path) end)
    %{s: s, path: path}
  end

  # Runs `fun` in a real process, returns its result and keeps the process
  # alive until `:stop` is sent; returns {pid, result}.
  defp in_holder(fun) do
    parent = self()

    pid =
      spawn(fn ->
        send(parent, {:result, self(), fun.()})

        receive do
          :stop -> :ok
        end
      end)

    receive do
      {:result, ^pid, r} -> {pid, r}
    after
      5_000 -> flunk("holder did not report")
    end
  end

  defp await_down(pid) do
    mon = Process.monitor(pid)

    receive do
      {:DOWN, ^mon, :process, ^pid, _} -> :ok
    after
      5_000 -> flunk("process did not exit")
    end
  end

  test "holder acquires, foreign release and renew are refused, holder releases", %{s: s} do
    {holder, :ok} = in_holder(fn -> Store.acquire_lock(s, "ref-a") end)

    assert {:ok, ^holder} = Store.lock_holder(s, "ref-a")
    assert {:error, :lock_not_holder} = Store.release_lock(s, "ref-a")
    assert {:error, :lock_not_holder} = Store.renew_lock(s, "ref-a")
    assert {:error, :lock_held} = Store.acquire_lock(s, "ref-a")
    # still held by the original holder after the refused attempts
    assert {:ok, ^holder} = Store.lock_holder(s, "ref-a")

    # holder-side release succeeds from the holder's own process
    {holder2, {:ok, :ok}} =
      in_holder(fn ->
        acquired = Store.acquire_lock(s, "ref-b")
        {acquired, Store.release_lock(s, "ref-b")}
      end)

    assert :not_found = Store.lock_holder(s, "ref-b")
    send(holder2, :stop)
    send(holder, :stop)
  end

  test "the same pid may renew and release; release of unheld ref is typed", %{s: s} do
    assert {:error, :lock_not_found} = Store.release_lock(s, "ref-c")
    assert {:error, :lock_not_found} = Store.renew_lock(s, "ref-c")
    assert :ok = Store.acquire_lock(s, "ref-c")
    assert :ok = Store.acquire_lock(s, "ref-c")
    assert :ok = Store.renew_lock(s, "ref-c", 60_000)
    assert :ok = Store.release_lock(s, "ref-c")
    assert :not_found = Store.lock_holder(s, "ref-c")
  end

  test "locks are keyed per ref: different refs have independent holders", %{s: s} do
    {h1, :ok} = in_holder(fn -> Store.acquire_lock(s, "ref-d1") end)
    assert :ok = Store.acquire_lock(s, "ref-d2")
    assert {:ok, ^h1} = Store.lock_holder(s, "ref-d1")
    assert {:ok, me} = Store.lock_holder(s, "ref-d2")
    assert me == self()
    send(h1, :stop)
  end

  test "a dead holder's lock is reclaimable by another pid", %{s: s} do
    {holder, :ok} = in_holder(fn -> Store.acquire_lock(s, "ref-e") end)
    assert {:error, :lock_held} = Store.acquire_lock(s, "ref-e")

    send(holder, :stop)
    await_down(holder)

    assert :ok = Store.acquire_lock(s, "ref-e")
    assert {:ok, me} = Store.lock_holder(s, "ref-e")
    assert me == self()
  end

  test "an expired lease is reclaimable even while the holder lives", %{s: s} do
    {holder, :ok} = in_holder(fn -> Store.acquire_lock(s, "ref-f", 1) end)

    deadline = System.monotonic_time(:millisecond) + 5_000
    assert :ok = poll_acquire(s, "ref-f", deadline)
    assert {:ok, me} = Store.lock_holder(s, "ref-f")
    assert me == self()
    send(holder, :stop)
  end

  test "locks are not persisted across restart", %{s: s, path: path} do
    assert :ok = Store.acquire_lock(s, "ref-g")
    GenServer.stop(s)
    {:ok, s2} = Store.start_link(path: path)
    assert :not_found = Store.lock_holder(s2, "ref-g")
    assert :ok = Store.acquire_lock(s2, "ref-g")
  end

  defp poll_acquire(s, ref, deadline) do
    case Store.acquire_lock(s, ref) do
      :ok ->
        :ok

      {:error, :lock_held} = err ->
        if System.monotonic_time(:millisecond) < deadline,
          do: poll_acquire(s, ref, deadline),
          else: err
    end
  end
end
