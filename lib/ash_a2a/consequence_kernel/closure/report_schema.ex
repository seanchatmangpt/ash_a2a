# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.ReportSchema do
  @spec valid?(term()) :: boolean()
  def valid?(%{edges: edges}) when is_list(edges),
    do: Enum.all?(edges, &match?(%{caller: _, callee: _, kind: _}, &1))
  def valid?(_), do: false
end
