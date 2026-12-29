# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Closure.Falsifier do
  @moduledoc "Evaluates bounded negative controls without turning a failure into authority."

  def evaluate(expected, observed) when is_map(expected) and is_map(observed) do
    mismatches =
      expected
      |> Enum.reduce([], fn {key, value}, acc ->
        fetched =
          case Map.fetch(observed, key) do
            {:ok, _} = ok -> ok
            :error -> Map.fetch(observed, to_string(key))
          end

        case fetched do
          {:ok, actual} ->
            if actual == value,
              do: acc,
              else: [%{field: key, expected: value, observed: actual} | acc]

          :error ->
            [%{field: key, expected: value, observed: :missing} | acc]
        end
      end)
      |> Enum.reverse()

    case mismatches do
      [] -> {:ok, :not_falsified}
      list -> {:error, {:falsified, list}}
    end
  end

  def evaluate(_, _),
    do: {:error, {:falsified, [%{field: :envelope, expected: :map, observed: :invalid}]}}
end
