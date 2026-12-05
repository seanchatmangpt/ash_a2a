defmodule AshA2A.TaskStoreAshOwnerEncoding14Test do
  @moduledoc """
  One owner encoding (`OwnerCheck.encode_owner/1`) shared by the store and the
  policy; long terms do not collide; `:anonymous` is ownerless in both.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Task
  alias AshA2A.TaskStore.Ash, as: Store
  alias AshA2A.TaskStore.Ash.{OwnerActor, OwnerCheck, TaskRow}

  defp ref, do: "ownerenc14_#{System.unique_integer([:positive])}"

  defp task(id, owner) do
    metadata =
      if owner == :none, do: %{}, else: %{AshA2A.Transport.Runtime.owner_key() => owner}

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
      metadata: metadata
    }
  end

  defp long_owner(tail),
    do: {"tenant", Enum.to_list(1..2000), String.duplicate("x", 5000) <> tail}

  test "long owner terms differing only at the tail encode differently" do
    a = long_owner("a")
    b = long_owner("b")
    assert String.length(inspect(a, limit: :infinity, printable_limit: :infinity)) > 4096
    refute OwnerCheck.encode_owner(a) == OwnerCheck.encode_owner(b)
  end

  test "long owners are isolated in the store and the policy" do
    ref = ref()
    a = long_owner("a")
    b = long_owner("b")
    :ok = Store.put(ref, task("ta", a))
    :ok = Store.put(ref, task("tb", b))

    assert {:ok, %Task{id: "ta"}} = Store.get(ref, "ta", owner: a)
    assert {:error, :not_found} = Store.get(ref, "ta", owner: b)
    assert {:ok, %Task{id: "tb"}} = Store.get(ref, "tb", owner: b)

    assert Store.fetch_row(ref, "ta").owner == OwnerCheck.encode_owner(a)

    visible =
      TaskRow
      |> Ash.read!(actor: OwnerActor.new(a))
      |> Enum.filter(&(&1.namespace == ref))
      |> Enum.map(& &1.task_id)

    assert visible == ["ta"]
  end

  test "short owners keep their existing stored form" do
    ref = ref()
    :ok = Store.put(ref, task("s1", "principal:u1"))
    :ok = Store.put(ref, task("s2", {"alice", "acme"}))
    :ok = Store.put(ref, task("s3", <<0, "x">>))

    assert Store.fetch_row(ref, "s1").owner == "principal:u1"
    assert Store.fetch_row(ref, "s2").owner == <<0, "term:", ~s({"alice", "acme"})::binary>>
    assert Store.fetch_row(ref, "s3").owner == <<0, "bin:", 0, "x">>
  end

  test ":anonymous is ownerless in the store stamp, store scope and policy" do
    ref = ref()
    :ok = Store.put(ref, task("an", :anonymous))
    :ok = Store.put(ref, task("no", :none))
    :ok = Store.put(ref, task("al", "alice"))

    assert Store.fetch_row(ref, "an").owner == nil
    assert OwnerCheck.normalize_owner(:anonymous) == nil
    assert OwnerCheck.normalize_owner(nil) == nil

    assert {:ok, %Task{}} = Store.get(ref, "an", owner: :anonymous)
    assert {:ok, %Task{}} = Store.get(ref, "no", owner: :anonymous)
    assert {:error, :not_found} = Store.get(ref, "al", owner: :anonymous)

    for who <- [:anonymous, nil] do
      ids =
        TaskRow
        |> Ash.read!(actor: OwnerActor.new(who))
        |> Enum.filter(&(&1.namespace == ref))
        |> Enum.map(& &1.task_id)
        |> Enum.sort()

      assert ids == ["an", "no"]
    end
  end
end
