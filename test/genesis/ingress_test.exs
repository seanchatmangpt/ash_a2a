# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

# Genesis ingress court: every Genesis refusal class must be provable through
# the ONE ingress surface (`AshA2A.Genesis.Ingress`), never only through the
# owning modules. Mutant-kill structure: each refusal assertion pins the EXACT
# typed tuple, so a check deleted from the ingress (or an ingress that
# re-implements instead of delegating) fails the court.
#
# Chicago-style: real modules under test, no mocks, no sleeps, pure state
# assertions.

defmodule AshA2A.Genesis.IngressTest do
  use ExUnit.Case, async: true

  alias AshA2A.Genesis.HeuristicQuarantine
  alias AshA2A.Genesis.Ingress
  alias AshA2A.Genesis.McpAffordance

  @sha512_hex String.duplicate("ab", 64)
  @sha512_hex_alt String.duplicate("cd", 64)
  @pinned %{"td" => "pinned-form"}

  describe "check_mcp_pin/1 (0xE840 through the ingress)" do
    test "clean pin admits :ok" do
      assert :ok = Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: @sha512_hex})
    end

    test "pin drift returns the exact tuple {:error, :\"0xE840\"} through the ingress" do
      # Mutant kill: pin the exact refusal atom -- an ingress that returns
      # anything else (or nothing) fails this assertion.
      assert {:error, :"0xE840"} =
               Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: @sha512_hex_alt})
    end

    test "ill-formed pins are refused with the same typed code" do
      assert {:error, :"0xE840"} = Ingress.check_mcp_pin(%{d_disc: nil, d_exec: @sha512_hex})

      assert {:error, :"0xE840"} =
               Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: "deadbeef"})

      assert {:error, :"0xE840"} = Ingress.check_mcp_pin("not a map")
      assert {:error, :"0xE840"} = Ingress.check_mcp_pin(%{})
    end

    test "pin immutability is digests-equal, not merely shape-equal" do
      # Anti-vacuity for an always-refuse mutant: the clean leg must stay :ok
      # while a single-octet drift flips to refusal.
      drifted = String.slice(@sha512_hex, 0..-2//1) <> "ac"

      assert :ok = Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: @sha512_hex})
      assert {:error, :"0xE840"} = Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: drifted})
    end
  end

  describe "check_affordance/2 (0xE847 through the ingress)" do
    test "clean input: presented == pinned admits :ok (any task state)" do
      for state <- [:working, :completed, :failed] do
        assert :ok = Ingress.check_affordance(@pinned, %{presented: @pinned, task_state: state})
      end
    end

    test "affordance divergence on a non-terminal task returns exactly {:error, :\"0xE847\"}" do
      mutated = Map.put(@pinned, "td", "mutated-form")

      assert {:error, :"0xE847"} =
               Ingress.check_affordance(@pinned, %{presented: mutated, task_state: :working})
    end

    test "post-terminal mutation is refused with the same typed code" do
      mutated = Map.put(@pinned, "td", "post-terminal-mutation")

      for state <- McpAffordance.terminal_states() do
        assert {:error, :"0xE847"} =
                 Ingress.check_affordance(@pinned, %{presented: mutated, task_state: state})
      end
    end

    test "malformed input is refused, not admitted" do
      assert {:error, :"0xE847"} = Ingress.check_affordance(@pinned, "not a map")
      assert {:error, :"0xE847"} = Ingress.check_affordance(@pinned, %{presented: @pinned})
      assert {:error, :"0xE847"} = Ingress.check_affordance(@pinned, %{})
    end
  end

  describe "check_delegation/2 (0xE843/0xE844 through the ingress)" do
    test "clean DAG admits :ok" do
      assert :ok = Ingress.check_delegation([{"a", "b"}, {"b", "c"}, {"a", "c"}])
    end

    test "delegation cycle returns the exact tuple {:error, :\"0xE843\"}" do
      assert {:error, :"0xE843"} = Ingress.check_delegation([{"a", "b"}, {"b", "a"}])
      assert {:error, :"0xE843"} = Ingress.check_delegation([{"a", "a"}])
    end

    test "depth over the default ceiling returns the exact tuple {:error, :\"0xE844\"}" do
      # 9 edges a1 -> a2 -> ... -> a10: longest chain 9 > default ceiling 8.
      edges = for i <- 1..9, do: {"a#{i}", "a#{i + 1}"}
      assert {:error, :"0xE844"} = Ingress.check_delegation(edges)

      # The same chain within the ceiling admits (anti-vacuity: the depth law
      # must be value-equal, not merely shape-equal).
      within = for i <- 1..8, do: {"b#{i}", "b#{i + 1}"}
      assert :ok = Ingress.check_delegation(within)
    end

    test "opts pass through: an explicit :max_depth is honored" do
      edges = [{"a", "b"}, {"b", "c"}]

      assert :ok = Ingress.check_delegation(edges, max_depth: 2)
      assert {:error, :"0xE844"} = Ingress.check_delegation(edges, max_depth: 1)
    end
  end

  describe "quarantine/1 + record/2 + held/1 (0xE801 through the ingress)" do
    test "certified output admits through the ingress" do
      proof = String.duplicate("ab", 64)

      assert {:admit, %{earl_outcome: :passed, proof_digest: ^proof}} =
               Ingress.quarantine(%{earl_outcome: :passed, proof_digest: proof})
    end

    test "uncertified outputs return the exact tuple {:error, :\"0xE801\"}" do
      assert {:error, :"0xE801"} = Ingress.quarantine(%{earl_outcome: :untested})
      assert {:error, :"0xE801"} = Ingress.quarantine(%{earl_outcome: :failed})
      assert {:error, :"0xE801"} = Ingress.quarantine(%{earl_outcome: :passed})
      assert {:error, :"0xE801"} = Ingress.quarantine("not a map")
    end

    test "malformed proof digest carries the offending value" do
      assert {:error, {:"0xE801", {:malformed_proof_digest, "ZZ"}}} =
               Ingress.quarantine(%{earl_outcome: :passed, proof_digest: "ZZ"})
    end

    test "record holds exactly the refused outputs; admitted outputs are never held" do
      proof = String.duplicate("ab", 64)
      certified = %{earl_outcome: :passed, proof_digest: proof}
      uncertified = %{earl_outcome: :untested}

      registry =
        Ingress.record(Ingress.record(HeuristicQuarantine.empty(), uncertified), certified)

      assert MapSet.member?(registry, uncertified)
      assert Ingress.held(registry) == [uncertified]
    end

    test "record is a set, never a multiset (hold twice = a single entry)" do
      uncertified = %{earl_outcome: :untested}

      registry =
        HeuristicQuarantine.empty()
        |> Ingress.record(uncertified)
        |> Ingress.record(uncertified)

      assert Ingress.held(registry) == [uncertified]
    end

    test "a promoted output leaves quarantine (nothing vanishes without a trace)" do
      proof = String.duplicate("ab", 64)
      uncertified = %{earl_outcome: :untested}

      registry =
        HeuristicQuarantine.empty()
        |> Ingress.record(uncertified)
        |> promote_with(proof)

      assert Ingress.held(registry) == []
    end
  end

  defp promote_with(registry, proof) do
    {:ok, promoted} =
      HeuristicQuarantine.promote(registry, %{earl_outcome: :passed, proof_digest: proof})

    promoted
  end
end
