# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Index do
  @moduledoc """
  Facade over the derived capability index (`AshA2A.CapabilityIndex`,
  `AshA2A.Info.capability_index/1`): list a domain's skills or fetch one by
  capability id or name.
  """

  @doc "The skills of `domain` (empty when the domain has no compiled index)."
  @spec skills(module()) :: [AshA2A.CapabilityIndex.skill()]
  def skills(domain), do: AshA2A.Info.capability_index(domain) || []

  @doc "Fetches one skill by capability id or name."
  @spec fetch_skill(module(), atom() | String.t()) ::
          {:ok, AshA2A.CapabilityIndex.skill()}
          | {:error, :skill_not_found | {:ambiguous_skill, atom() | String.t()}}
  def fetch_skill(domain, name_or_id), do: AshA2A.Info.skill(domain, name_or_id)
end
