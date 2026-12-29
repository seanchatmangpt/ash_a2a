# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Runtime.OutcomeStage do
  alias AshA2A.ConsequenceKernel.Runtime.{PreparedDigest, StoreHandle}

  def persist(store, prepared, result) do
    with {:ok, digest} <- PreparedDigest.fetch(prepared),
         do: persist_digest(store, digest, result)
  end

  defp persist_digest(store, digest, {:ok, value}) do
    with :ok <- StoreHandle.call(store, :transition, [digest, :applying, :completed]),
         do: {:ok, value}
  end

  defp persist_digest(store, digest, {:unknown, reason}),
    do: transition_unknown_outcome(store, digest, reason, reason)

  defp persist_digest(store, digest, {:error, reason}),
    do: transition_unknown_outcome(store, digest, reason, {:effector_error_after_apply_boundary, reason})

  defp persist_digest(store, digest, other),
    do: transition_unknown_outcome(store, digest, other, {:invalid_effector_result, other})

  defp transition_unknown_outcome(store, digest, reason, ok_reason) do
    case StoreHandle.call(store, :transition, [digest, :applying, :unknown_outcome]) do
      :ok -> {:unknown, ok_reason}
      transition_err -> {:unknown, {:outcome_transition_failed, transition_err, reason}}
    end
  end
end
