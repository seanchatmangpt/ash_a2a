# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ResourceEnvelope do
  @enforce_keys [:principal, :effect_digest, :budget, :generation]
  defstruct @enforce_keys

  def bound?(r, e, c),
    do:
      is_binary(c.principal) and byte_size(c.principal) > 0 and c.principal === r.principal and
        is_binary(c.effect_digest) and byte_size(c.effect_digest) > 0 and
        c.effect_digest === r.effect_digest and
        is_integer(r.generation) and r.generation >= 0 and
        is_integer(r.budget) and r.budget > 0 and
        r.principal === e.principal and r.effect_digest === e.digest and
        r.generation === c.generation
end
