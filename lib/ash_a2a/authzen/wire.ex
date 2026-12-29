# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.Wire do
  @moduledoc """
  Wire encoding for OpenID AuthZEN Authorization API 1.0: `entity/1`, `action/1`, and
  `request/1` render `AshA2A.AuthZEN.Types` structs, and `decode_decision/1` decodes raw
  decision payloads. Transport shapes only; decoded decisions remain evidence.
  """

  alias AshA2A.AuthZEN.Types

  def entity(%Types.Entity{} = e) do
    %{"type" => e.type, "id" => e.id}
    |> then(fn m ->
      if e.properties in [nil, %{}], do: m, else: Map.put(m, "properties", e.properties)
    end)
  end

  def action(%Types.Action{} = a) do
    %{"name" => a.name}
    |> then(fn m ->
      if a.properties in [nil, %{}], do: m, else: Map.put(m, "properties", a.properties)
    end)
  end

  def request(%Types.Request{} = r) do
    %{
      "subject" => entity(r.subject),
      "action" => action(r.action),
      "resource" => entity(r.resource),
      "context" => r.context || %{}
    }
  end

  @doc """
  Decodes a raw PDP decision map; non-boolean `decision`, non-map `context`, or
  conflicting string/atom keys produce `{:error, :invalid_decision}`.
  """
  @spec decode_decision(term()) :: {:ok, %Types.Decision{}} | {:error, :invalid_decision}
  def decode_decision(raw) when is_map(raw) and not is_struct(raw) do
    with {:ok, decision} <- fetch_field(raw, "decision", :decision, nil),
         true <- is_boolean(decision),
         {:ok, context} <- fetch_field(raw, "context", :context, %{}),
         true <- is_map(context) and not is_struct(context),
         {:ok, source} <- fetch_field(raw, "source", :source, nil),
         {:ok, observed_at} <- fetch_field(raw, "observed_at", :observed_at, nil) do
      {:ok,
       %Types.Decision{
         decision: decision,
         context: context,
         source: source,
         observed_at: observed_at
       }}
    else
      :conflict -> {:error, :invalid_decision}
      false -> {:error, :invalid_decision}
    end
  end

  def decode_decision(_), do: {:error, :invalid_decision}

  defp fetch_field(raw, str_key, atom_key, default) do
    case {Map.fetch(raw, str_key), Map.fetch(raw, atom_key)} do
      {{:ok, str_val}, {:ok, atom_val}} when str_val !== atom_val -> :conflict
      {{:ok, str_val}, {:ok, _atom_val}} -> {:ok, str_val}
      {{:ok, val}, :error} -> {:ok, val}
      {:error, {:ok, val}} -> {:ok, val}
      {:error, :error} -> {:ok, default}
    end
  end
end
