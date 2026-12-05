# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.Status do
  @spec from_edges(list()) :: :closed | :open
  def from_edges([]), do: :closed
  def from_edges(_), do: :open
end
