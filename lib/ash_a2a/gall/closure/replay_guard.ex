# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.ReplayGuard do
  @moduledoc "Classifies exact replay without permitting a second consequence."

  @spec classify(term(), term()) ::
          {:ok, :exact_replay | :distinct} | {:error, {:refused_gall, :replay_guard, atom()}}
  def classify(previous, current) when is_map(previous) and is_map(current) do
    prev_command = AshA2A.Gall.Fields.get(previous, :command_id)
    curr_command = AshA2A.Gall.Fields.get(current, :command_id)
    prev_actuation = AshA2A.Gall.Fields.get(previous, :actuation_id)
    curr_actuation = AshA2A.Gall.Fields.get(current, :actuation_id)
    prev_key = AshA2A.Gall.Fields.get(previous, :idempotency_key)
    curr_key = AshA2A.Gall.Fields.get(current, :idempotency_key)

    cond do
      not AshA2A.Gall.Fields.non_empty_binary?(curr_key) ->
        {:error, {:refused_gall, :replay_guard, :missing_idempotency_key}}

      not present?(prev_command) or not present?(curr_command) ->
        {:error, {:refused_gall, :replay_guard, :missing_command_id}}

      not present?(prev_actuation) or not present?(curr_actuation) ->
        {:error, {:refused_gall, :replay_guard, :missing_actuation_id}}

      prev_key == curr_key and prev_actuation == curr_actuation and prev_command != curr_command ->
        {:error, {:refused_gall, :replay_guard, :actuation_identity_conflict}}

      prev_key == curr_key and prev_actuation == curr_actuation ->
        {:ok, :exact_replay}

      prev_command == curr_command and prev_key != curr_key ->
        {:error, {:refused_gall, :replay_guard, :command_rebound_to_new_effect}}

      prev_actuation == curr_actuation and prev_key != curr_key ->
        {:error, {:refused_gall, :replay_guard, :actuation_identity_conflict}}

      (prev_command == curr_command or prev_key == curr_key) and prev_actuation != curr_actuation ->
        {:error, {:refused_gall, :replay_guard, :actuation_identity_conflict}}

      true ->
        {:ok, :distinct}
    end
  end

  def classify(_, _), do: {:error, {:refused_gall, :replay_guard, :invalid_receipt}}

  defp present?(value), do: AshA2A.Gall.Fields.non_empty_binary?(value)
end
