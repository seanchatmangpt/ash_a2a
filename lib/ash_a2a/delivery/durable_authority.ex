# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Delivery.DurableAuthority do
  @moduledoc """
  Reconstruction and live re-verification of an `AshA2A.Authority` carried
  across an `AshA2A.Delivery.Durable` job -- closing "an authority admitted
  through deferred execution must reflect LIVE broker standing (revocation,
  expiry) at execution time," the deferred-path instance of RFC-SA2A-001's
  "none may regain ambient DO."

  A job's payload is an enqueue-time snapshot, not a live grant.
  `reconstruct/2` restores the enqueue-time authority faithfully (including
  its real `expires_at`), and `verify_live!/3` re-queries the configured
  `AshA2A.Authority.Broker`. A `:deliver` function maps a refusal to
  `{:discard, refusal}` so the job is dead-lettered with a typed reason and
  never retried.
  """

  alias AshA2A.{Authority, Authority.Grant, Identity}

  @typedoc "A typed refusal reason, matching `AshA2A.Authority.Broker.refusal`'s shape."
  @type refusal :: map()

  @doc """
  Reconstructs the `AshA2A.Authority` carried in an
  `AshA2A.Delivery.Durable.payload/1` map, restoring the ORIGINAL
  `expires_at`. Returns `nil` when the payload carried no authority.
  """
  @spec reconstruct(map(), Identity.t() | term()) :: Authority.t() | nil
  def reconstruct(%{"authority_token_id" => nil}, _principal), do: nil

  def reconstruct(%{"authority_token_id" => external} = args, principal)
      when is_binary(external) do
    Authority.new(as_principal(principal), args["capability_id"],
      token_id: raw_value(external),
      expires_at: parse_expires_at(args["authority_expires_at"])
    )
  end

  def reconstruct(_args, _principal), do: nil

  @doc """
  Re-verifies a reconstructed `authority`'s standing at perform time.

  `nil` in, `{:ok, nil}` out (`AshA2A.CommandBus.admit` already fails closed
  on a `nil` authority). An expired authority is refused with
  `reason: :authority_expired` before the broker is consulted; one the broker
  no longer grants is refused with `reason: :authority_stale`. Options are
  forwarded to `AshA2A.Authority.Grant.granted?/3`.
  """
  @spec verify_live!(Authority.t() | nil, String.t(), keyword()) ::
          {:ok, Authority.t() | nil} | {:error, refusal()}
  def verify_live!(authority, capability_id, opts \\ [])

  def verify_live!(nil, _capability_id, _opts), do: {:ok, nil}

  def verify_live!(%Authority{} = authority, capability_id, opts) do
    cond do
      Authority.expired?(authority) ->
        {:error,
         %{
           reason: :authority_expired,
           detail: "authority expired before durable delivery re-verified it",
           token_id: authority.token_id
         }}

      Grant.granted?(authority.subject, capability_id, opts) ->
        {:ok, authority}

      true ->
        {:error,
         %{
           reason: :authority_stale,
           detail:
             "authority no longer stands at durable delivery time (revoked, or unknown to " <>
               "the configured broker) -- an enqueue-time snapshot alone does not re-grant it",
           token_id: authority.token_id
         }}
    end
  end

  @doc """
  Maps a `verify_live!/3` result to a `Durable` `:deliver` early return:
  `{:cont, authority}` to proceed, `{:discard, refusal}` to dead-letter
  without retry.
  """
  @spec discard_on_refusal({:ok, Authority.t() | nil} | {:error, refusal()}) ::
          {:cont, Authority.t() | nil} | {:discard, refusal()}
  def discard_on_refusal({:ok, authority}), do: {:cont, authority}
  def discard_on_refusal({:error, refusal}), do: {:discard, refusal}

  defp as_principal(%Identity{kind: :principal} = identity), do: identity
  defp as_principal(value), do: Identity.principal(value)

  defp parse_expires_at(nil), do: nil

  defp parse_expires_at(iso8601) when is_binary(iso8601) do
    case DateTime.from_iso8601(iso8601) do
      {:ok, datetime, _utc_offset} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp parse_expires_at(_other), do: nil

  defp raw_value(external) when is_binary(external) do
    case String.split(external, ":", parts: 2) do
      [_kind, value] -> value
      [value] -> value
    end
  end
end
