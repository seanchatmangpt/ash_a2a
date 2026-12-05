# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.TaskstoreAudit2Test do
  use ExUnit.Case, async: true

  alias AshA2A.TaskStore.Ekv
  alias AshA2A.Protocol.{PushNotificationConfig, Task}

  setup do
    id = System.unique_integer([:positive])
    name = :"audit2_ekv_#{id}"
    dir = Path.join(System.tmp_dir!(), "audit2_ekv_#{id}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    start_supervised!(
      Supervisor.child_spec(Ekv.child_spec(name: name, data_dir: dir), id: {:audit2, name})
    )

    {:ok, name: name, dir: dir}
  end

  test "deleting a task cascades its push configs and spares other tasks", %{name: name} do
    task = Task.new()
    assert :ok = Ekv.put(name, task)

    mine = %PushNotificationConfig{id: "c1", task_id: task.id, url: "https://x.test/h"}
    other_task = %{Task.new() | id: task.id <> "x"}
    assert :ok = Ekv.put(name, other_task)
    other = %PushNotificationConfig{id: "c1", task_id: task.id <> "x", url: "https://x.test/h"}
    {:ok, _} = Ekv.set_push_config(name, mine)
    {:ok, _} = Ekv.set_push_config(name, other)

    assert :ok = Ekv.delete(name, task.id)

    assert {:error, :not_found} = Ekv.get(name, task.id)
    assert {:ok, []} = Ekv.list_push_configs(name, task.id)
    assert {:ok, ^other} = Ekv.get_push_config(name, other.task_id, "c1")
  end

  test "deleting an absent task is :ok", %{name: name} do
    assert :ok = Ekv.delete(name, "nope")
  end

  test "ids containing '/' collide on the push key; delete spares the other task's config",
       %{name: name} do
    # task "a" cfg "b/c" and task "a/b" cfg "c" share the key "a2a_push/a/b/c".
    parent = %{Task.new() | id: "a"}
    child = %{Task.new() | id: "a/b"}
    assert :ok = Ekv.put(name, parent)
    assert :ok = Ekv.put(name, child)

    {:ok, _} =
      Ekv.set_push_config(name, %PushNotificationConfig{
        id: "b/c",
        task_id: "a",
        url: "https://x.test/1"
      })

    child_cfg = %PushNotificationConfig{id: "c", task_id: "a/b", url: "https://x.test/2"}
    {:ok, _} = Ekv.set_push_config(name, child_cfg)

    assert :ok = Ekv.delete(name, "a")

    assert {:error, :not_found} = Ekv.get(name, "a")
    assert {:ok, ^child_cfg} = Ekv.get_push_config(name, "a/b", "c")
    assert {:ok, [^child_cfg]} = Ekv.list_push_configs(name, "a/b")
    # The other task's own record survives too.
    assert {:ok, %Task{id: "a/b"}} = Ekv.get(name, "a/b")
  end

  test "delete racing a bounded writer: :ok implies task and configs gone once quiescent",
       %{name: name} do
    task = Task.new()
    assert :ok = Ekv.put(name, task)

    {:ok, _} =
      Ekv.set_push_config(name, %PushNotificationConfig{
        id: "c1",
        task_id: task.id,
        url: "https://x.test/h"
      })

    writer =
      Elixir.Task.async(fn ->
        for gen <- 1..50, do: Ekv.put(name, %{task | generation: gen})
        :done
      end)

    result =
      try do
        Ekv.delete(name, task.id)
      rescue
        e in Ekv.WriteError -> {:raised, e.reason}
      end

    # Writer is quiescent after await (bounded N puts, then it stops).
    assert :done = Elixir.Task.await(writer, 5_000)
    assert result == :ok or result == {:raised, :conflict}

    if result == :ok do
      # The delete may have run before the writer's later puts re-created the
      # task; a final quiescent delete settles it either way.
      :ok = Ekv.delete(name, task.id)
    else
      # Retry-exhausted delete left the task: configs must still be present.
      assert {:ok, %Task{}} = Ekv.get(name, task.id)
      assert {:ok, [_]} = Ekv.list_push_configs(name, task.id)
      assert :ok = Ekv.delete(name, task.id)
    end

    assert {:error, :not_found} = Ekv.get(name, task.id)
    assert {:ok, []} = Ekv.list_push_configs(name, task.id)
  end

  test "delete with configs on a quiescent store removes both task and configs", %{name: name} do
    task = Task.new()
    assert :ok = Ekv.put(name, task)

    for id <- ["c1", "c2", "c3"] do
      {:ok, _} =
        Ekv.set_push_config(name, %PushNotificationConfig{
          id: id,
          task_id: task.id,
          url: "https://x.test/#{id}"
        })
    end

    assert :ok = Ekv.delete(name, task.id)
    assert {:error, :not_found} = Ekv.get(name, task.id)
    assert {:ok, []} = Ekv.list_push_configs(name, task.id)
  end

  test "set_push_config for an absent task leaves no orphan config", %{name: name} do
    cfg = %PushNotificationConfig{id: "c1", task_id: "ghost", url: "https://x.test/h"}
    assert {:ok, ^cfg} = Ekv.set_push_config(name, cfg)
    assert {:error, :not_found} = Ekv.get_push_config(name, "ghost", "c1")
    assert {:ok, []} = Ekv.list_push_configs(name, "ghost")
  end

  test "failed delete (EKV stopped) leaves task and configs; both visible after restart", %{
    name: name,
    dir: dir
  } do
    task = Task.new()
    assert :ok = Ekv.put(name, task)

    cfg = %PushNotificationConfig{id: "c1", task_id: task.id, url: "https://x.test/h"}
    {:ok, _} = Ekv.set_push_config(name, cfg)

    child_id = {:audit2, name}
    assert :ok = stop_supervised(child_id)

    failed? =
      try do
        Ekv.delete(name, task.id)
        false
      rescue
        _ -> true
      catch
        :exit, _ -> true
      end

    assert failed?

    start_supervised!(
      Supervisor.child_spec(Ekv.child_spec(name: name, data_dir: dir), id: child_id)
    )

    # Task survived, so its configs survived (task-first ordering).
    assert {:ok, %Task{}} = Ekv.get(name, task.id)
    assert {:ok, ^cfg} = Ekv.get_push_config(name, task.id, "c1")

    # Retry after recovery completes the delete and cascade.
    assert :ok = Ekv.delete(name, task.id)
    assert {:error, :not_found} = Ekv.get(name, task.id)
    assert {:ok, []} = Ekv.list_push_configs(name, task.id)
  end
end
