# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Dispatch.EffectorToken do
  @moduledoc false
  @enforce_keys [:exact_subject, :prepared_digest]
  defstruct [:exact_subject, :prepared_digest]

  def mint(subject, "sha512:" <> hex = digest)
      when is_binary(subject) and byte_size(subject) > 0 and byte_size(hex) == 128,
      do: build_token(subject, digest, lower_hex?(hex))

  defp build_token(subject, digest, true),
    do: %__MODULE__{exact_subject: subject, prepared_digest: digest}

  defp lower_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f, do: lower_hex?(rest)
  defp lower_hex?(<<>>), do: true
  defp lower_hex?(_), do: false
end
