# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.KernelFilter do
  @spec outside([%{required(:caller) => term(), optional(atom()) => term()}]) :: [map()]
  def outside(edges),
    do:
      Enum.reject(
        edges,
        &String.starts_with?(to_string(&1.caller), "Elixir.AshA2A.ConsequenceKernel")
      )
end
