# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.GraphEdge do
  @enforce_keys [:caller, :callee, :kind]
  defstruct [:caller, :callee, :kind, :source]

  @type t :: %__MODULE__{caller: term(), callee: term(), kind: atom(), source: term()}

  @spec consequential?(t()) :: boolean()
  def consequential?(%__MODULE__{kind: k}), do: k in [:effect, :dynamic_effect, :dispatcher]
end
