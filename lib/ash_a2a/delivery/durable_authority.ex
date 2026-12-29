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
  `issued_at`, `expires_at`, and `constraints`. Returns `nil` when the payload
  carried no authority or carries a missing or malformed `authority_issued_at`,
  `authority_expires_at`, or `authority_constraints` field.
  """
  @spec reconstruct(map(), Identity.t() | term()) :: Authority.t() | nil
  def reconstruct(%{"authority_token_id" => nil}, _principal), do: nil

  def reconstruct(
        %{"authority_token_id" => external, "capability_id" => capability_id} = args,
        principal
      )
      when is_binary(external) and is_binary(capability_id) do
    with {:ok, issued_at} <- parse_issued_at(args["authority_issued_at"]),
         {:ok, expires_at} <- parse_expires_at(args["authority_expires_at"]),
         {:ok, constraints} <- parse_constraints(args["authority_constraints"]) do
      Authority.new(as_principal(principal), capability_id,
        token_id: raw_value(external),
        issued_at: issued_at,
        expires_at: expires_at,
        constraints: constraints
      )
    else
      :error ->
        nil
    end
  end

  def reconstruct(_args, _principal), do: nil

  @doc """
  Re-verifies a reconstructed `authority`'s standing at perform time.

  A `nil` (or missing/invalid) authority fails closed with
  `reason: :authority_required` before the broker is consulted. An authority
  for a different `capability_id` is refused with `reason: :capability_mismatch`
  before the broker is consulted. An authority whose `token_id` does not match
  `AshA2A.Authority.grant_token_id/2` for `(subject, capability_id)` is refused
  with `reason: :token_id_mismatch` before the broker is consulted. An expired
  authority is refused with `reason: :authority_expired` before the broker is
  consulted. Otherwise both `AshA2A.Authority.Grant.granted?/3` and the
  configured broker's `verify/2` must confirm standing; revoked, superseded,
  mismatched, or unknown tokens are refused with `reason: :authority_stale`, and
  unavailable brokers fail closed with `reason: :authority_broker_unavailable`.
  """
  @spec verify_live!(Authority.t() | nil, String.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, refusal()}
  def verify_live!(authority, capability_id, opts \\ [])

  def verify_live!(nil, _capability_id, _opts) do
    {:error,
     %{
       reason: :authority_required,
       detail: "missing or invalid authority carried for durable delivery",
       token_id: nil
     }}
  end

  def verify_live!(%Authority{} = authority, capability_id, opts) do
    cond do
      authority.capability_id != capability_id ->
        {:error,
         %{
           reason: :capability_mismatch,
           detail: "authority capability does not match requested capability",
           token_id: authority.token_id
         }}

      not token_id_matches_grant?(authority) ->
        {:error,
         %{
           reason: :token_id_mismatch,
           detail: "authority token_id does not match the standing grant binding",
           token_id: authority.token_id
         }}

      Authority.expired?(authority) ->
        {:error,
         %{
           reason: :authority_expired,
           detail: "authority expired before durable delivery re-verified it",
           token_id: authority.token_id
         }}

      not Grant.granted?(authority.subject, capability_id, opts) ->
        {:error,
         %{
           reason: :authority_stale,
           detail:
             "authority no longer stands at durable delivery time (revoked, or unknown to " <>
               "the configured broker) -- an enqueue-time snapshot alone does not re-grant it",
           token_id: authority.token_id
         }}

      true ->
        verify_with_broker(authority, opts)
    end
  end

  def verify_live!(_other, _capability_id, _opts) do
    {:error,
     %{
       reason: :authority_required,
       detail: "invalid authority carried for durable delivery",
       token_id: nil
     }}
  end

  @doc """
  Maps a `verify_live!/3` result to a `Durable` `:deliver` early return:
  `{:cont, authority}` to proceed, `{:discard, refusal}` to dead-letter
  without retry.
  """
  @spec discard_on_refusal({:ok, Authority.t()} | {:error, refusal()}) ::
          {:cont, Authority.t()} | {:discard, refusal()}
  def discard_on_refusal({:ok, %Authority{} = authority}), do: {:cont, authority}

  def discard_on_refusal({:ok, nil}) do
    {:discard,
     %{
       reason: :authority_required,
       detail: "missing or invalid authority carried for durable delivery",
       token_id: nil
     }}
  end

  def discard_on_refusal({:error, refusal}), do: {:discard, refusal}

  defp as_principal(%Identity{kind: :principal} = identity), do: identity
  defp as_principal(value), do: Identity.principal(value)

  defp token_id_matches_grant?(%Authority{
         token_id: %Identity{value: value},
         subject: %Identity{kind: :principal} = subject,
         capability_id: capability_id
       })
       when is_binary(value) and is_binary(capability_id) do
    expected = Authority.grant_token_id(subject, capability_id)
    byte_size(value) == byte_size(expected) and :crypto.hash_equals(value, expected)
  end

  defp token_id_matches_grant?(_authority), do: false

  defp verify_with_broker(%Authority{} = authority, opts) do
    case resolve_broker(opts) do
      {:ok, module, broker_opts} ->
        if Code.ensure_loaded?(module) and function_exported?(module, :verify, 2) do
          invoke_broker_verify(module, authority, broker_opts)
        else
          {:error,
           %{
             reason: :authority_broker_unavailable,
             detail: "authoritative broker could not be consulted during durable delivery",
             token_id: authority.token_id
           }}
        end

      :error ->
        {:error,
         %{
           reason: :authority_stale,
           detail:
             "authority no longer stands at durable delivery time (no configured broker) -- " <>
               "an enqueue-time snapshot alone does not re-grant it",
           token_id: authority.token_id
         }}
    end
  end

  defp invoke_broker_verify(module, %Authority{} = authority, broker_opts) do
    case module.verify(authority, broker_opts) do
      {:ok, %Authority{token_id: token_id} = verified} when token_id == authority.token_id ->
        {:ok, verified}

      {:error, %{reason: :expired}} ->
        {:error,
         %{
           reason: :authority_expired,
           detail: "authority expired before durable delivery re-verified it",
           token_id: authority.token_id
         }}

      {:error, %{reason: :broker_unavailable}} ->
        {:error,
         %{
           reason: :authority_broker_unavailable,
           detail: "authoritative broker could not be consulted during durable delivery",
           token_id: authority.token_id
         }}

      {:error, _revoked_or_mismatch} ->
        {:error,
         %{
           reason: :authority_stale,
           detail:
             "authority no longer stands at durable delivery time (revoked, superseded, " <>
               "mismatched, or unknown to the configured broker) -- an enqueue-time snapshot " <>
               "alone does not re-grant it",
           token_id: authority.token_id
         }}

      _other ->
        {:error,
         %{
           reason: :authority_broker_unavailable,
           detail: "authoritative broker returned an unexpected result during durable delivery",
           token_id: authority.token_id
         }}
    end
  rescue
    _exception ->
      {:error,
       %{
         reason: :authority_broker_unavailable,
         detail: "authoritative broker could not be consulted during durable delivery",
         token_id: authority.token_id
       }}
  catch
    :exit, _reason ->
      {:error,
       %{
         reason: :authority_broker_unavailable,
         detail: "authoritative broker could not be consulted during durable delivery",
         token_id: authority.token_id
       }}
  end

  defp resolve_broker(opts) do
    configured =
      case Keyword.fetch(opts, :broker) do
        {:ok, value} -> value
        :error -> Application.get_env(:ash_a2a, :authority_broker)
      end

    case configured do
      nil ->
        :error

      {module, broker_opts}
      when is_atom(module) and not is_nil(module) and not is_boolean(module) and
             is_list(broker_opts) ->
        {:ok, module, broker_opts}

      module when is_atom(module) and not is_nil(module) and not is_boolean(module) ->
        {:ok, module, []}

      _other ->
        :error
    end
  end

  defp parse_issued_at(nil), do: :error

  defp parse_issued_at(%DateTime{} = datetime), do: {:ok, datetime}

  defp parse_issued_at(iso8601) when is_binary(iso8601) do
    case DateTime.from_iso8601(iso8601) do
      {:ok, datetime, _utc_offset} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  defp parse_issued_at(unix) when is_integer(unix) do
    unit =
      cond do
        abs(unix) >= 1_000_000_000_000_000 -> :microsecond
        abs(unix) >= 1_000_000_000_000 -> :millisecond
        true -> :second
      end

    case DateTime.from_unix(unix, unit) do
      {:ok, datetime} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  defp parse_issued_at(_other), do: :error

  defp parse_expires_at(nil), do: :error

  defp parse_expires_at(iso8601) when is_binary(iso8601) do
    case DateTime.from_iso8601(iso8601) do
      {:ok, datetime, _utc_offset} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  defp parse_expires_at(_other), do: :error

  defp parse_constraints(constraints) when is_map(constraints) and not is_struct(constraints),
    do: {:ok, constraints}

  defp parse_constraints(_other), do: :error

  defp raw_value(external) when is_binary(external) do
    case String.split(external, ":", parts: 2) do
      [_kind, value] -> value
      [value] -> value
    end
  end
end
