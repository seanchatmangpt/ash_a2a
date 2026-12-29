# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Claims.Subject do
  @sha512_hex ~r/\A[0-9a-f]{128}\z/

  def bind(
        %{prepared_digest: p1, instance: %{subject_digest: s1}},
        %{prepared_digest: p2, subject_digest: s2}
      ) do
    if valid_sha512?(p1) and valid_sha512?(s1) and valid_sha512?(p2) and valid_sha512?(s2) do
      if p1 == p2 and s1 == s2 do
        :ok
      else
        {:error, :effect_claim_exact_subject_mismatch}
      end
    else
      {:error, :effect_claim_subject_invalid}
    end
  end

  def bind(_, _), do: {:error, :effect_claim_subject_invalid}

  defp valid_sha512?("sha512:" <> hex) when byte_size(hex) == 128,
    do: Regex.match?(@sha512_hex, hex)

  defp valid_sha512?(_), do: false
end
