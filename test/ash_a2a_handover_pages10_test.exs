# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HandoverPages10Test do
  @moduledoc """
  Court for Armstrong-audit L5 on `AshA2A.Cluster.Handover.list_checkpointed/2`:
  pages are walked by token (page 1 once), duplicates across pages collapse,
  and `:max_pages` bounds the walk with a typed error.

  The store is a hand-written real `TaskStore` over the ETS store that records
  the `page_token` of every `list_all` call in an Agent. No sleeps.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Cluster.{Checkpoint, Handover}
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore

  defmodule CountingStore do
    @moduledoc false
    # ref = {ets_name, agent}
    def get({ets, _agent}, id), do: TaskStore.ETS.get(ets, id)
    def put({ets, _agent}, task), do: TaskStore.ETS.put(ets, task)

    def list_all({ets, agent}, opts) do
      Agent.update(agent, &[Keyword.get(opts, :page_token) | &1])
      TaskStore.ETS.list_all(ets, opts)
    end
  end

  defmodule OverlapStore do
    @moduledoc false
    # Serves two scripted pages whose middle task repeats across the boundary.
    def get({ets, _agent, _ids}, id), do: TaskStore.ETS.get(ets, id)
    def put({ets, _agent, _ids}, task), do: TaskStore.ETS.put(ets, task)

    def list_all({ets, agent, [a, b, c]}, opts) do
      Agent.update(agent, &[Keyword.get(opts, :page_token) | &1])
      fetch = fn id -> elem(TaskStore.ETS.get(ets, id), 1) end

      case Keyword.get(opts, :page_token) do
        nil -> {:ok, %{tasks: [fetch.(a), fetch.(b)], next_page_token: "p2"}}
        "p2" -> {:ok, %{tasks: [fetch.(b), fetch.(c)], next_page_token: ""}}
      end
    end
  end

  defp seed!(n) do
    ets = :"handover10_ets_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: ets]}, id: ets)

    ids =
      for i <- 1..n do
        id = "h10-#{String.pad_leading(Integer.to_string(i), 5, "0")}"
        :ok = TaskStore.ETS.put(ets, Task.new(id: id))
        Checkpoint.land({TaskStore.ETS, ets}, id, %{step: i})
        id
      end

    {ets, ids}
  end

  defp tokens(agent), do: agent |> Agent.get(& &1) |> Enum.reverse()

  test "1200 checkpointed tasks take 3 token-chained list_all calls, each task once" do
    {ets, ids} = seed!(1200)
    agent = start_supervised!({Agent, fn -> [] end}, id: :calls)

    assert {:ok, tasks} = Handover.list_checkpointed({CountingStore, {ets, agent}})

    assert Enum.sort(Enum.map(tasks, & &1.id)) == Enum.sort(ids)

    [first | rest] = tokens(agent)
    assert first == nil
    assert length(rest) == 2
    assert Enum.all?(rest, &is_binary/1)
    assert length(Enum.uniq(rest)) == 2
  end

  test ":max_pages below the page count returns :too_many_pages" do
    {ets, _ids} = seed!(1200)
    agent = start_supervised!({Agent, fn -> [] end}, id: :calls)

    assert {:error, :too_many_pages} =
             Handover.list_checkpointed({CountingStore, {ets, agent}}, max_pages: 2)

    assert length(tokens(agent)) == 2

    assert {:ok, tasks} =
             Handover.list_checkpointed({CountingStore, {ets, agent}}, max_pages: 3)

    assert length(tasks) == 1200
  end

  test "rehydrate surfaces the cap error" do
    {ets, _ids} = seed!(600)
    agent = start_supervised!({Agent, fn -> [] end}, id: :calls)

    assert {:error, [%{task_id: nil, reason: :too_many_pages}]} =
             Handover.rehydrate({CountingStore, {ets, agent}}, fn _, _ -> {:ok, :done} end,
               max_pages: 1
             )
  end

  test "invalid :max_pages raises" do
    {ets, _ids} = seed!(1)
    agent = start_supervised!({Agent, fn -> [] end}, id: :calls)

    assert_raise ArgumentError, fn ->
      Handover.list_checkpointed({CountingStore, {ets, agent}}, max_pages: 0)
    end
  end

  test "task ids repeated across pages are returned once" do
    {ets, ids} = seed!(3)
    agent = start_supervised!({Agent, fn -> [] end}, id: :calls)

    assert {:ok, tasks} = Handover.list_checkpointed({OverlapStore, {ets, agent, ids}})
    assert Enum.map(tasks, & &1.id) == ids
    assert tokens(agent) == [nil, "p2"]
  end
end
