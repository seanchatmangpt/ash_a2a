# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.CS2.FleetAdapter do
  @moduledoc """
  Adapter from the canonical CS2 fleet envelope to downstream workflow packets.
  """

  alias AshA2A.CS2.ConsumerContract

  @doc "Wraps a payload and triages it into a downstream evidence packet."
  @spec evidence_packet(term(), map()) :: map()
  def evidence_packet(payload, provenance) do
    payload
    |> ConsumerContract.wrap(provenance)
    |> ConsumerContract.triage()
  end

  @doc "Envelope for the xaas engineer workflow destination."
  @spec xaas_packet(term(), map()) :: map()
  def xaas_packet(payload, provenance) do
    packet = evidence_packet(payload, provenance)

    %{
      contract: "cs2-fleet-contract/26.9.26",
      destination: "xaas.engineer_workflow",
      subject: ConsumerContract.subject(),
      packet: packet
    }
  end
end
