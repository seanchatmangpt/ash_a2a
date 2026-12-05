# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.ProducerPolicy do
  @moduledoc "Pins each admitted producer repository to one exact source SHA."

  def admit(candidate, allowed) when is_map(candidate) and is_map(allowed) do
    repo = AshA2A.Gall.Fields.get(candidate, :producer_repository)
    sha = AshA2A.Gall.Fields.get(candidate, :producer_sha)

    cond do
      not AshA2A.Gall.Fields.non_empty_binary?(repo) ->
        {:error, {:refused_gall, :producer_policy, :missing_producer_repository}}

      not AshA2A.Gall.Fields.non_empty_binary?(sha) ->
        {:error, {:refused_gall, :producer_policy, :missing_producer_sha}}

      true ->
        case fetch_allowed(allowed, repo) do
          {:ok, ^sha} ->
            {:ok, candidate}

          {:ok, expected} ->
            {:error, {:refused_gall, :producer_policy, {:sha_mismatch, expected, sha}}}

          :error ->
            {:error, {:refused_gall, :producer_policy, {:repository_not_admitted, repo}}}
        end
    end
  end

  def admit(_, _), do: {:error, {:refused_gall, :producer_policy, :invalid_policy}}

  # Binary key first, then an already-existing atom key; never mints atoms.
  defp fetch_allowed(allowed, repo) do
    case Map.fetch(allowed, repo) do
      {:ok, _} = hit ->
        hit

      :error ->
        try do
          Map.fetch(allowed, String.to_existing_atom(repo))
        rescue
          ArgumentError -> :error
        end
    end
  end
end
