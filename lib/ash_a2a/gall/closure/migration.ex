# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.Migration do
  @moduledoc "Migrates older GALL candidate maps into the closure-v1 representation without rewriting canonical source identity."

  alias AshA2A.Gall.Closure.ExactSubject

  @schema "ash_a2a.gall.closure/v1"
  @allowed_standing ["CANDIDATE", "UNKNOWN"]

  def to_v1(candidate) when is_map(candidate) and not is_struct(candidate) do
    with {:ok, authority} <- validate_authority(candidate),
         {:ok, standing} <- validate_standing(candidate),
         {:ok, digest} <- fetch_binary(candidate, :candidate_digest),
         {:ok, repo} <- fetch_binary(candidate, :producer_repository),
         {:ok, sha} <- fetch_binary(candidate, :producer_sha) do
      migrated =
        candidate
        |> stringify_keys()
        |> Map.put_new("schema_version", @schema)
        |> Map.put("authority", authority)
        |> Map.put("standing", standing)
        |> Map.put("candidate_digest", digest)
        |> Map.put("producer_repository", repo)
        |> Map.put("producer_sha", sha)

      with {:ok, _exact} <- ExactSubject.admit(migrated) do
        {:ok, migrated}
      end
    else
      {:error, :invalid_authority} ->
        {:error, {:refused_gall, :migration, :invalid_authority}}

      {:error, :invalid_standing} ->
        {:error, {:refused_gall, :migration, :invalid_standing}}

      {:error, :missing_exact_identity} ->
        {:error, {:refused_gall, :migration, :missing_exact_identity}}
    end
  end

  def to_v1(_), do: {:error, {:refused_gall, :migration, :invalid_candidate}}

  defp fetch_binary(candidate, key) do
    value = AshA2A.Gall.Fields.get(candidate, key)

    if is_binary(value) do
      {:ok, value}
    else
      {:error, :missing_exact_identity}
    end
  end

  defp validate_authority(candidate) do
    case present_values(candidate, :authority, "authority") do
      [] ->
        {:ok, "NONE"}

      values ->
        if Enum.all?(values, &(&1 == "NONE")) do
          {:ok, "NONE"}
        else
          {:error, :invalid_authority}
        end
    end
  end

  defp validate_standing(candidate) do
    case present_values(candidate, :standing, "standing") do
      [] ->
        {:ok, "CANDIDATE"}

      values ->
        if Enum.all?(values, &(&1 in @allowed_standing)) and length(Enum.uniq(values)) == 1 do
          {:ok, hd(values)}
        else
          {:error, :invalid_standing}
        end
    end
  end

  defp present_values(map, atom_key, string_key) do
    Enum.flat_map([atom_key, string_key], fn key ->
      case Map.fetch(map, key) do
        {:ok, value} -> [value]
        :error -> []
      end
    end)
  end

  defp stringify_keys(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end
end
