# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.ReceiptDigest do
  @spec digest(term()) :: String.t()
  def digest(edges),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(edges, [:deterministic]))
      |> Base.encode16(case: :lower)
end
