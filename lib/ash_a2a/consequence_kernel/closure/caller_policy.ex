# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.CallerPolicy do
  @kernel_prefix "Elixir.AshA2A.ConsequenceKernel"

  @spec kernel?(term()) :: boolean()
  def kernel?(caller) when is_atom(caller) or is_binary(caller) do
    name = to_string(caller)
    name == @kernel_prefix or String.starts_with?(name, @kernel_prefix <> ".")
  end

  def kernel?(_), do: false
end
