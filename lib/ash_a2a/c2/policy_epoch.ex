# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.PolicyEpoch do
  def valid?(cert, current)
      when is_map(cert) and is_integer(cert.policy_epoch) and cert.policy_epoch >= 0 and
             is_integer(current) and current >= 0,
      do: cert.policy_epoch == current

  def valid?(_cert, _current), do: false
end
