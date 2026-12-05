# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.StateEkvAudit6Test do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Agent.State
  alias AshA2A.Protocol.{PushNotificationConfig, Task}
  alias AshA2A.TaskStore.Ekv

  # Hand-written real store whose writes always fail.
  defmodule FullStore do
    def put(_ref, _task), do: {:error, :disk_full}
    def get(_ref, _id), do: {:error, :not_found}
  end

  test "put_task/2 does not acknowledge an unpersisted task in memory" do
    state = %State{module: nil, task_store: {FullStore, :x}}
    task = Task.new()

    assert %State{tasks: tasks} = State.put_task(state, task)
    assert tasks == %{}
    assert {:error, :not_found} = State.get_task(state, task.id)
  end

  # Contract (A-state5): put_task/2 is the lossy variant and swallows the
  # error, so announcing callers must use put_task_checked/2, which reports it.
  test "put_task_checked/2 reports the failure that put_task/2 swallows" do
    state = %State{module: nil, task_store: {FullStore, :x}}
    task = Task.new()

    assert {:error, {:store_write_failed, :disk_full}} = State.put_task_checked(state, task)
    assert %State{tasks: tasks} = State.put_task(state, task)
    assert tasks == %{}
  end

  test "put_task/2 without a store still records the task" do
    task = Task.new()
    assert %State{tasks: %{} = tasks} = State.put_task(%State{}, task)
    assert Map.has_key?(tasks, task.id)
  end

  test "set_push_config for an absent task leaves no orphan and returns the config" do
    id = System.unique_integer([:positive])
    name = :"audit6_ekv_#{id}"
    dir = Path.join(System.tmp_dir!(), "audit6_ekv_#{id}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    start_supervised!(
      Supervisor.child_spec(Ekv.child_spec(name: name, data_dir: dir), id: {:audit6, name})
    )

    cfg = %PushNotificationConfig{id: "c1", task_id: "ghost", url: "https://x.test/h"}
    assert {:ok, ^cfg} = Ekv.set_push_config(name, cfg)
    assert {:error, :not_found} = Ekv.get_push_config(name, "ghost", "c1")
    assert {:ok, []} = Ekv.list_push_configs(name, "ghost")

    :ok = Ekv.put(name, Task.new(id: "real"))
    real = %{cfg | task_id: "real"}
    assert {:ok, ^real} = Ekv.set_push_config(name, real)
    assert {:ok, ^real} = Ekv.get_push_config(name, "real", "c1")
  end
end
