# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Closure.ChicagoAdapter do
  @moduledoc "Consumes graph-derived Chicago edge reports; it never invents DO authority."
  alias AshA2A.ConsequenceKernel.Closure.Predicate, as: ClosurePredicate
  alias AshA2A.ConsequenceKernel.Closure.ReportSchema

  @spec evaluate(term()) ::
          {:ok, :zero_consequential_raw_effect_edges}
          | {:error, {:raw_effect_edges, [AshA2A.ConsequenceKernel.Closure.GraphEdge.t()]}}
          | {:error, :invalid_chicago_report}
  def evaluate(%{edges: edges} = report) when is_list(edges),
    do: evaluate_report(report, edges)

  def evaluate(edges) when is_list(edges),
    do: evaluate_report(%{edges: edges}, edges)

  def evaluate(_), do: {:error, :invalid_chicago_report}

  defp evaluate_report(report, edges) do
    if ReportSchema.valid?(report) do
      ClosurePredicate.evaluate(edges)
    else
      {:error, :invalid_chicago_report}
    end
  end
end
