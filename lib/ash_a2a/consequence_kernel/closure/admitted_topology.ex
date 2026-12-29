# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.AdmittedTopology do
  @kernel_prefix "Elixir.AshA2A.ConsequenceKernel"
  @spec admitted?(term(), term()) :: boolean()
  def admitted?(caller, kind)
      when (is_atom(caller) or is_binary(caller)) and
             kind in [:effect, :dynamic_effect, :dispatcher] do
    name = to_string(caller)
    name == @kernel_prefix or String.starts_with?(name, @kernel_prefix <> ".")
  end

  def admitted?(_caller, :observe), do: true
  def admitted?(_, _), do: false
end
