defmodule AshA2A.TaskStoreAshPolicyTest do
  @moduledoc """
  Policy court for the Ash task store rows (real Ash ETS data layer). The
  store-internal actor is admitted; no actor, a foreign actor and a lookalike
  actor are forbidden on read, create, update and destroy.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{PushNotificationConfig, Task}
  alias AshA2A.TaskStore.Ash, as: Store
  alias AshA2A.TaskStore.Ash.{PushRow, TaskRow}

  @internal %AshA2A.TaskStore.Ash.InternalActor{}

  defp ref, do: "policy_#{System.unique_integer([:positive])}"

  defp task(id) do
    %Task{
      id: id,
      context_id: "ctx",
      status: %Task.Status{
        state: :working,
        timestamp: ~U[2026-01-01 00:00:00.000000Z],
        message: nil
      },
      history: [],
      artifacts: [],
      metadata: %{}
    }
  end

  defp row_attrs(ref, id), do: %{namespace: ref, task_id: id}

  test "store round-trips through the internal actor" do
    ref = ref()
    :ok = Store.put(ref, task("t1"))
    assert {:ok, %Task{id: "t1"}} = Store.get(ref, "t1")

    cfg = %PushNotificationConfig{id: "c1", task_id: "t1", url: "http://127.0.0.1:2/hook"}
    assert {:ok, _} = Store.set_push_config(ref, cfg)
    assert {:ok, %PushNotificationConfig{id: "c1"}} = Store.get_push_config(ref, "t1", "c1")
  end

  test "rows are readable by the internal actor and forbidden to everyone else" do
    ref = ref()
    :ok = Store.put(ref, task("t1"))

    assert Enum.any?(Ash.read!(TaskRow, actor: @internal), &(&1.namespace == ref))

    for actor <- [nil, %{}, %{a2a_task_store: :external}, %{"a2a_task_store" => :internal}] do
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(TaskRow, actor: actor)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(PushRow, actor: actor)
    end
  end

  test "create is forbidden without the internal actor and writes nothing" do
    ref = ref()

    for actor <- [nil, %{a2a_task_store: :external}] do
      assert {:error, %Ash.Error.Forbidden{}} =
               TaskRow
               |> Ash.Changeset.for_create(:create, row_attrs(ref, "t1"), actor: actor)
               |> Ash.create(actor: actor)
    end

    assert {:error, :not_found} = Store.get(ref, "t1")
  end

  test "update and destroy are forbidden for a foreign actor; the row is unchanged" do
    ref = ref()
    :ok = Store.put(ref, task("t1"))
    row = Store.fetch_row(ref, "t1")
    foreign = %{a2a_task_store: :external}

    assert {:error, %Ash.Error.Forbidden{}} =
             row
             |> Ash.Changeset.for_update(:update, %{status_state: "completed"}, actor: foreign)
             |> Ash.update(actor: foreign)

    assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(row, actor: foreign)

    assert %TaskRow{status_state: "working", version: 1} = Store.fetch_row(ref, "t1")
    assert {:ok, %Task{id: "t1"}} = Store.get(ref, "t1")
  end

  test "stale expected_version is refused and leaves the stored row intact" do
    ref = ref()
    :ok = Store.put(ref, task("t1"))
    assert {:error, :version_conflict} = Store.put(ref, task("t1"), expected_version: 0)
    assert {:error, :version_conflict} = Store.put(ref, task("t1"), expected_version: 7)
    assert 1 = Store.version(ref, "t1")
    assert :ok = Store.put(ref, task("t1"), expected_version: 1)
    assert 2 = Store.version(ref, "t1")
  end
end
