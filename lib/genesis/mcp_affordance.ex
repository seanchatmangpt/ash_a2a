# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.McpAffordance do
  @moduledoc """
  Genesis Slot 5 (MCP) affordance/task-state divergence guard
  (`0xE847`, RW-MCP-05).

  Two conjunctive laws over one pinned affordance (`td:` form):

  1. **Divergence** — the presented affordance form must equal the pinned
     form. Any mutation of the `td:` shape between pin and presentation is a
     typed refusal, `{:error, :"0xE847"}`.
  2. **Post-terminal immutability** — a task in a terminal A2A state
     (`:completed`, `:failed`, `:canceled`, `:rejected`; vocabulary per
     `AshA2A.TaskLifecycle.states/0`) must never observe a mutated
     affordance: the presented form equals the pinned form or the mutation
     is refused with the same typed code.

  Purity contract: `validate/1` is a pure function of its argument; no
  process state, no clock, no I/O.
  """

  @moduledoc since: "26.12.13"

  @typedoc "Genesis typed refusal: affordance divergence / post-terminal mutation (RW-MCP-05)."
  @type affordance_refusal :: {:error, :"0xE847"}

  @typedoc """
  An affordance check input: `pinned` is the pinned `td:` form, `presented`
  is the form presented at use time, `task_state` is the owning task's A2A
  lifecycle state.
  """
  @type check :: %{
          required(:pinned) => term(),
          required(:presented) => term(),
          required(:task_state) => atom()
        }

  @terminal [:completed, :failed, :canceled, :rejected]

  @doc """
  Validates affordance/task-state conjunctive law: presented form equals the
  pinned form; a mutation on a terminal task is a post-terminal mutation
  refusal; a mutation on a non-terminal task is an affordance divergence
  refusal. Both refuse with the exact tuple `{:error, :"0xE847"}`.

      iex> form = %{"td" => "form"}
      iex> AshA2A.Genesis.McpAffordance.validate(%{pinned: form, presented: form, task_state: :working})
      :ok

  Returns `:ok` or `{:error, :"0xE847"}`.
  """
  @doc since: "26.12.13"
  @spec validate(term()) :: :ok | affordance_refusal()
  def validate(%{pinned: pinned, presented: presented, task_state: task_state})
      when is_atom(task_state) do
    cond do
      task_state not in AshA2A.TaskLifecycle.states() -> {:error, :"0xE847"}
      presented == pinned -> :ok
      task_state in @terminal -> {:error, :"0xE847"}
      true -> {:error, :"0xE847"}
    end
  end

  def validate(%{pinned_affordances: allowed_by_action, action: action, task_state: task_state})
      when is_map(allowed_by_action) and is_atom(task_state) do
    cond do
      task_state in @terminal ->
        {:error, :"0xE847"}

      match?({:ok, states} when is_list(states), Map.fetch(allowed_by_action, action)) ->
        if task_state in Map.fetch!(allowed_by_action, action),
          do: :ok,
          else: {:error, :"0xE847"}

      true ->
        {:error, :"0xE847"}
    end
  end

  def validate(_check), do: {:error, :"0xE847"}

  @doc """
  The terminal A2A task states over which the post-terminal mutation law
  holds (mirrors `AshA2A.TaskLifecycle` terminal vocabulary).
  """
  @spec terminal_states() :: [atom()]
  def terminal_states, do: @terminal
end
