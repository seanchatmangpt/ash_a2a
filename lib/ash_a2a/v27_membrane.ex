# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.V27Membrane do
  @moduledoc """
  `ash_a2a v27.1.1` Clean-Room Async Agent Membrane (`PPLAN-SAGA-RFC-0001`):
  - Bijective 8-state A2A v1.0 <-> 5-state MCP 2026-07-28 (`SEP-2663`) task projection,
  - `ni:///sha-512;` idempotency conflict detection (`0xE896`),
  - Causal POWL 2.0 frontier enforcement (`0xE898`),
  - `G_VAULT` private-triple egress firewall (`0xE549`) & 4-char ISO 20275 GLEIF ELF bulkhead (`0xE885`),
  - Refusal of legacy A2A v0.3.0, MCP 2025-11-25, `:legacy_compat`, pubsub notifier side effects, and `notifications/progress`.
  """

  @a2a_states [
    :submitted,
    :working,
    :input_required,
    :auth_required,
    :completed,
    :failed,
    :canceled,
    :rejected
  ]

  @mcp_states [:working, :input_required, :completed, :failed, :cancelled]

  @spec a2a_states() :: [atom()]
  def a2a_states, do: @a2a_states

  @spec mcp_states() :: [atom()]
  def mcp_states, do: @mcp_states

  @doc "Bijective projection from 8 A2A v1.0 states to 5 MCP 2026-07-28 states preserving substate metadata."
  @spec a2a_to_mcp(atom()) :: {:ok, %{mcp_state: atom(), a2a_substate: atom()}} | {:error, atom()}
  def a2a_to_mcp(:submitted), do: {:ok, %{mcp_state: :working, a2a_substate: :submitted}}
  def a2a_to_mcp(:working), do: {:ok, %{mcp_state: :working, a2a_substate: :working}}
  def a2a_to_mcp(:input_required), do: {:ok, %{mcp_state: :input_required, a2a_substate: :input_required}}
  def a2a_to_mcp(:auth_required), do: {:ok, %{mcp_state: :input_required, a2a_substate: :auth_required}}
  def a2a_to_mcp(:completed), do: {:ok, %{mcp_state: :completed, a2a_substate: :completed}}
  def a2a_to_mcp(:failed), do: {:ok, %{mcp_state: :failed, a2a_substate: :failed}}
  def a2a_to_mcp(:rejected), do: {:ok, %{mcp_state: :failed, a2a_substate: :rejected}}
  def a2a_to_mcp(:canceled), do: {:ok, %{mcp_state: :cancelled, a2a_substate: :canceled}}
  def a2a_to_mcp(_), do: {:error, :"0xE898"}

  @doc "Inverse bijective projection from MCP 2026-07-28 envelope back to exact A2A v1.0 state."
  @spec mcp_to_a2a(%{mcp_state: atom(), a2a_substate: atom()}) :: {:ok, atom()} | {:error, atom()}
  def mcp_to_a2a(%{mcp_state: mcp, a2a_substate: sub}) when mcp in @mcp_states and sub in @a2a_states do
    case a2a_to_mcp(sub) do
      {:ok, %{mcp_state: ^mcp}} -> {:ok, sub}
      _ -> {:error, :"0xE898"}
    end
  end

  def mcp_to_a2a(_), do: {:error, :"0xE898"}

  @doc """
  Admit an inbound MCP 2026-07-28 / A2A v1.0 request against:
  1. Wire protocol version (`"a2a/1.0"` or `"mcp/2026-07-28"` only; forbids `notifications/progress` & legacy shims),
  2. Causal POWL 2.0 enabled frontier (`step in enabled_frontier`, else `0xE898`),
  3. 86-char `ni:///sha-512;` idempotency key conflict table (`0xE896`),
  4. `G_VAULT` private-triple egress firewall (`0xE549`) & 4-char GLEIF ELF bulkhead (`0xE885`).
  """
  @spec admit_call(map(), map()) :: {:ok, map(), map()} | {:error, atom()}
  def admit_call(req, idempotency_store \\ %{}) when is_map(req) and is_map(idempotency_store) do
    proto = Map.get(req, :protocol, "mcp/2026-07-28")
    method = Map.get(req, :method, "tasks/create")
    step = Map.get(req, :powl2_step)
    frontier = Map.get(req, :enabled_frontier, [])
    idem_key = Map.get(req, :idempotency_key)
    payload_hash = hash_ni_sha512(:erlang.term_to_binary(Map.get(req, :payload, %{})))
    gleif_elf = Map.get(req, :gleif_elf, "8888")
    vault_leak? = Map.get(req, :contains_g_vault_triples, false)

    cond do
      proto in ["a2a/0.3.0", "mcp/2025-11-25"] ->
        {:error, :"0xE898"}

      method == "notifications/progress" ->
        {:error, :"0xE898"}

      Map.get(req, :uses_pubsub_notifier, false) == true ->
        {:error, :"0xE898"}

      vault_leak? ->
        {:error, :"0xE549"}

      not (is_binary(gleif_elf) and Regex.match?(~r/\A[A-Z0-9]{4}\z/, gleif_elf)) ->
        {:error, :"0xE885"}

      is_nil(step) or step not in frontier ->
        {:error, :"0xE898"}

      not valid_ni_sha512?(idem_key) ->
        {:error, :"0xE882"}

      Map.has_key?(idempotency_store, idem_key) and Map.fetch!(idempotency_store, idem_key) != payload_hash ->
        {:error, :"0xE896"}

      true ->
        next_store = Map.put(idempotency_store, idem_key, payload_hash)

        {:ok,
         %{
           verb: method,
           a2a_state: :working,
           mcp_state: :working,
           powl2_step: step,
           idempotency_key: idem_key,
           payload_digest_ni: payload_hash,
           gleif_elf: gleif_elf
         }, next_store}
    end
  end

  defp valid_ni_sha512?("ni:///sha-512;" <> b64) when byte_size(b64) == 86 do
    Regex.match?(~r/\A[A-Za-z0-9_-]{86}\z/, b64)
  end

  defp valid_ni_sha512?(_), do: false

  defp hash_ni_sha512(bytes) do
    "ni:///sha-512;" <> Base.url_encode64(:crypto.hash(:sha512, bytes), padding: false)
  end
end
