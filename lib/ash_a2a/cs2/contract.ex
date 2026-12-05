# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.CS2.Contract do
  @moduledoc """
  Stable adapter around the generated RFC-CS2-001 fleet projection.
  This module owns runtime shape; generated semantic values stay in GeneratedConsumer.
  """
  alias AshA2A.CS2.GeneratedConsumer

  @doc "Fleet subject identifier."
  @spec subject() :: String.t()
  def subject, do: GeneratedConsumer.subject()

  @doc "Authority ceiling of the projection."
  @spec authority_ceiling() :: :construct
  def authority_ceiling, do: GeneratedConsumer.authority_ceiling()

  @doc "Declared consumer identifiers."
  @spec consumers() :: [String.t()]
  def consumers, do: GeneratedConsumer.consumers()

  @doc "Wraps evidence in a CS2 evidence packet carrying provenance."
  @spec evidence_packet(term(), map()) :: map()
  def evidence_packet(evidence, provenance \\ %{}) do
    GeneratedConsumer.packet(evidence)
    |> Map.put(:provenance, provenance)
    |> Map.put(:kind, :cs2_evidence_packet)
  end

  @doc "Evidence packet re-kinded as a triage packet with a novelty reading."
  @spec triage_packet(term(), term(), map()) :: map()
  def triage_packet(evidence, novelty, provenance \\ %{}) do
    evidence_packet(evidence, provenance)
    |> Map.put(:novelty, novelty)
    |> Map.put(:kind, :cs2_triage_packet)
  end
end
