# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Claims.Fence do
  @moduledoc """
  Fail-closed claim fence requiring distinct non-blank claims and canonical
  `sha512:` (128 lowercase hex) prepared digests.
  """

  alias AshA2A.ConsequenceKernel.Runtime.PreparedDigest

  @doc """
  Admits a claim fence map when `request_claim` and `effect_claim` are distinct
  non-empty, non-whitespace-only binaries and `prepared_digest` and
  `claimed_prepared_digest` are matching canonical `sha512:` digests.
  """
  @spec admit(term()) :: :ok | {:error, :prepared_digest_mismatch | :claim_fence_refused}
  def admit(%{
        request_claim: r,
        effect_claim: e,
        prepared_digest: p,
        claimed_prepared_digest: cp
      }) do
    if non_blank_binary?(r) and non_blank_binary?(e) and r !== e and
         PreparedDigest.valid?(p) and PreparedDigest.valid?(cp) do
      if p === cp, do: :ok, else: {:error, :prepared_digest_mismatch}
    else
      {:error, :claim_fence_refused}
    end
  end

  def admit(_), do: {:error, :claim_fence_refused}

  defp non_blank_binary?(value) when is_binary(value), do: String.trim(value) != ""
  defp non_blank_binary?(_), do: false
end
