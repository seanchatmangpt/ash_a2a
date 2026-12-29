# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Dispatch.UnknownOutcome do
  @moduledoc false
  def retry?(:failed), do: true
  def retry?(:reconciled_not_applied), do: true
  def retry?(_), do: false
  def disposition(:unknown_outcome), do: :reconcile
  def disposition(_), do: :none
end
