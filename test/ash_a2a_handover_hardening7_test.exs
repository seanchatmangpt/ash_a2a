# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HandoverHardening7Test do
  @moduledoc """
  Courts for Armstrong-audit M4/M5/M6 on `AshA2A.Cluster.Handover`: a hung
  `resume_fun` times out and leaves the claim adoptable; a hung store `get`
  cannot hold the cluster-wide lock past its deadline; option validation.

  The store is a hand-written real `TaskStore` implementation over the ETS
  store with a switchable hang. No sleeps: waits are blocking calls or
  deadline-bounded polls.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Cluster.{Checkpoint, Handover}
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore

  defmodule HangStore do
    @moduledoc false
    # ref = {ets_name, agent}; the agent holds `hang_get?`.
    def get({ets, agent}, id) do
      if Agent.get(agent, & &1) do
        receive do
          :never_sent -> :ok
        end
      else
        TaskStore.ETS.get(ets, id)
      end
    end

    def put({ets, _agent}, task), do: TaskStore.ETS.put(ets, task)
    def list_all({ets, _agent}, opts), do: TaskStore.ETS.list_all(ets, opts)
  end

  defp setup_store!(id) do
    ets = :"handover7_ets_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: ets]}, id: ets)
    agent = start_supervised!({Agent, fn -> false end}, id: {:agent, ets})
    store = {HangStore, {ets, agent}}
    :ok = TaskStore.ETS.put(ets, Task.new(id: id))
    Checkpoint.land({TaskStore.ETS, ets}, id, %{step: 1})
    {:ok, task} = TaskStore.ETS.get(ets, id)
    {store, task, agent}
  end

  defp elapsed_ms(fun) do
    t0 = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - t0}
  end

  test "hung resume_fun times out, releases the lease, and the claim is adoptable" do
    {store, task, _agent} = setup_store!("h7-resume")

    {result, ms} =
      elapsed_ms(fn ->
        Handover.rehydrate_one(
          store,
          task,
          fn _t, _f ->
            receive do
              :never_sent -> {:ok, :unreachable}
            end
          end,
          resume_timeout_ms: 150
        )
      end)

    assert {:error, %{reason: :resume_timeout} = entry} = result
    refute Map.has_key?(entry, :release_error)
    assert ms < 5_000

    # Claim was released: a second adopter resumes immediately.
    assert {:ok, %{result: :adopted}} =
             Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, :adopted} end)
  end

  test "hung store_get does not hold the cluster lock past its deadline" do
    {store, task, agent} = setup_store!("h7-store")
    Agent.update(agent, fn _ -> true end)

    {result, ms} =
      elapsed_ms(fn ->
        Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, :x} end, store_timeout_ms: 150)
      end)

    assert {:error, %{reason: {:store_timeout, :get}}} = result
    assert ms < 5_000

    # The lock is free: another requester acquires it within a bounded attempt.
    req = {{:ash_a2a_rehydrate, "h7-store"}, self()}
    assert :global.set_lock(req, [node()], 3)
    :global.del_lock(req, [node()])

    # Store recovers: the task is still adoptable.
    Agent.update(agent, fn _ -> false end)

    assert {:ok, %{result: :ok_now}} =
             Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, :ok_now} end)
  end

  test "resume_timeout_ms and store_timeout_ms are validated before claiming" do
    {store, task, _agent} = setup_store!("h7-validate")

    for key <- [:resume_timeout_ms, :store_timeout_ms], bad <- [0, -1, :infinity, "5"] do
      assert_raise ArgumentError, fn ->
        Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, 1} end, [{key, bad}])
      end
    end

    # Nothing was claimed: still resumable.
    assert {:ok, _} = Handover.rehydrate_one(store, task, fn _t, _f -> {:ok, 1} end)
  end

  test "emit stays :ok when the configured pubsub is not running" do
    prior = Application.get_env(:ash_a2a, :cluster_pubsub)

    try do
      Application.put_env(:ash_a2a, :cluster_pubsub, {:no_such_pubsub, "t"})
      assert :ok = Handover.emit("h7-emit")
    after
      if prior,
        do: Application.put_env(:ash_a2a, :cluster_pubsub, prior),
        else: Application.delete_env(:ash_a2a, :cluster_pubsub)
    end
  end
end
