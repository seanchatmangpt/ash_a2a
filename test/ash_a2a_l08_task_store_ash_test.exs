defmodule AshA2A.L08TaskStoreAshTest do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Task, as: A2ATask
  alias AshA2A.TaskStore.Ash, as: Store

  defp task(id),
    do: %A2ATask{id: id, context_id: "ctx-l08", status: A2ATask.Status.new(:submitted)}

  test "concurrent creators with expected_version 0: exactly one wins" do
    ref = "l08-create-#{System.unique_integer([:positive])}"
    id = "t-#{System.unique_integer([:positive])}"

    results =
      1..8
      |> Task.async_stream(fn _ -> Store.put(ref, task(id), expected_version: 0) end,
        max_concurrency: 8,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &(&1 == {:error, :version_conflict})) == 7
    assert Store.version(ref, id) == 1
  end

  test "concurrent updaters at the same expected_version: exactly one wins" do
    ref = "l08-update-#{System.unique_integer([:positive])}"
    id = "t-#{System.unique_integer([:positive])}"
    assert :ok = Store.put(ref, task(id), expected_version: 0)

    results =
      1..8
      |> Task.async_stream(fn _ -> Store.put(ref, task(id), expected_version: 1) end,
        max_concurrency: 8,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.count(results, &(&1 == {:error, :version_conflict})) == 7
    assert Store.version(ref, id) == 2
  end

  # Direct compare-and-set courts: call commit/5 WITHOUT :global.trans and
  # without the `expected != current` pre-check, so only the data-layer guard
  # (update filter `version == ^current` / primary-key rejection) can arbitrate.
  test "commit/5 update: N writers holding the same stale version, exactly one wins" do
    ref = "l08-cas-update-#{System.unique_integer([:positive])}"
    id = "t-#{System.unique_integer([:positive])}"
    assert :ok = Store.put(ref, task(id), expected_version: 0)
    row = Store.fetch_row(ref, id)
    assert row.version == 1
    attrs = Store.columns_for(task(id), 2)

    results =
      1..8
      |> Elixir.Task.async_stream(fn _ -> Store.commit(row, ref, id, 1, attrs) end,
        max_concurrency: 8,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    msg =
      "compare-and-set not enforced by the data layer (Ash.DataLayer.Ets update filter " <>
        "`version == ^current` honoured?): #{inspect(results)}"

    assert Enum.count(results, &(&1 == :ok)) == 1, msg
    assert Enum.count(results, &(&1 == {:error, :version_conflict})) == 7, msg
    assert Store.version(ref, id) == 2
  end

  test "commit/5 create: N creators of the same key, exactly one wins" do
    ref = "l08-cas-create-#{System.unique_integer([:positive])}"
    id = "t-#{System.unique_integer([:positive])}"
    attrs = Store.columns_for(task(id), 1)

    results =
      1..8
      |> Elixir.Task.async_stream(fn _ -> Store.commit(nil, ref, id, 0, attrs) end,
        max_concurrency: 8,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, r} -> r end)

    msg =
      "duplicate-key rejection not enforced/mapped (primary key on namespace+task_id, " <>
        "conflict_error?/1 shape): #{inspect(results)}"

    assert Enum.count(results, &(&1 == :ok)) == 1, msg
    assert Enum.count(results, &(&1 == {:error, :version_conflict})) == 7, msg
    assert Store.version(ref, id) == 1
  end

  test "owner-scoped reads still work with the internal actor" do
    ref = "l08-owner-#{System.unique_integer([:positive])}"
    id = "t-#{System.unique_integer([:positive])}"
    assert :ok = Store.put(ref, task(id))
    assert {:ok, %A2ATask{id: ^id}} = Store.get(ref, id, owner: nil)
    assert {:error, :not_found} = Store.get(ref, id, owner: "someone-else")
  end
end
