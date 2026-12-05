defmodule AshA2A.TaskStoreAshHardening9Test do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{PushNotificationConfig, Task}
  alias AshA2A.TaskStore.Ash, as: Store
  alias AshA2A.TaskStore.Ash.{PushRow, TaskRow}

  defp ref, do: "h9_#{System.unique_integer([:positive])}"

  defp task(id) do
    %Task{
      id: id,
      context_id: "ctx",
      status: %Task.Status{state: :working, timestamp: DateTime.utc_now(), message: nil},
      metadata: %{}
    }
  end

  defp push(task_id, id, url \\ "https://x.test/hook"),
    do: %PushNotificationConfig{id: id, task_id: task_id, url: url}

  # list_all/2 returns one filtered page (default size) plus a token.
  defp collect_all(r, token, acc) do
    opts = if token, do: [page_token: token], else: []
    {:ok, page} = Store.list_all(r, opts)

    case page do
      %{tasks: tasks, next_page_token: next} when next in [nil, ""] -> acc ++ tasks
      %{tasks: tasks, next_page_token: next} -> collect_all(r, next, acc ++ tasks)
    end
  end

  test "list_all and list_push_configs return every row across more than one page" do
    r = ref()
    n = 250

    for i <- 1..n do
      :ok = Store.put(r, task("t#{String.pad_leading("#{i}", 4, "0")}"))
    end

    all = collect_all(r, nil, [])
    assert length(all) == n
    assert length(Enum.uniq_by(all, & &1.id)) == n

    {:ok, ctx_tasks} = Store.list(r, "ctx")
    assert length(ctx_tasks) == n

    for i <- 1..n do
      {:ok, _} = Store.set_push_config(r, push("t0001", "c#{String.pad_leading("#{i}", 4, "0")}"))
    end

    {:ok, configs} = Store.list_push_configs(r, "t0001")
    assert length(configs) == n
    assert length(Enum.uniq_by(configs, & &1.id)) == n
  end

  test "stale push update is refused with :version_conflict and leaves the winner intact" do
    r = ref()
    :ok = Store.put(r, task("t1"))
    {:ok, _} = Store.set_push_config(r, push("t1", "c1", "https://a.test/"))

    stale = Store.fetch_push_row(r, "t1", "c1")
    assert %PushRow{version: 1} = stale

    {:ok, _} = Store.set_push_config(r, push("t1", "c1", "https://b.test/"))
    assert %PushRow{version: 2} = Store.fetch_push_row(r, "t1", "c1")

    assert {:error, :version_conflict} =
             Store.commit_push(stale, push("t1", "c1", "https://stale.test/"))

    assert {:ok, %PushNotificationConfig{url: "https://b.test/"}} =
             Store.get_push_config(r, "t1", "c1")
  end

  test "concurrent set_push_config calls serialize; version equals writes + 1" do
    r = ref()
    :ok = Store.put(r, task("t1"))
    {:ok, _} = Store.set_push_config(r, push("t1", "c1"))

    1..20
    |> Enum.map(fn i ->
      Elixir.Task.async(fn ->
        Store.set_push_config(r, push("t1", "c1", "https://x.test/#{i}"))
      end)
    end)
    |> Enum.each(fn t -> assert {:ok, _} = Elixir.Task.await(t) end)

    assert %PushRow{version: 21} = Store.fetch_push_row(r, "t1", "c1")
  end

  test "push create cannot seed version" do
    r = ref()
    actor = [actor: %AshA2A.TaskStore.Ash.InternalActor{}]

    assert {:error, _} =
             PushRow
             |> Ash.Changeset.for_create(
               :create,
               %{namespace: r, task_id: "t1", config_id: "c1", version: 50},
               actor
             )
             |> Ash.create(actor)
  end

  test "forged plain-map actors are forbidden; the struct is admitted" do
    r = ref()
    :ok = Store.put(r, task("t1"))

    for actor <- [%{a2a_task_store: :internal}, %{scope: :internal}, nil] do
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(TaskRow, actor: actor)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(PushRow, actor: actor)
    end

    assert Enum.any?(
             Ash.read!(TaskRow, actor: AshA2A.TaskStore.Ash.InternalActor.new()),
             &(&1.namespace == r)
           )
  end
end
