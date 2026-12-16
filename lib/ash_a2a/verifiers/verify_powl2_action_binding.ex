# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Verifiers.VerifyPowl2ActionBinding do
  @moduledoc """
  Compile-time `Spark.Dsl.Verifier` enforcing `PPLAN-SAGA-RFC-0001` (`0xE898`
  `A2A_UNBOUND_POWL2_ACTION`) and `DIV-LOUPE-04` clean-room boundary checks whenever
  a resource declares a `saga_membrane` section.
  """

  use Spark.Dsl.Verifier

  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)
    enforce? = Verifier.get_option(dsl_state, [:saga_membrane], :enforce_powl2_binding?, false)

    if enforce? do
      with :ok <- check_clean_room_membrane(dsl_state, module),
           :ok <- check_skills_bound_to_powl2(dsl_state, module) do
        :ok
      end
    else
      :ok
    end
  end

  defp check_clean_room_membrane(dsl_state, module) do
    legacy_compat? = Verifier.get_option(dsl_state, [:saga_membrane], :legacy_compat?, false)
    legacy_shim = Verifier.get_option(dsl_state, [:saga_membrane], :wire_profile, :v27_clean_room)
    ash_ai_loop? = Verifier.get_option(dsl_state, [:saga_membrane], :ash_ai_prompt_loop?, false)

    cond do
      legacy_compat? ->
        {:error,
         DslError.exception(
           module: module,
           path: [:saga_membrane, :legacy_compat?],
           message: "0xE864 DIV-LOUPE-04: :legacy_compat is excised on v27.1.1 saga_membrane resources."
         )}

      legacy_shim in [:a2a_v0_3_0, :mcp_2025_11_25] ->
        {:error,
         DslError.exception(
           module: module,
           path: [:saga_membrane, :wire_profile],
           message: "0xE898: legacy wire profile #{inspect(legacy_shim)} is forbidden on v27.1.1."
         )}

      ash_ai_loop? ->
        {:error,
         DslError.exception(
           module: module,
           path: [:saga_membrane, :ash_ai_prompt_loop?],
           message: "0xE898: unbounded ash_ai prompt/2 loops are forbidden on v27.1.1 saga_membrane."
         )}

      true ->
        :ok
    end
  end

  defp check_skills_bound_to_powl2(dsl_state, module) do
    skills = Verifier.get_entities(dsl_state, [:a2a])

    unbound =
      Enum.find(skills, fn skill ->
        expose? = Map.get(skill, :expose?, true)
        consequence = Map.get(skill, :consequence)
        powl2_step = Map.get(skill, :powl2_step)
        expose? and consequence != :observe and is_nil(powl2_step)
      end)

    case unbound do
      nil ->
        :ok

      skill ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, skill.name, :powl2_step],
           message:
             "0xE898 A2A_UNBOUND_POWL2_ACTION: exposed mutating skill #{inspect(skill.name)} must bind a verified POWL 2.0 step (`powl2_step`)."
         )}
    end
  end
end
