defmodule AshA2A.Domain.Verifiers.VerifyExecution do
  @moduledoc """
  Verifies the v1.1 execution/transport knobs.

  `events_transport`, `cancel_in_flight` and `validate_input_modes` are not
  Spark DSL options: they are read from the `execution:` keyword of
  `use AshA2A.Agent` (and `config :ash_a2a, :execution`). `validate/1` is the
  pure check for that keyword and returns a typed `Spark.Error.DslError`.

  `validate!/2` runs at compile time from `use AshA2A.Agent`. As a
  `Spark.Dsl.Verifier` this module is a no-op: `transport.user_artifacts` is
  type-checked by the Spark option schema itself.

  Rules:

    * `events_transport` -- `nil` or a running-transport reference: an atom
      (registered name / module), `{:global, term}`, `{:via, module, term}`
      or a `pid`. Booleans and other terms are refused.
    * `cancel_in_flight` -- `:refuse`, `:interrupt` / `:default` (the
      default behaviour) or `nil`.
    * `validate_input_modes` -- boolean (or `nil` = default).
    * `user_artifacts` -- boolean.
  """

  use Spark.Dsl.Verifier

  @cancel_values [:refuse, :interrupt, :default, nil]

  @consequences [:observe, :change, :external_do, :unknown]

  @doc "The closed consequence set."
  @spec consequences() :: [atom()]
  def consequences, do: @consequences

  # Verifies persisted config: every skill override resolves to an existing
  # public action, its consequence is in the closed set, and any persisted
  # `:ash_a2a_execution` keyword passes `validate/2`. A state carrying no
  # persisted overrides (e.g. a bare map) has nothing to verify.
  @impl true
  def verify(dsl_state) do
    module = persisted(dsl_state, :module, nil)
    overrides = persisted(dsl_state, :ash_a2a_skill_overrides, nil)
    execution = persisted(dsl_state, :ash_a2a_execution, nil)

    with :ok <- check_skills(overrides, dsl_state, module) do
      if is_list(execution), do: validate(execution, module), else: :ok
    end
  end

  defp persisted(dsl_state, key, default) do
    Spark.Dsl.Verifier.get_persisted(dsl_state, key, default)
  end

  defp check_skills(overrides, dsl_state, module) when is_list(overrides) do
    kind = persisted(dsl_state, :ash_a2a_subject_kind, nil)

    Enum.find_value(overrides, :ok, fn skill ->
      case check_skill(skill, kind, dsl_state, module) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp check_skills(_other, _dsl_state, _module), do: :ok

  defp check_skill(skill, kind, dsl_state, module) do
    consequence = Map.get(skill, :consequence)

    cond do
      not is_nil(consequence) and consequence not in @consequences ->
        {:error,
         error(
           module,
           [:a2a, skill.name, :consequence],
           "refused_consequence_unknown_value: skill #{inspect(skill.name)} consequence " <>
             "#{inspect(consequence)} is not one of #{inspect(@consequences)}"
         )}

      is_nil(resolve(skill, kind, dsl_state)) ->
        {:error,
         error(
           module,
           [:a2a, skill.name, :action],
           "refused_action_not_found: skill #{inspect(skill.name)} names action " <>
             "#{inspect(skill.action)} which is not an existing public Ash action"
         )}

      true ->
        :ok
    end
  end

  defp resolve(skill, kind, dsl_state) do
    action =
      if kind == :resource,
        do: Ash.Resource.Info.action(dsl_state, skill.action),
        else: Ash.Resource.Info.action(skill.resource, skill.action)

    case action do
      %{public?: true} = a -> a
      _ -> nil
    end
  rescue
    _ in [ArgumentError, BadMapError, FunctionClauseError, KeyError, UndefinedFunctionError] ->
      nil
  end

  @doc """
  Validates an `execution:` keyword. Returns `:ok` or
  `{:error, %Spark.Error.DslError{}}`.
  """
  @spec validate(keyword(), module() | nil) :: :ok | {:error, Exception.t()}
  def validate(execution, module \\ nil) when is_list(execution) do
    with :ok <- check_events_transport(Keyword.get(execution, :events_transport), module),
         :ok <- check_cancel(Keyword.get(execution, :cancel_in_flight), module),
         :ok <-
           check_bool(
             :validate_input_modes,
             Keyword.get(execution, :validate_input_modes),
             module
           ) do
      check_bool(:user_artifacts, Keyword.get(execution, :user_artifacts), module)
    end
  end

  @doc "Like `validate/2` but raises the `Spark.Error.DslError`."
  @spec validate!(keyword(), module() | nil) :: :ok
  def validate!(execution, module \\ nil) do
    case validate(execution, module) do
      :ok -> :ok
      {:error, e} -> raise e
    end
  end

  defp check_events_transport(nil, _), do: :ok
  defp check_events_transport(v, _) when is_atom(v) and not is_boolean(v), do: :ok
  defp check_events_transport(v, _) when is_pid(v), do: :ok
  defp check_events_transport({:global, _}, _), do: :ok
  defp check_events_transport({:via, m, _}, _) when is_atom(m), do: :ok

  defp check_events_transport(v, module),
    do:
      {:error,
       error(
         module,
         [:execution, :events_transport],
         "invalid `events_transport` #{inspect(v)} -- expected nil or a transport reference " <>
           "(registered name atom, {:global, term}, {:via, module, term} or pid)"
       )}

  defp check_cancel(v, _) when v in @cancel_values, do: :ok

  defp check_cancel(v, module),
    do:
      {:error,
       error(
         module,
         [:execution, :cancel_in_flight],
         "invalid `cancel_in_flight` #{inspect(v)} -- expected one of #{inspect(@cancel_values)}"
       )}

  defp check_bool(_key, nil, _), do: :ok
  defp check_bool(_key, v, _) when is_boolean(v), do: :ok

  defp check_bool(key, v, module),
    do:
      {:error,
       error(module, [:execution, key], "invalid `#{key}` #{inspect(v)} -- expected a boolean")}

  defp error(module, path, message),
    do: Spark.Error.DslError.exception(module: module, path: path, message: message)
end
