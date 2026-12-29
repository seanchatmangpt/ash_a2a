# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.ScopePolicy do
  @moduledoc "Binds the intervention scope to the exact command input and optional target."

  alias AshA2A.Gall.Closure.Determinism
  alias AshA2A.Gall.Fields

  def admit(scope, command) when is_map(scope) and is_map(command) do
    if map_size(scope) == 0 do
      {:error, {:refused_gall, :scope_policy, :empty_scope}}
    else
      with {:ok, input} <- fetch_input(command) do
        expected_input = Determinism.digest(input)
        expected_target = Fields.get(command, :target)
        actual_input = Fields.get(scope, :input_digest)
        actual_target = Fields.get(scope, :target)

        cond do
          actual_input != expected_input ->
            {:error, {:refused_gall, :scope_policy, :input_digest_mismatch}}

          not is_nil(expected_target) and actual_target != expected_target ->
            {:error, {:refused_gall, :scope_policy, :target_mismatch}}

          true ->
            {:ok, scope}
        end
      end
    end
  end

  def admit(_, _), do: {:error, {:refused_gall, :scope_policy, :invalid_scope}}

  defp fetch_input(command) do
    case Fields.fetch(command, :input) do
      :error -> {:ok, %{}}
      {:ok, nil} -> {:ok, %{}}
      {:ok, input} when is_map(input) -> {:ok, input}
      {:ok, _other} -> {:error, {:refused_gall, :scope_policy, :invalid_input}}
    end
  end
end
