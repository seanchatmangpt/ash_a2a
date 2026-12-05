# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc28CeoTypedErrorTest do
  use ExUnit.Case, async: true

  alias AshA2A.Twin.CEO

  # nte 1000, offer 500: exact-half split -> challenge on first sight.
  defp half(trade), do: %{trade: trade, nte: 1000, offer: 500}

  test "first sight challenges, repeat escalates, ledger counts both" do
    ceo = CEO.new()
    {ceo, v1} = CEO.evaluate_intent(ceo, half("hvac.drain"))
    assert {:challenge, %{code: :monkey_math}} = v1
    assert ceo.challenges == %{"hvac.drain" => 1}

    {ceo, v2} = CEO.evaluate_intent(ceo, half("hvac.drain"))
    assert v2 == {:refuse, :escalate_multisig}
    assert ceo.challenges == %{"hvac.drain" => 2}
  end

  test "respelled trade escalates through the same ledger key, never raising" do
    {ceo, _} = CEO.evaluate_intent(CEO.new(), half("HVAC.Drain"))
    {ceo, v} = CEO.evaluate_intent(ceo, half("  hvac.drain "))
    assert v == {:refuse, :escalate_multisig}
    assert map_size(ceo.challenges) == 1
  end

  test "escalation counter is bounded" do
    {ceo, _} = CEO.evaluate_intent(CEO.new(), half(:t))

    ceo =
      Enum.reduce(1..1_100, ceo, fn _, acc ->
        {acc, {:refuse, :escalate_multisig}} = CEO.evaluate_intent(acc, half(:t))
        acc
      end)

    assert ceo.challenges == %{t: 1_000}
  end

  test "a trade that never challenged is admitted and leaves the ledger untouched" do
    {ceo, v} = CEO.evaluate_intent(CEO.new(), %{trade: :clean, nte: 1001, offer: 777})
    assert {:admit, %{trade: :clean}} = v
    assert ceo.challenges == %{}
  end

  test "full ledger refuses a NEW trade with a typed error and keeps existing escalation" do
    ceo = CEO.new(max_ledger: 1)
    {ceo, {:challenge, _}} = CEO.evaluate_intent(ceo, half(:a))

    {ceo, v} = CEO.evaluate_intent(ceo, half(:b))
    assert {:refuse, %{code: :ledger_full}} = v
    assert ceo.challenges == %{a: 1}

    {ceo, v} = CEO.evaluate_intent(ceo, half(:a))
    assert v == {:refuse, :escalate_multisig}
    assert ceo.challenges == %{a: 2}
  end

  test "malformed intents get typed refusals and no ledger change" do
    ceo = CEO.new()

    for {intent, reason} <- [
          {:nope, :malformed_intent},
          {%{trade: :x, nte: "a", offer: 1}, :nte_not_a_number},
          {%{trade: :x, nte: 0, offer: 1}, :nte_not_positive},
          {%{trade: :x, nte: 10, offer: -1}, :offer_negative}
        ] do
      assert {^ceo, {:refuse, %{code: :invalid_intent, reason: ^reason}}} =
               CEO.evaluate_intent(ceo, intent)
    end
  end
end
