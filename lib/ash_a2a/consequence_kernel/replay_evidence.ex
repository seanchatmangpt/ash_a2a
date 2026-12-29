# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.ReplayEvidence do
  def verify(
        %{instance: %{effect_id: e}, prepared_digest: d},
        %{effect_id: re, prepared_digest: rd}
      )
      when is_binary(e) and byte_size(e) > 0 and is_binary(d) and byte_size(d) > 0 and
             is_binary(re) and byte_size(re) > 0 and is_binary(rd) and byte_size(rd) > 0 do
    cond do
      re !== e ->
        {:error, :replay_effect_divergence}

      rd !== d ->
        {:error, :prepared_effect_digest_mismatch}

      true ->
        {:ok, :matched}
    end
  end

  def verify(_prepared, _receipt), do: {:error, :replay_evidence_invalid}
end
