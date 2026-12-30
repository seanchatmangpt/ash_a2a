defmodule AshA2a.Verifiers.VerifyBuildCeiling do
  @moduledoc """
  Compile-time verifier enforcing build_ceiling = 1 on sealing and projection waves,
  wildcard-free ODRL 2.2 scopes, and manual push acknowledgement on Wave 5.
  """

  use Spark.Dsl.Verifier

  alias Spark.Dsl.Extension
  alias Spark.Error.DslError

  @serialized_waves [2, 3, 4, 5]
  @readonly_waves [0, 1]

  @impl true
  def verify(dsl_state) do
    if foundry_enabled?(dsl_state) do
      module = Extension.get_persisted(dsl_state, :module)
      skills = Extension.get_entities(dsl_state, [:a2a])

      Enum.reduce_while(skills, :ok, fn skill, :ok ->
        case verify_skill_ceiling(module, skill) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    else
      :ok
    end
  end

  defp foundry_enabled?(dsl_state) do
    if is_map(dsl_state) and Map.has_key?(dsl_state, [:a2a, :agent_card]) do
      Extension.get_opt(dsl_state, [:a2a, :agent_card], :enforce_aaif_foundry?, true) == true
    else
      Extension.get_opt(dsl_state, [:agent_card], :enforce_aaif_foundry?, false) == true
    end
  end

  defp verify_skill_ceiling(module, skill) do
    with :ok <- check_ceiling(module, skill),
         :ok <- check_scope(module, skill),
         :ok <- check_trunk_push_ack(module, skill) do
      :ok
    end
  end

  defp check_ceiling(module, %{name: name, wave: wave, build_ceiling: ceiling}) do
    cond do
      wave in @serialized_waves and ceiling != 1 ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :build_ceiling],
           message: "0xE54B: Wave #{wave} requires build_ceiling = 1."
         )}

      wave in @readonly_waves and ceiling not in [:parallel_readonly, 1] ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :build_ceiling],
           message: "0xE54B: Wave #{wave} allows only :parallel_readonly or build_ceiling = 1."
         )}

      wave not in (@readonly_waves ++ @serialized_waves) ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :wave],
           message: "0xE550: Skill wave must fall inside 0..5."
         )}

      true ->
        :ok
    end
  end

  defp check_ceiling(module, _invalid) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :skill],
       message: "0xE54B: Malformed skill entity missing required wave/build_ceiling fields."
     )}
  end

  defp check_scope(module, %{name: name, odrl_scope: scope}) when is_binary(scope) do
    downcased = String.downcase(scope)

    cond do
      String.trim(scope) == "" ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :odrl_scope],
           message: "0xE846: Every skill requires an explicit ODRL 2.2 scope."
         )}

      String.contains?(downcased, ["*", "%2a", "＊"]) ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :odrl_scope],
           message: "0xE846: Wildcard ODRL scopes are forbidden."
         )}

      true ->
        :ok
    end
  end

  defp check_scope(module, %{name: name}) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :skill, name, :odrl_scope],
       message: "0xE846: Every skill requires an explicit ODRL 2.2 scope."
     )}
  end

  defp check_trunk_push_ack(_module, %{name: _name, wave: 5, require_manual_push_ack: true}) do
    :ok
  end

  defp check_trunk_push_ack(module, %{name: name, wave: 5}) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :skill, name, :require_manual_push_ack],
       message: "AUTONOMOUS_PUSH_FORBIDDEN: Wave 5 requires require_manual_push_ack: true."
     )}
  end

  defp check_trunk_push_ack(_module, _skill), do: :ok
end
