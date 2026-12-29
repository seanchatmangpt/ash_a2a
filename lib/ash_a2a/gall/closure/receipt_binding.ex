# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.ReceiptBinding do
  @moduledoc "Verifies that a canonical AshA2A receipt remains bound to the exact command and GALL candidate."

  alias AshA2A.Gall.Fields
  alias AshA2A.Receipt
  alias AshA2A.Receipt.Binding

  def admit(receipt, command, candidate)
      when is_map(receipt) and is_map(command) and is_map(candidate) do
    case verify_receipt_binding(receipt) do
      :ok ->
        admit_fields(receipt, command, candidate)

      {:error, _reason} = error ->
        error
    end
  end

  def admit(_, _, _), do: {:error, {:refused_gall, :receipt_binding, :invalid_receipt}}

  defp admit_fields(receipt, command, candidate) do
    command_id = Fields.get(command, :command_id)
    capability = Fields.get(command, :capability_id)
    fingerprint = Fields.get(command, :fingerprint)
    candidate_digest = Fields.get(candidate, :candidate_digest)
    metadata = Fields.get(receipt, :metadata) || %{}
    effect = Fields.get(receipt, :intended_effect) || %{}

    receipt_candidate_digest =
      Fields.get(metadata, :candidate_digest) ||
        Fields.get(effect, :gall_029_candidate_digest)

    cond do
      not bound_match?(Fields.get(receipt, :command_id), command_id) ->
        {:error, {:refused_gall, :receipt_binding, :command_mismatch}}

      not bound_match?(Fields.get(receipt, :capability_id), capability) ->
        {:error, {:refused_gall, :receipt_binding, :capability_mismatch}}

      not bound_match?(Fields.get(receipt, :fingerprint), fingerprint) ->
        {:error, {:refused_gall, :receipt_binding, :fingerprint_mismatch}}

      not bound_match?(receipt_candidate_digest, candidate_digest) ->
        {:error, {:refused_gall, :receipt_binding, :candidate_mismatch}}

      true ->
        {:ok, receipt}
    end
  end

  defp verify_receipt_binding(%Receipt{} = receipt) do
    case Binding.check(receipt) do
      {:ok, _report} ->
        :ok

      {:error, reason} ->
        {:error, {:refused_gall, :receipt_binding, {:binding_invalid, reason}}}

      other ->
        {:error, {:refused_gall, :receipt_binding, {:binding_invalid, other}}}
    end
  end

  defp verify_receipt_binding(_receipt),
    do: {:error, {:refused_gall, :receipt_binding, :invalid_receipt}}

  defp bound_match?(left, right) do
    Fields.non_empty_binary?(left) and Fields.non_empty_binary?(right) and left == right
  end
end
