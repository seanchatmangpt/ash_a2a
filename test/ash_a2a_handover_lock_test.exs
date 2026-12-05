# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HandoverLockTest do
  @moduledoc """
  Courts for the handover cluster lock: renewer survives `:lock_unavailable`,
  completion retries under a bounded deadline, release failures are surfaced,
  and two processes contending on one task id resume it effect-once.

  Lock contention is real: a second process holds the very `:global` lock the
  handover takes (same resource, different requester). No sleeps coordinate
  anything; waits are message receives or deadline-bounded polls.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Cluster.{Checkpoint, Handover}
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore

  defp ets_store! do
    name = :"handover_lock_ets_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: name]})
    {TaskStore.ETS, name}
  end

  defp checkpointed_task!(store, id) do
    {_mod, name} = store
    :ok = TaskStore.ETS.put(name, Task.new(id: id))
    Checkpoint.land(store, id, %{step: 1})
    {:ok, task} = TaskStore.ETS.get(name, id)
    task
  end

  # A process holding the handover lock for `task_id`; released on `:release`
  # (sent by the test, or by `Process.send_after` when `release_after_ms` is
  # given -- scheduling inside the holder, not a coordination sleep).
  defp hold_lock!(task_id, release_after_ms \\ nil) do
    parent = self()

    pid =
      spawn(fn ->
        req = {{:ash_a2a_rehydrate, task_id}, self()}
        true = :global.set_lock(req, [node()], :infinity)
        send(parent, {:lock_held, self()})

        receive do
          :release -> :ok
        end

        :global.del_lock(req, [node()])
        send(parent, {:lock_released, self()})
      end)

    assert_receive {:lock_held, ^pid}, 2_000
    if release_after_ms, do: Process.send_after(pid, :release, release_after_ms)
    on_exit(fn -> send(pid, :release) end)
    pid
  end

  defp eventually(fun, budget_ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      {:ok, value} ->
        value

      :retry ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: flunk("condition not met within deadline"),
          else: poll(fun, deadline)
    end
  end

  # resume_fun that reports to the test and blocks until told to continue.
  defp gated_resume(test_pid, result) do
    fn task, _frame ->
      send(test_pid, {:resuming, self(), task.metadata["a2a.cluster.claim"]["expires_at_ms"]})

      receive do
        :go -> result
      end
    end
  end

  test "two processes contending on one task id: exactly one resumes, effect-once" do
    store = ets_store!()
    {_mod, name} = store
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    test_pid = self()

    for n <- 1..5 do
      id = "hl-contend-#{n}"
      task = checkpointed_task!(store, id)
      Agent.update(counter, fn _ -> 0 end)

      # The winner blocks inside resume holding a live claim, so the loser
      # deterministically hits :already_claimed.
      winner_resume = fn t, f ->
        Agent.update(counter, &(&1 + 1))
        gated_resume(test_pid, {:ok, :done}).(t, f)
      end

      loser_resume = fn _t, _f ->
        Agent.update(counter, &(&1 + 1))
        {:ok, :done}
      end

      winner =
        Elixir.Task.async(fn -> Handover.rehydrate_one(store, task, winner_resume) end)

      assert_receive {:resuming, resume_pid, _}, 5_000

      assert {:error, %{task_id: ^id, reason: :already_claimed}} =
               Handover.rehydrate_one(store, task, loser_resume)

      send(resume_pid, :go)
      assert {:ok, %{task_id: ^id, result: :done}} = Elixir.Task.await(winner, 10_000)
      assert Agent.get(counter, & &1) == 1

      assert {:ok, stored} = TaskStore.ETS.get(name, id)
      refute Checkpoint.checkpointed?(stored)
      assert {:ok, :done} = Handover.result(stored)
    end
  end

  test "renewer survives lock_unavailable and keeps renewing once the lock frees" do
    store = ets_store!()
    {_mod, name} = store
    id = "hl-renew"
    task = checkpointed_task!(store, id)
    test_pid = self()

    runner =
      Elixir.Task.async(fn ->
        Handover.rehydrate_one(store, task, gated_resume(test_pid, {:ok, :done}),
          claim_ttl_ms: 300
        )
      end)

    assert_receive {:resuming, resume_pid, _first_expiry}, 5_000

    # Hold the lock longer than several renewal intervals (interval = 100ms).
    holder = hold_lock!(id, 500)
    assert_receive {:lock_released, ^holder}, 5_000

    # Baseline after the lock frees: any later increase is a post-release renewal.
    {:ok, at_release} = TaskStore.ETS.get(name, id)
    baseline = at_release.metadata["a2a.cluster.claim"]["expires_at_ms"]

    renewed_expiry =
      eventually(fn ->
        {:ok, current} = TaskStore.ETS.get(name, id)
        exp = current.metadata["a2a.cluster.claim"]["expires_at_ms"]
        if exp > baseline, do: {:ok, exp}, else: :retry
      end)

    assert renewed_expiry > baseline
    send(resume_pid, :go)
    assert {:ok, %{task_id: ^id, result: :done}} = Elixir.Task.await(runner, 10_000)
  end

  test "completion retries through a briefly held lock instead of double-effecting" do
    store = ets_store!()
    {_mod, name} = store
    id = "hl-complete-retry"
    task = checkpointed_task!(store, id)
    test_pid = self()

    runner =
      Elixir.Task.async(fn ->
        Handover.rehydrate_one(store, task, gated_resume(test_pid, {:ok, :done}))
      end)

    assert_receive {:resuming, resume_pid, _}, 5_000
    _holder = hold_lock!(id, 300)
    send(resume_pid, :go)

    assert {:ok, %{task_id: ^id, result: :done}} = Elixir.Task.await(runner, 15_000)
    assert {:ok, stored} = TaskStore.ETS.get(name, id)
    assert stored.status.state == :completed
    refute Checkpoint.checkpointed?(stored)
    assert {:ok, :done} = Handover.result(stored)
  end

  test "effect marker/completion under a held lock past deadline: effect_unrecorded, task not completed" do
    store = ets_store!()
    {_mod, name} = store
    id = "hl-complete-deadline"
    task = checkpointed_task!(store, id)
    test_pid = self()

    runner =
      Elixir.Task.async(fn ->
        Handover.rehydrate_one(store, task, gated_resume(test_pid, {:ok, :done}),
          completion_deadline_ms: 200,
          release_deadline_ms: 200
        )
      end)

    assert_receive {:resuming, resume_pid, _}, 5_000
    holder = hold_lock!(id)
    send(resume_pid, :go)

    # The effect marker is written under the same lock before completion; with
    # the lock held past its budget the effect is unrecorded (claim left to
    # expire, never released) and the task is not completed.
    assert {:error, %{task_id: ^id, reason: {:effect_unrecorded, :lock_unavailable}}} =
             Elixir.Task.await(runner, 15_000)

    send(holder, :release)
    assert_receive {:lock_released, ^holder}, 2_000

    assert {:ok, stored} = TaskStore.ETS.get(name, id)
    assert Checkpoint.checkpointed?(stored)
    refute stored.status.state == :completed
  end

  test "a release that cannot take the lock is surfaced, not discarded" do
    store = ets_store!()
    {_mod, name} = store
    id = "hl-release-surface"
    task = checkpointed_task!(store, id)
    test_pid = self()

    runner =
      Elixir.Task.async(fn ->
        Handover.rehydrate_one(store, task, gated_resume(test_pid, {:error, :boom}),
          release_deadline_ms: 200
        )
      end)

    assert_receive {:resuming, resume_pid, _}, 5_000
    holder = hold_lock!(id)
    send(resume_pid, :go)

    assert {:error, %{task_id: ^id, reason: :boom, release_error: :lock_unavailable}} =
             Elixir.Task.await(runner, 15_000)

    send(holder, :release)
    assert_receive {:lock_released, ^holder}, 2_000

    # The unreleased claim is still in the store: the failure was real.
    assert {:ok, stored} = TaskStore.ETS.get(name, id)
    assert is_map(stored.metadata["a2a.cluster.claim"])
  end

  test "an expired claim carrying effect_done is only completed, resume_fun never re-runs" do
    store = ets_store!()
    {_mod, name} = store
    id = "hl-effect-done"
    task = checkpointed_task!(store, id)

    stale_claim = %{
      "node" => node(),
      "ref" => "DEADBEEF",
      "expires_at_ms" => System.system_time(:millisecond) - 1_000,
      "effect_done" => true,
      "effect_result" => :done
    }

    :ok =
      TaskStore.ETS.put(name, %{
        task
        | metadata: Map.put(task.metadata, "a2a.cluster.claim", stale_claim)
      })

    assert {:ok, %{task_id: ^id, result: :done}} =
             Handover.rehydrate_one(store, task, fn _t, _f -> {:error, :must_not_run} end)

    assert {:ok, stored} = TaskStore.ETS.get(name, id)
    assert stored.status.state == :completed
    assert {:ok, :done} = Handover.result(stored)
  end

  test "a successful release carries no release_error" do
    store = ets_store!()
    {_mod, name} = store
    id = "hl-release-ok"
    task = checkpointed_task!(store, id)

    assert {:error, entry} =
             Handover.rehydrate_one(store, task, fn _t, _f -> {:error, :boom} end)

    assert entry == %{task_id: id, reason: :boom}
    assert {:ok, stored} = TaskStore.ETS.get(name, id)
    assert Checkpoint.checkpointed?(stored)
    refute Map.has_key?(stored.metadata, "a2a.cluster.claim")
  end
end
