# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc27EtsEvictionTest do
  @moduledoc """
  ERRC-27 courts for `Protocol.TaskStore.ETS`, real store, final-state assertions:

    * overflow evicts terminal (completed) tasks first and keeps working ones
    * `put_checked/2` reports `:written` then `:stale` for an older generation
    * the 100-config push limit refuses a 101st distinct id, replace still works
    * a nil-generation write never overwrites an integer-generation row
  """
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.PushNotificationConfig
  alias AshA2A.Protocol.Task, as: ProtoTask
  alias AshA2A.Protocol.Task.Status
  alias AshA2A.Protocol.TaskStore.ETS, as: TaskETS

  defp start_store(opts \\ []) do
    table = :"errc27_tasks_#{System.unique_integer([:positive])}"
    start_supervised!({TaskETS, [name: table] ++ opts})
    table
  end

  defp task(id, state, gen \\ 1) do
    %ProtoTask{
      id: id,
      context_id: "ctx-27",
      status: %Status{state: state, timestamp: DateTime.utc_now()},
      generation: gen
    }
  end

  defp ids(table) do
    {:ok, tasks} = TaskETS.list(table, "ctx-27")
    tasks |> Enum.map(& &1.id) |> Enum.sort()
  end

  test "overflow evicts completed tasks first and keeps working ones" do
    table = start_store(max_tasks: 5)

    # Oldest are the working tasks: pure oldest-first eviction would drop them.
    for id <- ["w1", "w2"], do: :ok = TaskETS.put(table, task(id, :working))
    for id <- ["c1", "c2", "c3"], do: :ok = TaskETS.put(table, task(id, :completed))
    assert ids(table) == ["c1", "c2", "c3", "w1", "w2"]

    for id <- ["w3", "w4", "w5"], do: :ok = TaskETS.put(table, task(id, :working))

    assert ids(table) == ["w1", "w2", "w3", "w4", "w5"]
    for id <- ["c1", "c2", "c3"], do: assert({:error, :not_found} = TaskETS.get(table, id))
  end

  test "put_checked returns :written then :stale for an older generation" do
    table = start_store()

    assert {:ok, :written} = TaskETS.put_checked(table, task("g1", :working, 5))
    assert {:ok, :stale} = TaskETS.put_checked(table, task("g1", :completed, 3))

    assert {:ok, %ProtoTask{generation: 5, status: %Status{state: :working}}} =
             TaskETS.get(table, "g1")

    assert {:ok, :written} = TaskETS.put_checked(table, task("g1", :completed, 6))
    assert {:ok, %ProtoTask{generation: 6}} = TaskETS.get(table, "g1")
  end

  test "101st distinct push config id is refused; replacing an existing id works" do
    table = start_store()
    :ok = TaskETS.put(table, task("p1", :working))

    config = fn id, url ->
      %PushNotificationConfig{id: id, task_id: "p1", url: url}
    end

    for i <- 1..100 do
      assert {:ok, _} = TaskETS.set_push_config(table, config.("cfg-#{i}", "https://e.test/#{i}"))
    end

    assert {:error, :push_config_limit_exceeded} =
             TaskETS.set_push_config(table, config.("cfg-101", "https://e.test/101"))

    assert {:error, :not_found} = TaskETS.get_push_config(table, "p1", "cfg-101")

    assert {:ok, _} = TaskETS.set_push_config(table, config.("cfg-7", "https://e.test/replaced"))

    assert {:ok, %{url: "https://e.test/replaced"}} =
             TaskETS.get_push_config(table, "p1", "cfg-7")

    assert {:ok, configs} = TaskETS.list_push_configs(table, "p1")
    assert length(configs) == 100
  end

  test "nil-generation write does not overwrite an integer-generation row" do
    table = start_store()

    assert {:ok, :written} = TaskETS.put_checked(table, task("n1", :working, 4))
    assert {:ok, :stale} = TaskETS.put_checked(table, task("n1", :completed, nil))

    assert {:ok, %ProtoTask{generation: 4, status: %Status{state: :working}}} =
             TaskETS.get(table, "n1")
  end
end
