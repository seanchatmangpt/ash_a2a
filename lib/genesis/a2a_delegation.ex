# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.A2aDelegation do
  @moduledoc """
  Genesis Slot 6 (A2A) delegation-graph admission (`0xE843`/`0xE844`,
  RW-A2A-04 / RW-A2A-05).

  A delegation graph is an edge list of `{delegating_agent, delegated_agent}`
  tuples over `a2a:delegatesTo`. Admission enforces two laws, in order:

  1. **Acyclicity (`0xE843`, RW-A2A-04)** — the graph must be a DAG; a
     `a2a:delegatesTo` cycle is a typed refusal `{:error, :"0xE843"}`.
     Detection is a depth-first walk with a visiting set over
     input-order edge iteration, so the verdict is a pure function of the
     edge list.
  2. **Depth ceiling (`0xE844`, RW-A2A-05)** — the longest delegation chain
     must respect the `a2a:maxDepth` bound (chain edges counted; default 8).
     Exceeding the ceiling is a typed refusal `{:error, :"0xE844"}`.

  Purity contract: `check/2` is a pure function of the edge list and options;
  no clock, no process state, no I/O.
  """

  @moduledoc since: "26.12.13"

  @typedoc "Genesis typed refusal: delegation cycle (RW-A2A-04)."
  @type cycle_refusal :: {:error, :"0xE843"}

  @typedoc "Genesis typed refusal: delegation depth bound exceeded (RW-A2A-05)."
  @type depth_refusal :: {:error, :"0xE844"}

  @typedoc "One `a2a:delegatesTo` edge: `{delegating_agent, delegated_agent}`."
  @type edge :: {term(), term()}

  @default_max_depth 8

  @doc "The default `a2a:maxDepth` ceiling applied when no option is given."
  @spec default_max_depth() :: pos_integer()
  def default_max_depth, do: @default_max_depth

  @doc """
  Validates the delegation DAG: acyclic and within the `a2a:maxDepth`
  ceiling.

      iex> AshA2A.Genesis.A2aDelegation.check([{"a", "b"}, {"b", "c"}])
      :ok

  Options: `:max_depth` (pos integer, default `#{@default_max_depth}`).
  Returns `:ok`, `{:error, :"0xE843"}` on a cycle, or `{:error, :"0xE844"}`
  when the longest delegation chain exceeds the ceiling.
  """
  @doc since: "26.12.13"
  @spec check([edge()], keyword()) :: :ok | cycle_refusal() | depth_refusal()
  def check(edges, opts \\ []) when is_list(edges) and is_list(opts) do
    max_depth = Keyword.get(opts, :max_depth, @default_max_depth)

    with {:ok, graph, nodes} <- build_graph(edges),
         :ok <- check_acyclic(graph, nodes),
         :ok <- check_depth(graph, nodes, max_depth) do
      :ok
    end
  end

  defp build_graph(edges) do
    Enum.reduce_while(edges, {:ok, %{}, MapSet.new()}, fn edge, {:ok, graph, nodes} ->
      case add_edge(edge, graph) do
        {:ok, next_graph, from, to} ->
          {:cont, {:ok, next_graph, nodes |> MapSet.put(from) |> MapSet.put(to)}}

        {:error, _} = refusal ->
          {:halt, refusal}
      end
    end)
  end

  defp add_edge({from, to}, acc) do
    {:ok, Map.update(acc, from, [to], &[to | &1]), from, to}
  end

  defp add_edge(_non_edge, _acc), do: {:error, :"0xE843"}

  # --- acyclicity (0xE843): DFS with a visiting set, input-order iteration ---

  defp check_acyclic(graph, nodes) do
    Enum.reduce_while(nodes, {:ok, MapSet.new()}, fn node, {:ok, visited} ->
      case visit(graph, node, MapSet.new(), visited) do
        {:ok, next_visited} -> {:cont, {:ok, next_visited}}
        {:error, _} = refusal -> {:halt, refusal}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = refusal -> refusal
    end
  end

  defp visit(graph, node, visiting, visited) do
    cond do
      MapSet.member?(visiting, node) ->
        {:error, :"0xE843"}

      MapSet.member?(visited, node) ->
        {:ok, visited}

      true ->
        next_visiting = MapSet.put(visiting, node)

        graph
        |> Map.get(node, [])
        |> Enum.reduce_while({:ok, visited}, fn target, {:ok, visited_acc} ->
          case visit(graph, target, next_visiting, visited_acc) do
            {:ok, next_acc} -> {:cont, {:ok, next_acc}}
            {:error, _} = refusal -> {:halt, refusal}
          end
        end)
        |> case do
          {:ok, done_visited} -> {:ok, MapSet.put(done_visited, node)}
          {:error, _} = refusal -> refusal
        end
    end
  end

  # --- depth ceiling (0xE844): longest chain in the (acyclic) graph ----------

  defp check_depth(graph, nodes, max_depth) when is_integer(max_depth) and max_depth >= 1 do
    {longest, _memo} =
      Enum.reduce(nodes, {0, %{}}, fn node, {best, memo} ->
        {depth, next_memo} = longest_from(graph, node, memo)
        {max(best, depth), next_memo}
      end)

    if longest > max_depth do
      {:error, :"0xE844"}
    else
      :ok
    end
  end

  defp check_depth(_graph, _nodes, _max_depth), do: {:error, :"0xE844"}

  defp longest_from(graph, node, memo) do
    case Map.fetch(memo, node) do
      {:ok, depth} ->
        {depth, memo}

      :error ->
        case Map.get(graph, node, []) do
          [] ->
            {0, Map.put(memo, node, 0)}

          targets ->
            {max_child, next_memo} =
              Enum.reduce(targets, {0, memo}, fn target, {best, acc_memo} ->
                {d, m} = longest_from(graph, target, acc_memo)
                {max(best, d), m}
              end)

            depth = 1 + max_child
            {depth, Map.put(next_memo, node, depth)}
        end
    end
  end
end
