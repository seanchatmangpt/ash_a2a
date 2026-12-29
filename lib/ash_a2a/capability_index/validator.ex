# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.CapabilityIndex.Validator do
  @moduledoc """
  Fail-closed validation for residual A2A skill overrides.

  Overrides may describe or suppress an existing capability, but they may not
  create one. Every `{resource, action}` pair must therefore name a real,
  public Ash action. Private actions remain internal even if explicitly named
  in the A2A DSL.
  """

  @type skill :: AshA2A.Skill.t() | map()
  @type refusal :: %{code: atom(), detail: String.t()}

  @mutating_action_types [:create, :update, :destroy]

  @spec validate([skill()]) :: :ok | {:error, [refusal()]}
  def validate(skills) when is_list(skills) do
    {map_skills, invalid_entries} = split_skill_entries(skills)

    refusals =
      invalid_entries ++
        validate_unique_names(map_skills) ++
        validate_unique_actions(map_skills) ++
        validate_actions(map_skills)

    if refusals == [], do: :ok, else: {:error, refusals}
  end

  def validate(other) do
    {:error,
     [
       %{
         code: :REFUSED_INVALID_SKILLS_LIST,
         detail: "expected a list of skill overrides, got #{inspect(other)}"
       }
     ]}
  end

  defp split_skill_entries(skills) do
    Enum.reduce(skills, {[], []}, fn
      skill, {valid, invalid} when is_map(skill) ->
        {[skill | valid], invalid}

      other, {valid, invalid} ->
        refusal = %{
          code: :REFUSED_INVALID_SKILL_ENTRY,
          detail: "expected a skill override map or struct, got #{inspect(other)}"
        }

        {valid, [refusal | invalid]}
    end)
    |> then(fn {valid, invalid} -> {Enum.reverse(valid), Enum.reverse(invalid)} end)
  end

  defp validate_unique_names(skills) do
    {invalid_refusals, keyed_skills} =
      Enum.reduce(skills, {[], []}, fn skill, {invalid, keyed} ->
        raw_name = Map.get(skill, :name)

        case normalize_skill_name(raw_name) do
          {:ok, name_key} ->
            {invalid, [name_key | keyed]}

          reason when reason in [:empty, :invalid] ->
            refusal = %{
              code: :REFUSED_INVALID_SKILL_NAME,
              detail: "skill override name #{inspect(raw_name)} must be a non-empty atom or string"
            }

            {[refusal | invalid], keyed}
        end
      end)

    duplicate_refusals =
      keyed_skills
      |> Enum.frequencies()
      |> Enum.filter(fn {_name, count} -> count > 1 end)
      |> Enum.map(fn {name, count} ->
        %{
          code: :REFUSED_DUPLICATE_SKILL_NAME,
          detail:
            "skill name #{inspect(name)} is declared #{count} times; skill override names must be unique"
        }
      end)

    Enum.reverse(invalid_refusals) ++ duplicate_refusals
  end

  defp normalize_skill_name(nil), do: :empty
  defp normalize_skill_name(name) when is_atom(name), do: normalize_skill_name(Atom.to_string(name))

  defp normalize_skill_name(name) when is_binary(name) do
    if name == "", do: :empty, else: {:ok, name}
  end

  defp normalize_skill_name(other) do
    if String.Chars.impl_for(other) do
      normalize_skill_name(to_string(other))
    else
      :invalid
    end
  end

  # Two overrides for the same `{resource, action}` would silently collapse to
  # last-writer-wins in the compiler; refuse at compile time instead.
  defp validate_unique_actions(skills) do
    skills
    |> Enum.group_by(&{Map.get(&1, :resource), Map.get(&1, :action)})
    |> Enum.filter(fn {_key, group} -> length(group) > 1 end)
    |> Enum.map(fn {{resource, action}, group} ->
      %{
        code: :REFUSED_DUPLICATE_ACTION_OVERRIDE,
        detail:
          "action #{inspect(action)} on #{inspect(resource)} is overridden #{length(group)} times " <>
            "(skills #{Enum.map_join(group, ", ", &inspect(Map.get(&1, :name)))}); at most one override per " <>
            "{resource, action} is allowed"
      }
    end)
  end

  defp validate_actions(skills) do
    Enum.flat_map(skills, fn skill ->
      name = Map.get(skill, :name)
      resource = Map.get(skill, :resource)
      action = Map.get(skill, :action)

      if safe_resource?(resource) do
        case safe_action(resource, action) do
          nil ->
            [
              %{
                code: :REFUSED_ACTION_NOT_FOUND,
                detail:
                  "skill #{inspect(name)} names action #{inspect(action)} on #{inspect(resource)}, " <>
                    "but no such action exists on that resource"
              }
            ]

          %{public?: false} = resolved ->
            [
              %{
                code: :REFUSED_ACTION_NOT_PUBLIC,
                detail:
                  "skill override #{inspect(name)} names private action #{inspect(action)} on #{inspect(resource)}; " <>
                    "AshA2A only projects Ash.Resource.Info.public_actions/1"
              }
            ] ++ sec04_refusal(skill, resolved)

          %{} = resolved ->
            sec04_refusal(skill, resolved)
        end
      else
        [
          %{
            code: :REFUSED_RESOURCE_NOT_FOUND,
            detail:
              "skill #{inspect(name)} names resource #{inspect(resource)}, " <>
                "which is not a compiled Ash resource"
          }
        ]
      end
    end)
  end

  defp safe_resource?(resource) when is_atom(resource) and not is_nil(resource) do
    Code.ensure_loaded?(resource) and Ash.Resource.Info.resource?(resource)
  rescue
    _ -> false
  end

  defp safe_resource?(_), do: false

  defp safe_action(resource, action) when is_atom(action) and not is_nil(action) do
    Ash.Resource.Info.action(resource, action)
  rescue
    ArgumentError -> nil
    UndefinedFunctionError -> nil
    Spark.Error.DslError -> nil
  end

  defp safe_action(_resource, _action), do: nil

  defp sec04_refusal(skill, %{type: type}) when type in @mutating_action_types do
    if Map.get(skill, :consequence) == :observe do
      name = Map.get(skill, :name)
      resource = Map.get(skill, :resource)
      action = Map.get(skill, :action)

      [
        %{
          code: :REFUSED_OBSERVE_ON_MUTATING_ACTION,
          detail:
            "observe_on_mutating_action: skill #{inspect(name)} declares " <>
              "consequence: :observe on #{inspect(type)} action #{inspect(action)} of " <>
              "#{inspect(resource)}; mutating actions must not downgrade to :observe"
        }
      ]
    else
      []
    end
  end

  defp sec04_refusal(_skill, _action), do: []
end
