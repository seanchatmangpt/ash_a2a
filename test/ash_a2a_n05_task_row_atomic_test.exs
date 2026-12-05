defmodule AshA2A.N05TaskRowAtomicTest do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Task, as: A2ATask
  alias AshA2A.TaskStore.Ash, as: Store
  alias AshA2A.TaskStore.Ash.TaskRow

  require Ash.Query
  require Ash.Expr

  @writers 16

  defp task(id, state, generation) do
    %A2ATask{
      id: id,
      context_id: "ctx-n05",
      status: %A2ATask.Status{state: state, timestamp: ~U[2026-01-01 00:00:00.000000Z]},
      generation: generation,
      metadata: %{}
    }
  end

  defp ref, do: "n05_#{System.unique_integer([:positive])}"

  test "concurrent creators with expected_version 0: exactly one wins" do
    ref = ref()

    results =
      1..@writers
      |> Elixir.Task.async_stream(
        fn _ -> Store.put(ref, task("t1", :working, 1), expected_version: 0) end,
        max_concurrency: @writers,
        # Deadline, not a wait: 16 writers serialize through :global.trans, whose
        # contention path is randomized-backoff polling; 5s was load-sensitive.
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &(&1 == {:error, :version_conflict})) == @writers - 1
    assert Store.version(ref, "t1") == 1
  end

  test "concurrent updaters from the same version: exactly one wins" do
    ref = ref()
    :ok = Store.put(ref, task("t2", :working, 1))

    results =
      1..@writers
      |> Elixir.Task.async_stream(
        fn _ -> Store.put(ref, task("t2", :working, 2), expected_version: 1) end,
        max_concurrency: @writers,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Store.version(ref, "t2") == 2
  end

  # `Ash.DataLayer.Ets` performs the filter check and the write as separate steps
  # (ets.ex `do_update/7`: get, filter_matches, put), so the row-level filter is a
  # compare-and-set only for serialized writers; concurrent atomicity is the
  # store's per-task lock (covered by the two concurrent tests above).
  test "row-level update with a stale version filter is refused once the version moved" do
    ref = ref()
    :ok = Store.put(ref, task("t3", :working, 1))

    row =
      TaskRow
      |> Ash.Query.filter(namespace == ^ref and task_id == "t3")
      |> Ash.read_one!(authorize?: false)

    attempt = fn ->
      row
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.filter(Ash.Expr.expr(version == 1))
      |> Ash.update(authorize?: false)
    end

    assert {:ok, _} = attempt.()
    assert Store.version(ref, "t3") == 2

    results = for _ <- 1..@writers, do: attempt.()

    assert Enum.all?(results, &match?({:error, _}, &1))
    assert Store.version(ref, "t3") == 2
  end

  test "falsifier: :update no longer accepts a caller-supplied version" do
    ref = ref()
    :ok = Store.put(ref, task("t4", :working, 1))

    row =
      TaskRow
      |> Ash.Query.filter(namespace == ^ref and task_id == "t4")
      |> Ash.read_one!(authorize?: false)

    changeset = Ash.Changeset.for_update(row, :update, %{version: 99}, authorize?: false)

    refute changeset.valid?
    assert Enum.any?(changeset.errors, &match?(%Ash.Error.Invalid.NoSuchInput{}, &1))
    assert Store.version(ref, "t4") == 1
  end
end
