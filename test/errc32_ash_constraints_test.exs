defmodule AshA2A.Errc32AshConstraintsTest do
  use ExUnit.Case, async: false

  alias AshA2A.TaskStore.Ash.{InternalActor, PushRow, TaskRow}

  @actor %InternalActor{}

  test "TaskRow rejects an over-long task_id" do
    assert {:error, _} =
             Ash.create(
               TaskRow,
               %{namespace: "errc32", task_id: String.duplicate("a", 1025)},
               action: :create,
               actor: @actor
             )
  end

  test "TaskRow accepts a normal task_id and starts at version 1" do
    id = "errc32-" <> Integer.to_string(System.unique_integer([:positive]))

    assert {:ok, row} =
             Ash.create(TaskRow, %{namespace: "errc32", task_id: id},
               action: :create,
               actor: @actor
             )

    assert row.version == 1
  end

  test "version attributes carry min: 1" do
    for res <- [TaskRow, PushRow] do
      assert Ash.Resource.Info.attribute(res, :version).constraints[:min] == 1
    end
  end
end
