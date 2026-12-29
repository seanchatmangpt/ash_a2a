# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ControlPlaneFence do
  @forbidden [:secret, :private_key, :access_token, :password, :credential]
  @forbidden_strings Enum.map(@forbidden, &Atom.to_string/1)

  def clean?(m) when is_map(m) do
    Enum.all?(Map.to_list(m), fn {k, v} ->
      not forbidden_key?(k) and clean?(k) and clean?(v)
    end)
  end

  def clean?(l) when is_list(l), do: Enum.all?(l, &clean?/1)
  def clean?(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.all?(&clean?/1)
  def clean?(_), do: true

  defp forbidden_key?(k) when is_atom(k), do: k in @forbidden
  defp forbidden_key?(k) when is_binary(k), do: k in @forbidden_strings
  defp forbidden_key?(_), do: false
end
