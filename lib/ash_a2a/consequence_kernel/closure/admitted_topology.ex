# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.AdmittedTopology do
  @kernel_prefix "Elixir.AshA2A.ConsequenceKernel"
  @spec admitted?(atom() | String.t(), atom()) :: boolean()
  def admitted?(caller, kind) when kind in [:effect, :dynamic_effect, :dispatcher] do
    String.starts_with?(to_string(caller), @kernel_prefix)
  end

  def admitted?(_caller, :observe), do: true
  def admitted?(_, _), do: false
end
