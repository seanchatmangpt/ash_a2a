# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C1W4C.KernelEffectAdmittedTest do
  use ExUnit.Case, async: true

  alias AshA2A.ConsequenceKernel.Closure.GraphEdge
  alias AshA2A.ConsequenceKernel.Closure.Predicate, as: ClosurePredicate

  test "kernel_effect_admitted" do
    assert {:ok, _} =
             ClosurePredicate.evaluate([
               %GraphEdge{
                 caller: "Elixir.AshA2A.ConsequenceKernel.Effector",
                 callee: "Elixir.Ash",
                 kind: :effect
               }
             ])
  end
end
