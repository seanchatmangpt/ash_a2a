# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2AW253MemoryStoreBoundsTest do
  use ExUnit.Case, async: true

  alias AshA2A.ConsequenceKernel.Claims.EffectClaim
  alias AshA2A.ConsequenceKernel.EffectClaimStore.Memory, as: ClaimMem
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Memory, as: PrepMem

  defp claim(i, issued_at \\ System.system_time(:millisecond)) do
    %EffectClaim{
      claim_id: "c#{i}",
      request_id: "r#{i}",
      effect_id: "e#{i}",
      prepared_digest: "p#{i}",
      subject_digest: "s#{i}",
      owner: "o",
      state: :claimed,
      issued_at_ms: issued_at,
      mac: "m"
    }
  end

  test "effect claim store refuses at cap and keeps earlier claims" do
    {:ok, pid} = ClaimMem.start_link(max_entries: 3)
    for i <- 1..3, do: assert(:ok == ClaimMem.put(pid, claim(i)))

    assert {:error, :effect_claim_store_full} == ClaimMem.put(pid, claim(4))

    for i <- 1..3 do
      expected_id = "c#{i}"
      assert {:ok, %{claim_id: ^expected_id}} = ClaimMem.fetch(pid, expected_id)
    end

    assert :not_found == ClaimMem.fetch(pid, "c4")
    # duplicates at cap keep their existing typed error
    assert {:error, :effect_claim_duplicate} == ClaimMem.put(pid, claim(1))
  end

  test "effect claim store prunes only TTL-expired claims, then admits" do
    {:ok, pid} = ClaimMem.start_link(max_entries: 2, ttl_ms: 60_000)
    old = System.system_time(:millisecond) - 120_000
    assert :ok == ClaimMem.put(pid, claim(1, old))
    assert :ok == ClaimMem.put(pid, claim(2))
    assert :ok == ClaimMem.put(pid, claim(3))
    assert :not_found == ClaimMem.fetch(pid, "c1")
    assert {:ok, _} = ClaimMem.fetch(pid, "c2")
    assert {:error, :effect_claim_store_full} == ClaimMem.put(pid, claim(4))
  end

  test "prepared effect store refuses at cap and keeps earlier records" do
    {:ok, pid} = PrepMem.start_link(max_entries: 2)
    for i <- 1..2, do: assert(:ok == PrepMem.put(pid, %{digest: "d#{i}", state: :prepared}))

    assert {:error, :prepared_store_full} == PrepMem.put(pid, %{digest: "d3", state: :prepared})

    for i <- 1..2 do
      expected_digest = "d#{i}"
      assert {:ok, %{digest: ^expected_digest}} = PrepMem.fetch(pid, expected_digest)
    end

    assert :not_found == PrepMem.fetch(pid, "d3")

    assert :ok == PrepMem.claim_request(pid, "q1", :a)
    assert :ok == PrepMem.claim_request(pid, "q2", :a)
    assert {:error, :prepared_store_full} == PrepMem.claim_request(pid, "q3", :a)
    assert :ok == PrepMem.claim_request(pid, "q1", :a)
  end
end
