defmodule AshA2A.ClusterFixTest do
  @moduledoc "E-a2acluster courts: paged checkpoint listing and bounded handover locking."
  use ExUnit.Case, async: false

  alias AshA2A.Cluster.{Checkpoint, Handover}
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore

  defp ets_store! do
    name = :"cluster_fix_ets_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: name]})
    {TaskStore.ETS, name}
  end

  test "list_checkpointed returns every checkpointed task across pages, none duplicated" do
    {_mod, name} = store = ets_store!()

    for i <- 1..620 do
      id = "cf-#{i}"
      :ok = TaskStore.ETS.put(name, Task.new(id: id))
      if rem(i, 2) == 0, do: Checkpoint.land(store, id, %{step: i})
    end

    assert {:ok, tasks} = Handover.list_checkpointed(store)
    ids = Enum.map(tasks, & &1.id)
    assert length(ids) == 310
    assert length(Enum.uniq(ids)) == 310
    assert Enum.all?(tasks, &Checkpoint.checkpointed?/1)
  end

  test "rehydrate resumes a checkpointed task and clears the envelope" do
    {_mod, name} = store = ets_store!()
    :ok = TaskStore.ETS.put(name, Task.new(id: "cf-one"))
    Checkpoint.land(store, "cf-one", %{step: 1})

    assert {:ok, [%{task_id: "cf-one", result: :done}]} =
             Handover.rehydrate(store, fn _t, _f -> {:ok, :done} end)

    assert {:ok, stored} = TaskStore.ETS.get(name, "cf-one")
    refute Checkpoint.checkpointed?(stored)
    assert {:ok, :done} = Handover.result(stored)
  end
end
