# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.ReceiptDigest do
  @domain_tag "sa2a.closure-receipt.v1"

  @spec digest(term()) :: String.t()
  def digest(edges) do
    payload = :erlang.term_to_binary(edges, [:deterministic])

    hash =
      :crypto.hash(:sha512, [@domain_tag, <<0>>, payload])
      |> Base.encode16(case: :lower)

    "sha512:" <> hash
  end
end
