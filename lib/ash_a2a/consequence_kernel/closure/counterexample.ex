# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.Counterexample do
  @spec minimal([edge]) :: edge | nil when edge: term()
  def minimal([]), do: nil
  def minimal([edge | _]), do: edge
end
