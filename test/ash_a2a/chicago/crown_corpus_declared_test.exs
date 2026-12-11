# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Chicago.CrownCorpusDeclaredTest do
  @moduledoc """
  §98 mandatory corpus: every member's `falsifier_id` is declared by a real
  discoverable court (declaration is dynamic -- ids are built from court
  prefix + suffix, so a source grep cannot prove it; `falsifiers/0` can).

  Red Witness: a corpus entry naming an undeclared id is reported as a gap.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Chicago
  alias AshA2A.Chicago.Crown

  @expected_members 14

  test "the corpus registry loads all fourteen members from disk" do
    assert {:ok, members} = Crown.load_mandatory_corpus()
    assert length(members) == @expected_members
    assert members |> Enum.map(& &1["falsifier_id"]) |> Enum.uniq() |> length() == @expected_members
  end

  test "every mandatory corpus falsifier id is declared by a discovered court" do
    {:ok, members} = Crown.load_mandatory_corpus()
    declared = Chicago.courts() |> Enum.flat_map(& &1.falsifiers()) |> MapSet.new(& &1.id)

    missing =
      members |> Enum.map(& &1["falsifier_id"]) |> Enum.reject(&MapSet.member?(declared, &1))

    assert missing == []
    assert Crown.mandatory_corpus_gaps() == []
    assert Enum.all?(Crown.mandatory_corpus_coverage(), & &1["resolved"])
  end

  test "Red Witness: a corpus entry with an undeclared id is reported as a gap" do
    {:ok, members} = Crown.load_mandatory_corpus()

    planted = %{
      "id" => "planted_undeclared_member",
      "description" => "red witness: no court declares this id",
      "falsifier_id" => "SA2A-NOSUCHCOURT-999"
    }

    gaps = Crown.mandatory_corpus_gaps(Chicago.courts(), members ++ [planted])

    assert Enum.map(gaps, & &1["falsifier_id"]) == ["SA2A-NOSUCHCOURT-999"]
  end

  test "Red Witness: with no courts every member is a gap" do
    {:ok, members} = Crown.load_mandatory_corpus()
    assert length(Crown.mandatory_corpus_gaps([], members)) == @expected_members
  end
end
