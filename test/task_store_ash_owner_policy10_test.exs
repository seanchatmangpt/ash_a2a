defmodule AshA2A.TaskStoreAshOwnerPolicy10Test do
  @moduledoc """
  Daniel audit #10: tenant isolation enforced by an Ash policy, not only by
  caller-supplied `owner:` opts. Real resources over the ETS data layer.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Task
  alias AshA2A.TaskStore.Ash, as: Store
  alias AshA2A.TaskStore.Ash.{InternalActor, OwnerActor, OwnerCheck, PushRow, TaskRow}

  @internal %InternalActor{}

  defp ref, do: "ownerpol_#{System.unique_integer([:positive])}"

  defp task(id, owner) do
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
      metadata: %{AshA2A.Transport.Runtime.owner_key() => owner}
    }
  end

  defp setup_rows do
    ref = ref()
    :ok = Store.put(ref, task("ta", "alice"))
    :ok = Store.put(ref, task("tb", "bob"))
    ref
  end

  defp visible(ref, actor) do
    TaskRow
    |> Ash.read!(actor: actor)
    |> Enum.filter(&(&1.namespace == ref))
    |> Enum.map(& &1.task_id)
    |> Enum.sort()
  end

  test "OwnerActor reads only its own rows; internal actor reads all" do
    ref = setup_rows()
    assert visible(ref, OwnerActor.new("alice")) == ["ta"]
    assert visible(ref, OwnerActor.new("bob")) == ["tb"]
    assert visible(ref, OwnerActor.new("carol")) == []
    assert visible(ref, @internal) == ["ta", "tb"]
  end

  test "OwnerActor cannot update another owner's row but can update its own" do
    ref = setup_rows()
    alice = OwnerActor.new("alice")
    b_row = Store.fetch_row(ref, "tb")

    assert {:error, %Ash.Error.Forbidden{}} =
             b_row
             |> Ash.Changeset.for_update(:update, %{status_state: "completed"}, actor: alice)
             |> Ash.update(actor: alice)

    assert %TaskRow{status_state: "working", version: 1} = Store.fetch_row(ref, "tb")

    a_row = Store.fetch_row(ref, "ta")

    assert {:ok, %TaskRow{status_state: "completed"}} =
             a_row
             |> Ash.Changeset.for_update(:update, %{status_state: "completed"}, actor: alice)
             |> Ash.update(actor: alice)
  end

  test "OwnerActor cannot destroy another owner's row but can destroy its own" do
    ref = setup_rows()
    alice = OwnerActor.new("alice")

    assert {:error, %Ash.Error.Forbidden{}} =
             ref |> Store.fetch_row("tb") |> Ash.destroy(actor: alice)

    assert %TaskRow{} = Store.fetch_row(ref, "tb")

    assert :ok = ref |> Store.fetch_row("ta") |> Ash.destroy(actor: alice)
    assert visible(ref, @internal) == ["tb"]
  end

  test "PushRow reads are owner-filtered too" do
    ref = ref()

    for {id, owner} <- [{"p1", "alice"}, {"p2", "bob"}] do
      PushRow
      |> Ash.Changeset.for_create(
        :create,
        %{namespace: ref, task_id: id, config_id: "c", owner: owner, payload: %{}},
        actor: @internal
      )
      |> Ash.create!(actor: @internal)
    end

    ids = fn actor ->
      PushRow
      |> Ash.read!(actor: actor)
      |> Enum.filter(&(&1.namespace == ref))
      |> Enum.map(& &1.task_id)
    end

    assert ids.(OwnerActor.new("alice")) == ["p1"]
    assert Enum.sort(ids.(@internal)) == ["p1", "p2"]
  end

  test "term owners are matched through the injective encoding" do
    ref = ref()
    :ok = Store.put(ref, task("tt", {:tenant, 1}))
    assert visible(ref, OwnerActor.new({:tenant, 1})) == ["tt"]
    assert visible(ref, OwnerActor.new({:tenant, 2})) == []
    assert visible(ref, OwnerActor.new(inspect({:tenant, 1}))) == []
  end

  test "unknown actors are forbidden" do
    for actor <- [nil, %{}, %{owner: "alice"}, %{a2a_task_store: :internal}] do
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(TaskRow, actor: actor)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(PushRow, actor: actor)
    end
  end

  test "namespace-scoped actor cannot see another namespace" do
    ref1 = setup_rows()
    ref2 = setup_rows()
    scoped = OwnerActor.new("alice", ref1)

    assert visible(ref1, scoped) == ["ta"]
    assert visible(ref2, scoped) == []
    # default (nil namespace) = any namespace
    assert visible(ref2, OwnerActor.new("alice")) == ["ta"]

    nil_ref = ref()
    :ok = Store.put(nil_ref, task("tn", nil))
    other = ref()
    :ok = Store.put(other, task("tn2", nil))
    assert visible(nil_ref, OwnerActor.new(nil, nil_ref)) == ["tn"]
    assert visible(other, OwnerActor.new(nil, nil_ref)) == []
    assert visible(other, OwnerActor.new(nil)) == ["tn2"]
  end

  test "owner change is refused for OwnerActor, allowed for internal" do
    ref = setup_rows()
    alice = OwnerActor.new("alice")
    row = Store.fetch_row(ref, "ta")

    assert {:error, _} =
             row
             |> Ash.Changeset.for_update(:update, %{owner: "bob"}, actor: alice)
             |> Ash.update(actor: alice)

    assert Store.fetch_row(ref, "ta").owner == "alice"

    assert {:ok, %TaskRow{owner: "alice"}} =
             row
             |> Ash.Changeset.for_update(:update, %{owner: "alice"}, actor: alice)
             |> Ash.update(actor: alice)

    row = Store.fetch_row(ref, "ta")

    assert {:ok, %TaskRow{owner: "bob"}} =
             row
             |> Ash.Changeset.for_update(:update, %{owner: "bob"}, actor: @internal)
             |> Ash.update(actor: @internal)
  end

  test ":anonymous normalizes to ownerless: stored nil, reachable by :anonymous and nil actors" do
    ref = ref()
    :ok = Store.put(ref, task("an", :anonymous))
    assert Store.fetch_row(ref, "an").owner == nil
    assert visible(ref, OwnerActor.new(:anonymous)) == ["an"]
    assert visible(ref, OwnerActor.new(nil)) == ["an"]
  end

  test "atomic owner re-parenting is refused for OwnerActor, allowed for internal" do
    ref = setup_rows()
    alice = OwnerActor.new("alice")
    row = Store.fetch_row(ref, "ta")

    assert {:error, _} =
             row
             |> Ash.Changeset.for_update(:update, %{}, actor: alice)
             |> Ash.Changeset.atomic_update(:owner, "bob")
             |> Ash.update(actor: alice)

    assert Store.fetch_row(ref, "ta").owner == "alice"

    scoped = OwnerActor.new("alice", ref)

    assert {:error, _} =
             row
             |> Ash.Changeset.for_update(:update, %{}, actor: scoped)
             |> Ash.Changeset.atomic_update(:namespace, "elsewhere")
             |> Ash.update(actor: scoped)

    assert Store.fetch_row(ref, "ta").namespace == ref

    assert {:ok, %TaskRow{owner: "bob"}} =
             row
             |> Ash.Changeset.for_update(:update, %{}, actor: @internal)
             |> Ash.Changeset.atomic_update(:owner, "bob")
             |> Ash.update(actor: @internal)
  end

  test "OwnerCheck.encode_owner agrees with the encoding the store stamps" do
    ref = ref()

    for {id, owner} <- [
          {"e1", "plain"},
          {"e2", <<0, "nul">>},
          {"e3", {:tenant, 9}},
          {"e4", %{a: 1}}
        ] do
      :ok = Store.put(ref, task(id, owner))
      assert Store.fetch_row(ref, id).owner == OwnerCheck.encode_owner(owner)
    end
  end
end
