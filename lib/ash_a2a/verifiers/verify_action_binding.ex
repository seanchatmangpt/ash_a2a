defmodule AshA2a.Verifiers.VerifyActionBinding do
  @moduledoc """
  Compile-time verifier binding each A2A v1.0 skill to an existing Ash action,
  AshPplan durable async dispatch, unique skill IDs, and CAS epoch guards (0xE201).
  """

  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias Spark.Dsl.Extension
  alias Spark.Error.DslError

  @pplan_extensions [AshPPlan.Dsl.PPlan, AshPPlan.Workflow.Dsl, AshPplan.Dsl]

  @impl true
  def verify(dsl_state) do
    if foundry_enabled?(dsl_state) do
      module = Extension.get_persisted(dsl_state, :module)

      if Extension.get_persisted(dsl_state, :ash_a2a_subject_kind) == :domain do
        {:error,
         DslError.exception(
           module: module,
           path: [:agent_card, :enforce_aaif_foundry?],
           message: "0xE847: enforce_aaif_foundry? requires an Ash.Resource subject."
         )}
      else
        skills = Extension.get_entities(dsl_state, [:a2a])
        extensions = Extension.get_persisted(dsl_state, :extensions, [])

        with :ok <- verify_pplan_extension(module, extensions),
             :ok <- verify_transports(module, dsl_state),
             :ok <- verify_unique_skill_ids(module, skills),
             :ok <- verify_skill_actions(module, dsl_state, skills) do
          :ok
        end
      end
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

  defp verify_pplan_extension(module, extensions) do
    if Enum.any?(@pplan_extensions, &(&1 in extensions)) do
      :ok
    else
      {:error,
       DslError.exception(
         module: module,
         path: [:extensions],
         message:
           "0xE847: AshA2a resources require AshPPlan.Dsl.PPlan or AshPPlan.Workflow.Dsl for durable async dispatch."
       )}
    end
  end

  defp verify_transports(module, dsl_state) do
    synthetic_transports = Extension.get_entities(dsl_state, [:a2a, :transports])
    entity_transports = Extension.get_entities(dsl_state, [:transports])
    section_version = Extension.get_opt(dsl_state, [:transports], :protocol_version, nil)

    transports =
      synthetic_transports ++
        entity_transports ++
        if(is_nil(section_version), do: [], else: [%{protocol_version: section_version}])

    case transports do
      [] ->
        {:error,
         DslError.exception(
           module: module,
           path: [:transports],
           message: "0xE845: Agent card requires at least one A2A v1.0 transport binding."
         )}

      list ->
        Enum.reduce_while(list, :ok, fn transport, :ok ->
          if is_map(transport) and Map.get(transport, :protocol_version) == "1.0" do
            {:cont, :ok}
          else
            {:halt,
             {:error,
              DslError.exception(
                module: module,
                path: [:transports],
                message:
                  "0xE845: All A2A transport bindings must pin protocol_version \"1.0\"."
              )}}
          end
        end)
    end
  end

  defp verify_unique_skill_ids(module, skills) do
    ids =
      Enum.map(skills, fn
        skill when is_map(skill) -> Map.get(skill, :id)
        _ -> nil
      end)

    cond do
      Enum.any?(ids, &(not is_binary(&1) or String.trim(&1) == "")) ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a],
           message: "0xE845: Every A2A skill requires a non-empty binary skill ID."
         )}

      length(ids) != length(Enum.uniq(ids)) ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a],
           message: "0xE845: Duplicate A2A skill ID detected."
         )}

      true ->
        :ok
    end
  end

  defp verify_skill_actions(module, dsl_state, skills) do
    Enum.reduce_while(skills, :ok, fn skill, :ok ->
      case verify_single_action(module, dsl_state, skill) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp verify_single_action(module, dsl_state, %{
         name: name,
         action: action_name,
         dispatch: dispatch,
         graph_out: graph_out
       }) do
    action = Info.action(dsl_state, action_name)

    cond do
      is_nil(action) ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :action],
           message: "0xE847: Action #{inspect(action_name)} does not exist on #{inspect(module)}."
         )}

      dispatch != :pplan_async ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :dispatch],
           message: "0xE847: Skill #{inspect(name)} requires :pplan_async dispatch."
         )}

      graph_out == :g_charter and not has_required_cas_epoch?(action) ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :action],
           message: "0xE201: Charter sealing action #{inspect(action_name)} requires non-nil integer :cas_epoch."
         )}

      true ->
        :ok
    end
  end

  defp verify_single_action(module, _dsl_state, _invalid) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :skill],
       message: "0xE847: Malformed skill entity missing required action/dispatch/graph_out fields."
     )}
  end

  defp has_required_cas_epoch?(%{arguments: arguments}) when is_list(arguments) do
    Enum.any?(arguments, fn
      %{name: :cas_epoch, type: type, allow_nil?: false}
      when type in [:integer, Ash.Type.Integer] ->
        true

      _ ->
        false
    end)
  end

  defp has_required_cas_epoch?(_invalid), do: false
end
