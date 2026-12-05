defmodule AshA2A.TaskStoreAshOwnerScopeTest do
  @moduledoc "Owner-scope court for the Ash task store (real Ash ETS data layer)."
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{PushNotificationConfig, Task}
  alias AshA2A.TaskStore.Ash, as: Store
  alias AshA2A.TaskStore.Ash.PushRow

  defp ref(tag), do: "owner_scope_#{tag}_#{System.unique_integer([:positive])}"

  defp task(id, owner, ctx \\ "ctx-1", state \\ :working) do
    metadata =
      if owner == :none,
        do: %{},
        else: %{AshA2A.Transport.Runtime.owner_key() => owner}

    %Task{
      id: id,
      context_id: ctx,
      status: %Task.Status{
        state: state,
        timestamp: ~U[2026-01-01 00:00:00.000000Z],
        message: nil
      },
      history: [],
      artifacts: [],
      metadata: metadata
    }
  end

  defp cfg(task_id, id),
    do: %PushNotificationConfig{id: id, task_id: task_id, url: "http://127.0.0.1:2/hook"}

  defp push_rows(ref),
    do: Enum.filter(Ash.read!(PushRow, authorize?: false), &(&1.namespace == ref))

  test "get and delete are isolated across owners" do
    ref = ref("getdel")
    :ok = Store.put(ref, task("t1", "alice"))

    assert {:ok, %Task{id: "t1"}} = Store.get(ref, "t1", owner: "alice")
    assert {:error, :not_found} = Store.get(ref, "t1", owner: "bob")

    assert :ok = Store.delete(ref, "t1", owner: "bob")
    assert {:ok, _} = Store.get(ref, "t1", owner: "alice")

    assert :ok = Store.delete(ref, "t1", owner: "alice")
    assert {:error, :not_found} = Store.get(ref, "t1")
  end

  test "list and list_all are owner scoped; absent :owner is unscoped" do
    ref = ref("list")
    :ok = Store.put(ref, task("a1", "alice"))
    :ok = Store.put(ref, task("a2", "alice", "ctx-2", :completed))
    :ok = Store.put(ref, task("b1", "bob"))

    {:ok, %{tasks: alice}} = Store.list_all(ref, owner: "alice")
    assert alice |> Enum.map(& &1.id) |> Enum.sort() == ["a1", "a2"]

    {:ok, %{tasks: bob}} = Store.list_all(ref, owner: "bob")
    assert Enum.map(bob, & &1.id) == ["b1"]

    {:ok, %{tasks: all, total_size: 3}} = Store.list_all(ref, [])
    assert length(all) == 3

    {:ok, %{tasks: done}} = Store.list_all(ref, owner: "alice", status: :completed)
    assert Enum.map(done, & &1.id) == ["a2"]

    {:ok, %{tasks: ctx}} = Store.list_all(ref, owner: "alice", context_id: "ctx-1")
    assert Enum.map(ctx, & &1.id) == ["a1"]

    assert {:ok, [%Task{id: "a1"}]} = Store.list(ref, "ctx-1", owner: "alice")
    assert {:ok, [%Task{id: "b1"}]} = Store.list(ref, "ctx-1", owner: "bob")
    assert {:ok, []} = Store.list(ref, "ctx-1", owner: "carol")
  end

  test "tenant tuple owner is matched via inspect, same as the stamped column" do
    ref = ref("tenant")
    principal = {"alice", "tenant-1"}
    :ok = Store.put(ref, task("t1", principal))
    :ok = Store.put(ref, task("t2", "alice"))

    assert {:ok, %Task{id: "t1"}} = Store.get(ref, "t1", owner: principal)
    assert {:error, :not_found} = Store.get(ref, "t1", owner: "alice")
    assert {:error, :not_found} = Store.get(ref, "t2", owner: principal)
  end

  test "anonymous and nil owners match only ownerless rows" do
    ref = ref("anon")
    :ok = Store.put(ref, task("n1", :none))
    :ok = Store.put(ref, task("a1", "alice"))

    assert {:ok, %Task{id: "n1"}} = Store.get(ref, "n1", owner: :anonymous)
    assert {:ok, %Task{id: "n1"}} = Store.get(ref, "n1", owner: nil)
    assert {:error, :not_found} = Store.get(ref, "a1", owner: :anonymous)
    assert {:error, :not_found} = Store.get(ref, "n1", owner: "alice")

    {:ok, %{tasks: tasks}} = Store.list_all(ref, owner: :anonymous)
    assert Enum.map(tasks, & &1.id) == ["n1"]
  end

  test "push configs: owner persisted, inherited from parent, and isolated" do
    ref = ref("push")
    :ok = Store.put(ref, task("t1", "alice"))

    assert {:ok, _} = Store.set_push_config(ref, cfg("t1", "c1"), owner: "alice")
    assert {:ok, _} = Store.set_push_config(ref, cfg("t1", "c2"))

    owners = ref |> push_rows() |> Map.new(&{&1.config_id, &1.owner})
    assert owners == %{"c1" => "alice", "c2" => "alice"}

    assert {:ok, %{id: "c1"}} = Store.get_push_config(ref, "t1", "c1", owner: "alice")
    assert {:error, :not_found} = Store.get_push_config(ref, "t1", "c1", owner: "bob")
    assert {:ok, [_, _]} = Store.list_push_configs(ref, "t1", owner: "alice")
    assert {:ok, []} = Store.list_push_configs(ref, "t1", owner: "bob")

    # Foreign owner cannot set against alice's task, nor overwrite her config.
    assert {:error, :not_found} = Store.set_push_config(ref, cfg("t1", "c3"), owner: "bob")
    assert {:error, :not_found} = Store.set_push_config(ref, cfg("t1", "c1"), owner: "bob")
    assert length(push_rows(ref)) == 2

    # Foreign delete is a no-op; owner delete removes.
    assert :ok = Store.delete_push_config(ref, "t1", "c1", owner: "bob")
    assert {:ok, _} = Store.get_push_config(ref, "t1", "c1")
    assert :ok = Store.delete_push_config(ref, "t1", "c1", owner: "alice")
    assert {:error, :not_found} = Store.get_push_config(ref, "t1", "c1")
  end

  test "namespaces stay isolated under owner scoping" do
    ref_a = ref("nsa")
    ref_b = ref("nsb")
    :ok = Store.put(ref_a, task("t1", "alice"))

    assert {:ok, _} = Store.get(ref_a, "t1", owner: "alice")
    assert {:error, :not_found} = Store.get(ref_b, "t1", owner: "alice")
    assert {:ok, %{tasks: []}} = Store.list_all(ref_b, owner: "alice")
  end

  test "push config for a task with no parent is refused and creates no row" do
    ref = ref("orphan")

    assert {:error, :not_found} = Store.set_push_config(ref, cfg("ghost", "c1"))
    assert {:error, :not_found} = Store.set_push_config(ref, cfg("ghost", "c1"), owner: "alice")
    assert push_rows(ref) == []

    # A parent in a different namespace does not legitimize the orphan.
    other = ref("orphan_other")
    :ok = Store.put(other, task("ghost", "alice"))
    assert {:error, :not_found} = Store.set_push_config(ref, cfg("ghost", "c1"), owner: "alice")
    assert push_rows(ref) == []
  end

  test "push config for a task with no parent is accepted only with :allow_orphan" do
    ref = ref("orphan_ok")
    config = cfg("ghost", "c1")

    assert {:ok, ^config} = Store.set_push_config(ref, config, allow_orphan: true)
    assert [%{config_id: "c1", owner: nil}] = push_rows(ref)

    assert {:ok, %{id: "c2", task_id: "ghost"}} =
             Store.set_push_config(ref, cfg("ghost", "c2"), allow_orphan: true, owner: "alice")

    owners = ref |> push_rows() |> Map.new(&{&1.config_id, &1.owner})
    assert owners == %{"c1" => nil, "c2" => "alice"}

    # Truthy-but-not-true values do not unlock it.
    assert {:error, :not_found} =
             Store.set_push_config(ref, cfg("ghost", "c3"), allow_orphan: "yes")
  end

  test "callbacks without :owner behave as before" do
    ref = ref("compat")
    :ok = Store.put(ref, task("t1", "alice"))

    assert {:ok, %Task{id: "t1"}} = Store.get(ref, "t1")
    assert {:ok, [%Task{id: "t1"}]} = Store.list(ref, "ctx-1")
    assert {:ok, _} = Store.set_push_config(ref, cfg("t1", "c1"))
    assert {:ok, %{id: "c1"}} = Store.get_push_config(ref, "t1", "c1")
    assert {:ok, [_]} = Store.list_push_configs(ref, "t1")
    assert :ok = Store.delete_push_config(ref, "t1", "c1")
    assert :ok = Store.delete(ref, "t1")
    assert {:error, :not_found} = Store.get(ref, "t1")
  end
end
