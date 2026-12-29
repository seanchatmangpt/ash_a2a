# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.Principal do
  def preserved?(effect, cert, caller),
    do:
      is_binary(caller) and byte_size(caller) > 0 and
        effect.principal === caller and cert.principal === caller
end
