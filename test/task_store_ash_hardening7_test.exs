defmodule AshA2A.TaskStoreAshHardening7Test do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{PushNotificationConfig, Task}
  alias AshA2A.TaskStore.Ash, as: Store
  alias AshA2A.TaskStore.Ash.{PushRow, TaskRow}

  defp ref, do: "h7_#{System.unique_integer([:positive])}"

  defp task(id, owner) do
    %Task{
      id: id,
      context_id: "ctx",
      status: %Task.Status{state: :working, timestamp: DateTime.utc_now(), message: nil},
      metadata: %{AshA2A.Transport.Runtime.owner_key() => owner}
    }
  end

  defp push(task_id, id),
    do: %PushNotificationConfig{id: id, task_id: task_id, url: "https://x.test/hook"}

  test "delete cascades push configs so a later owner does not inherit the webhook" do
    r = ref()
    :ok = Store.put(r, task("t1", "alice"))
    {:ok, _} = Store.set_push_config(r, push("t1", "c1"), owner: "alice")
    {:ok, _} = Store.set_push_config(r, push("t1", "c2"), owner: "alice")

    assert :ok = Store.delete(r, "t1", owner: "alice")
    assert {:ok, []} = Store.list_push_configs(r, "t1")

    :ok = Store.put(r, task("t1", "bob"))
    assert {:ok, []} = Store.list_push_configs(r, "t1", owner: "bob")
    assert {:error, :not_found} = Store.get_push_config(r, "t1", "c1")
  end

  test "owner-scoped delete by a foreign owner leaves push configs intact" do
    r = ref()
    :ok = Store.put(r, task("t1", "alice"))
    {:ok, _} = Store.set_push_config(r, push("t1", "c1"), owner: "alice")
    assert :ok = Store.delete(r, "t1", owner: "mallory")
    assert {:ok, [_]} = Store.list_push_configs(r, "t1", owner: "alice")
  end

  test "binary owner textually equal to inspect(term) cannot read the tuple-owner task" do
    r = ref()
    :ok = Store.put(r, task("t1", {:t, 1}))

    assert {:error, :not_found} = Store.get(r, "t1", owner: "{:t, 1}")
    assert {:ok, %Task{id: "t1"}} = Store.get(r, "t1", owner: {:t, 1})
  end

  test "NUL-leading binary owner cannot collide with a term owner encoding" do
    r = ref()
    :ok = Store.put(r, task("t1", {:t, 1}))
    forged = <<0, "term:", inspect({:t, 1})::binary>>
    assert {:error, :not_found} = Store.get(r, "t1", owner: forged)
  end

  test "create cannot seed version; stored version starts at 1" do
    r = ref()

    assert {:error, _} =
             TaskRow
             |> Ash.Changeset.for_create(
               :create,
               %{namespace: r, task_id: "t1", version: 999},
               actor: %AshA2A.TaskStore.Ash.InternalActor{}
             )
             |> Ash.create(actor: %AshA2A.TaskStore.Ash.InternalActor{})

    :ok = Store.put(r, task("t1", "alice"))
    assert Store.version(r, "t1") == 1
  end

  test "push row update does not accept :owner" do
    r = ref()
    actor = [actor: %AshA2A.TaskStore.Ash.InternalActor{}]

    {:ok, row} =
      PushRow
      |> Ash.Changeset.for_create(
        :create,
        %{namespace: r, task_id: "t1", config_id: "c1", owner: "alice"},
        actor
      )
      |> Ash.create(actor)

    assert {:error, _} =
             row
             |> Ash.Changeset.for_update(:update, %{owner: "mallory"}, actor)
             |> Ash.update(actor)
  end
end
