# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.DispatcherPolicy do
  @moduledoc """
  Classifies a dispatch kind as consequence or observation. Unknown input
  yields a typed refusal rather than a FunctionClauseError.
  """

  @spec classify(term()) ::
          :consequence | :observation | {:error, {:refused, :unknown_dispatch_kind, term()}}
  def classify(:dispatch), do: :consequence
  def classify(:dispatch_observe), do: :observation
  def classify(other), do: {:error, {:refused, :unknown_dispatch_kind, other}}
end
