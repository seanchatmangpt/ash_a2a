defmodule AshA2A.ErrC32TaskStoreETSTest do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.TaskStore.ETS

  defp uniq(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  test "invalid max_tasks is a typed error, not a crash" do
    assert {:error, {:invalid_max_tasks, 0}} = ETS.start_link(name: uniq(:bad), max_tasks: 0)
    assert {:error, {:invalid_max_tasks, "x"}} = ETS.start_link(name: uniq(:bad), max_tasks: "x")
  end

  test "child_spec ids are unique per store name and both stores start under one supervisor" do
    a = uniq(:ts_a)
    b = uniq(:ts_b)
    assert ETS.child_spec(name: a).id != ETS.child_spec(name: b).id

    {:ok, sup} =
      Supervisor.start_link([ETS.child_spec(name: a), ETS.child_spec(name: b)],
        strategy: :one_for_one
      )

    assert [_, _] = Supervisor.which_children(sup)
    assert {:error, :not_found} = ETS.get(a, "missing")
    assert {:error, :not_found} = ETS.get(b, "missing")
  end

  test "task and push tables are created with read and write concurrency" do
    name = uniq(:ts_conc)
    start_supervised!({ETS, name: name})

    for t <- [name, :"#{name}_push"] do
      assert :ets.info(t, :read_concurrency) == true
      assert :ets.info(t, :write_concurrency) != false
    end
  end
end
