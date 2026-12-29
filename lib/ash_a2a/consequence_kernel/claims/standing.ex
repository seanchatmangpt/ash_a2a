# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Claims.Standing do
  alias AshA2A.ConsequenceKernel.Claims.Authenticator, as: ClaimAuthenticator
  alias AshA2A.ConsequenceKernel.Claims.Receipt, as: ClaimReceipt
  alias AshA2A.ConsequenceKernel.Claims.ReplayEvidence

  @completed_states [:completed, :reconciled_completed, "completed", "reconciled_completed"]

  def derive(c, rs, replay, outcome, key) when is_map(c) and is_list(rs) and rs != [] do
    with :ok <- ClaimAuthenticator.verify(c, key),
         :ok <- ClaimReceipt.verify_chain(rs),
         :ok <- ReplayEvidence.verify(c, replay),
         :ok <- outcome_ok(outcome),
         :ok <- verify_completed_receipt(c, List.last(rs)) do
      {:ok, :evidenced}
    else
      {:error, _} = err -> err
      other when other != :ok -> {:error, :standing_not_established}
    end
  end

  def derive(_, _, _, _, _), do: {:error, :standing_not_established}

  defp outcome_ok(s) when s in [:completed, :reconciled_completed], do: :ok

  defp outcome_ok(s) when s in [:unknown_outcome, :reconciled_unknown],
    do: {:error, :standing_unknown_outcome}

  defp outcome_ok(_), do: {:error, :standing_not_established}

  defp verify_completed_receipt(c, %{
         "claim_id" => cid,
         "effect_id" => eid,
         "prepared_digest" => pd,
         "event" => event
       }) do
    if cid === c.claim_id and eid === c.effect_id and pd === c.prepared_digest and
         c.state in @completed_states and event in @completed_states do
      :ok
    else
      {:error, :standing_not_established}
    end
  end

  defp verify_completed_receipt(_, _), do: {:error, :standing_not_established}
end
