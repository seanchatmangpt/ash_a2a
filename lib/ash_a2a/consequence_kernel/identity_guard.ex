# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.IdentityGuard do
  @moduledoc false

  def admit(%{
        request_id: "sha512:" <> r,
        effect_id: "sha512:" <> e,
        subject_digest: "sha512:" <> s
      })
      when byte_size(r) == 128 and byte_size(e) == 128 and byte_size(s) == 128 do
    if lower_hex?(r) and lower_hex?(e) and lower_hex?(s) do
      :ok
    else
      {:error, :prepared_record_identity_mismatch}
    end
  end

  def admit(_), do: {:error, :prepared_record_identity_mismatch}

  defp lower_hex?(bin) when is_binary(bin), do: Regex.match?(~r/\A[0-9a-f]{128}\z/, bin)
end
