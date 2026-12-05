# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ClosureMemo11Test do
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.ClosureCourt

  test "16 concurrent cold callers compute exactly once" do
    counter = :counters.new(1, [])
    identity = :erlang.md5("closure11-identity-#{System.unique_integer([:positive])}")

    compute = fn ->
      :counters.add(counter, 1, 1)
      %{verdict: "closed"}
    end

    results =
      1..16
      |> Enum.map(fn _ -> Task.async(fn -> ClosureCourt.memoized(identity, compute) end) end)
      |> Task.await_many(10_000)

    assert Enum.all?(results, &(&1 == %{verdict: "closed"}))
    assert :counters.get(counter, 1) == 1
  end
end
