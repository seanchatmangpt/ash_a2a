# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Mcp.Schema do
  @moduledoc """
  Thin adapter over `AshA2A.McpProjection`, which owns tool naming, input and
  output schemas and annotations. This module only narrows a projected tool to
  its MCP wire descriptor.
  """

  @wire_keys [:name, :title, :description, :inputSchema, :outputSchema, :annotations]

  @doc "Projected tools (full maps incl. `skill_id`, `domain`, `consequence`)."
  @spec tools(module() | [module()]) :: [map()]
  def tools(domains), do: AshA2A.McpProjection.tools(domains)

  @doc "Resolves a tool name to its projected tool map."
  @spec lookup(module() | [module()], String.t()) :: {:ok, map()} | :error
  def lookup(domains, name) when is_binary(name), do: AshA2A.McpProjection.lookup(domains, name)
  def lookup(_domains, _name), do: :error

  @doc "The MCP wire descriptor of a projected tool (string keys, nil values dropped)."
  @spec wire(map()) :: map()
  def wire(tool) do
    for key <- @wire_keys, value = Map.get(tool, key), value != nil, into: %{} do
      {Atom.to_string(key), value}
    end
  end
end
