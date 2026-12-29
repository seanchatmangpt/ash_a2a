# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.AuthorityBinding do
  @moduledoc "Checks explicit authority identity and constraints independently from the finding."

  alias AshA2A.Gall.Fields

  def admit(authority, command, scope, budget)
      when is_map(authority) and is_map(command) and is_map(scope) do
    principal = Fields.get(command, :principal_id)
    capability = Fields.get(command, :capability_id)
    subject = Fields.get(authority, :subject)
    authority_capability = Fields.get(authority, :capability_id)
    constraints = Fields.get(authority, :constraints) || %{}

    cond do
      not Fields.non_empty_binary?(principal) or
        not Fields.non_empty_binary?(subject) or
        subject != principal ->
        {:error, {:refused_gall, :authority_binding, :principal_mismatch}}

      not Fields.non_empty_binary?(capability) or
        not Fields.non_empty_binary?(authority_capability) or
        authority_capability != capability ->
        {:error, {:refused_gall, :authority_binding, :capability_mismatch}}

      expired?(Fields.get(authority, :expires_at)) ->
        {:error, {:refused_gall, :authority_binding, :authority_expired}}

      map_size(scope) == 0 ->
        {:error, {:refused_gall, :authority_binding, :empty_scope}}

      constraint(constraints, :scope) != scope ->
        {:error, {:refused_gall, :authority_binding, :scope_mismatch}}

      constraint(constraints, :max_consequences) != 1 ->
        {:error, {:refused_gall, :authority_binding, :budget_mismatch}}

      budget not in [1, %{max_consequences: 1}, %{"max_consequences" => 1}] ->
        {:error, {:refused_gall, :authority_binding, :invalid_budget}}

      true ->
        {:ok, authority}
    end
  end

  def admit(_, _, _, _), do: {:error, {:refused_gall, :authority_binding, :invalid_authority}}

  defp expired?(nil), do: true

  defp expired?(%DateTime{} = expires_at),
    do: DateTime.compare(expires_at, DateTime.utc_now()) != :gt

  defp expired?(expires_at) when is_binary(expires_at) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, dt, _offset} -> DateTime.compare(dt, DateTime.utc_now()) != :gt
      {:error, _} -> true
    end
  end

  defp expired?(expires_at) when is_integer(expires_at),
    do: expires_at <= System.system_time(:second)

  defp expired?(_other), do: true

  defp constraint(constraints, key) when is_map(constraints) do
    Fields.get(constraints, key)
  end

  defp constraint(_constraints, _key), do: nil
end
