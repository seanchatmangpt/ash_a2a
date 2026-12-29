# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ConfusedDeputy do
  def refuse?(requested, authenticated),
    do: not (is_binary(requested) and byte_size(requested) > 0 and requested === authenticated)
end
