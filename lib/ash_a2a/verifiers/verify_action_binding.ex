defmodule AshA2a.Verifiers.VerifyActionBinding do
  @moduledoc """
  Compile-time verifier binding each A2A v1.0 skill to an existing Ash action,
  AshPplan durable async dispatch, unique skill IDs, and CAS epoch guards (0xE201).
  """

  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias Spark.Dsl.Extension
  alias Spark.Error.DslError

  @impl true
  def verify(dsl_state) do
    module = Extension.get_persisted(dsl_state, :module)
    skills = Extension.get_entities(dsl_state, [:a2a])
    transports = Extension.get_entities(dsl_state, [:a2a, :transports])
    extensions = Extension.get_persisted(dsl_state, :extensions, [])

    with :ok <- verify_pplan_extension(module, extensions),
         :ok <- verify_transports(module, transports),
         :ok <- verify_unique_skill_ids(module, skills),
         :ok <- verify_skill_actions(module, dsl_state, skills) do
      :ok
    end
  end

  defp verify_pplan_extension(module, extensions) do
    if AshPplan.Dsl in extensions do
      :ok
    else
      {:error,
       DslError.exception(
         module: module,
         path: [:extensions],
         message: "0xE847: AshA2a resources require AshPplan.Dsl for durable async dispatch."
       )}
    end
  end

  defp verify_transports(module, []) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :transports],
       message: "0xE845: Agent card requires at least one A2A v1.0 transport binding."
     )}
  end

  defp verify_transports(module, transports) do
    Enum.reduce_while(transports, :ok, fn transport, :ok ->
      if Map.get(transport, :protocol_version) == "1.0" do
        {:cont, :ok}
      else
        {:halt,
         {:error,
          DslError.exception(
            module: module,
            path: [:a2a, :transports],
            message: "0xE845: All A2A transport bindings must pin protocol_version \"1.0\"."
          )}}
      end
    end)
  end

  defp verify_unique_skill_ids(module, skills) do
    ids = Enum.map(skills, & &1.id)

    if length(ids) == length(Enum.uniq(ids)) do
      :ok
    else
      {:error,
       DslError.exception(
         module: module,
         path: [:a2a],
         message: "0xE845: Duplicate A2A skill ID detected."
       )}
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

  defp has_required_cas_epoch?(%{arguments: arguments}) do
    Enum.any?(arguments, fn arg ->
      arg.name == :cas_epoch and arg.type == :integer and arg.allow_nil? == false
    end)
  end
end
