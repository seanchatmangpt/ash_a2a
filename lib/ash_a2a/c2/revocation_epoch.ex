# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.RevocationEpoch do
  def valid?(cert, current)
      when is_map(cert) and is_integer(cert.revocation_epoch) and cert.revocation_epoch >= 0 and
             is_integer(current) and current >= 0,
      do: cert.revocation_epoch == current

  def valid?(_cert, _current), do: false
end
