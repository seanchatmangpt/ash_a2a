# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.CommandBinding do
  @moduledoc "Binds a candidate to the exact command capability and candidate digest."

  alias AshA2A.Gall.Fields

  def admit(candidate, command) when is_map(candidate) and is_map(command) do
    capability = Fields.get(candidate, :capability_id)
    digest = Fields.get(candidate, :candidate_digest)
    command_capability = Fields.get(command, :capability_id)
    metadata = Fields.get(command, :metadata) || %{}

    bound =
      Fields.get(metadata, :gall_029_candidate_digest) ||
        Fields.get(metadata, :candidate_digest)

    cond do
      not Fields.non_empty_binary?(capability) or
        not Fields.non_empty_binary?(command_capability) or
        command_capability != capability ->
        {:error, {:refused_gall, :command_binding, :capability_mismatch}}

      not Fields.non_empty_binary?(digest) or
        not Fields.non_empty_binary?(bound) or
        bound != digest ->
        {:error, {:refused_gall, :command_binding, :candidate_digest_mismatch}}

      true ->
        {:ok, command}
    end
  end

  def admit(_, _), do: {:error, {:refused_gall, :command_binding, :invalid_command}}
end
