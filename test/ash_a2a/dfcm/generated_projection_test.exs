# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.DfCM.GeneratedProjectionTest do
  use ExUnit.Case, async: true

  alias AshA2A.DfCM.Donors

  @modules [
    Donors.GraphLaw,
    Donors.Affidavit,
    Donors.AshR2RML,
    Donors.GgenCreate,
    Donors.Ferroplan,
    Donors.GymAct,
    Donors.GgenIgniter,
    Donors.GgenEcosystem,
    Donors.Wasm4pm,
    Donors.Bcinr,
    Donors.Castle,
    Donors.Xaas,
    Donors.GgenMarketplace,
    Donors.ChatmanEcosystem
  ]

  test "all generated donor modules resolve through the shared DfCM membrane" do
    assert length(@modules) == 14

    for module <- @modules do
      id = module.donor_id()
      contract = module.contract()
      assert contract["id"] == id
      assert contract["authority"] == "NONE"
      assert contract["consequence"] == "EVIDENCE_ONLY"

      assert {:ok, projection} = module.project(%{"module" => inspect(module)})
      assert projection["donor"] == id
      assert {:ok, ^projection} = module.admit_projection(projection)
    end
  end
end
