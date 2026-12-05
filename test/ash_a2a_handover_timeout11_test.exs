# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HandoverTimeout11Test do
  @moduledoc """
  Court for the handover store-timeout findings: `list_checkpointed/2` honors
  the caller's `:store_timeout_ms`, the process-dictionary timeout is restored
  (not deleted), and a timed-out claim `put` that actually landed is resolved
  by one fenced fetch.

  The store is a hand-written real `TaskStore` over the ETS store; a "delayed"
  call blocks on a receive that is never satisfied (killed by the caller's
  bound), so no sleeps. The delayed `put` applies its write first, modelling a
  call that lands after the caller gave up.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Cluster.{Checkpoint, Handover}
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore

  @key {AshA2A.Cluster.Handover, :store_timeout_ms}

  defmodule HangStore do
    @moduledoc false
    # ref = {ets, agent}; agent state = %{hang_list: bool, hang_put: bool}
    def get({ets, _}, id), do: TaskStore.ETS.get(ets, id)

    def put({ets, agent}, task) do
      if Agent.get_and_update(agent, &{&1.hang_put, %{&1 | hang_put: false}}) do
        :ok = TaskStore.ETS.put(ets, task)
        hang()
      else
        TaskStore.ETS.put(ets, task)
      end
    end

    def list_all({ets, agent}, opts) do
      if Agent.get(agent, & &1.hang_list), do: hang(), else: TaskStore.ETS.list_all(ets, opts)
    end

    defp hang do
      receive do
        :never_sent -> :ok
      end
    end
  end

  defp setup_store(flags) do
    ets = :"handover11_ets_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: ets]}, id: ets)

    agent =
      start_supervised!({Agent, fn -> Map.merge(%{hang_list: false, hang_put: false}, flags) end},
        id: :flags
      )

    :ok = TaskStore.ETS.put(ets, Task.new(id: "h11-1"))
    Checkpoint.land({TaskStore.ETS, ets}, "h11-1", %{step: 1})
    {ets, agent}
  end

  test "list_checkpointed honors the passed :store_timeout_ms" do
    {ets, agent} = setup_store(%{hang_list: true})
    started = System.monotonic_time(:millisecond)

    assert {:error, {:store_timeout, :list_all}} =
             Handover.list_checkpointed({HangStore, {ets, agent}}, store_timeout_ms: 100)

    # Far below the 10s default, so the passed bound was used.
    assert System.monotonic_time(:millisecond) - started < 5_000
  end

  test "rehydrate threads :store_timeout_ms into the page walk" do
    {ets, agent} = setup_store(%{hang_list: true})

    assert {:error, [%{task_id: nil, reason: {:store_timeout, :list_all}}]} =
             Handover.rehydrate({HangStore, {ets, agent}}, fn _, _ -> {:ok, :x} end,
               store_timeout_ms: 100
             )
  end

  test "a prior process-dictionary timeout survives; an absent one stays absent" do
    {ets, agent} = setup_store(%{})
    store = {HangStore, {ets, agent}}

    Process.put(@key, 12_345)
    assert {:ok, [%Task{id: "h11-1"}]} = Handover.list_checkpointed(store, store_timeout_ms: 500)
    assert Process.get(@key) == 12_345

    task = elem(TaskStore.ETS.get(ets, "h11-1"), 1)

    assert {:ok, %{task_id: "h11-1"}} =
             Handover.rehydrate_one(store, task, fn _, _ -> {:ok, :done} end,
               store_timeout_ms: 500
             )

    assert Process.get(@key) == 12_345

    Process.delete(@key)
    assert {:ok, _} = Handover.list_checkpointed(store, store_timeout_ms: 500)
    assert Process.get(@key) == nil
  end

  test "claim put that times out but landed resolves by the fenced fetch" do
    {ets, agent} = setup_store(%{hang_put: true})
    store = {HangStore, {ets, agent}}
    task = elem(TaskStore.ETS.get(ets, "h11-1"), 1)
    test_pid = self()

    assert {:ok, %{task_id: "h11-1", result: :resumed}} =
             Handover.rehydrate_one(
               store,
               task,
               fn _, _ ->
                 send(test_pid, :resume_called)
                 {:ok, :resumed}
               end,
               store_timeout_ms: 200
             )

    assert_received :resume_called
    {:ok, stored} = TaskStore.ETS.get(ets, "h11-1")
    assert stored.status.state == :completed
  end
end
