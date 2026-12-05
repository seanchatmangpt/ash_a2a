# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.ZeroEdgeGuard do
  @spec admit(list()) :: :ok | {:error, {:raw_effect_edges, pos_integer()}}
  def admit([]), do: :ok
  def admit(edges), do: {:error, {:raw_effect_edges, length(edges)}}
end
