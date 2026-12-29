# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.ExactSubject do
  @moduledoc "Validates exact repository/SHA, semantic subject and candidate identity before GALL closure."

  @sha ~r/\A[0-9a-f]{40}\z/

  def admit(candidate) when is_map(candidate) do
    with {:ok, repo} <- validate_binary_field(candidate, :producer_repository, &valid_repo?/1),
         {:ok, sha} <- validate_binary_field(candidate, :producer_sha, &Regex.match?(@sha, &1)),
         {:ok, subject} <-
           validate_binary_field(candidate, :semantic_subject_digest, &AshA2A.Gall.Fields.sha512_digest?/1),
         {:ok, identity} <-
           validate_binary_field(candidate, :candidate_digest, &AshA2A.Gall.Fields.sha512_digest?/1) do
      {:ok,
       %{repository: repo, sha: sha, semantic_subject_digest: subject, candidate_digest: identity}}
    else
      {:error, :invalid_or_inexact_subject} ->
        {:error, {:refused_gall, :exact_subject, :invalid_or_inexact_subject}}
    end
  end

  def admit(_), do: {:error, {:refused_gall, :exact_subject, :invalid_envelope}}

  defp validate_binary_field(candidate, key, predicate) do
    case AshA2A.Gall.Fields.get(candidate, key) do
      value when is_binary(value) ->
        if predicate.(value), do: {:ok, value}, else: {:error, :invalid_or_inexact_subject}

      _ ->
        {:error, :invalid_or_inexact_subject}
    end
  end

  defp valid_repo?(repo) do
    case String.split(repo, "/", parts: 3) do
      [owner, name] -> owner != "" and name != ""
      _ -> false
    end
  end
end
