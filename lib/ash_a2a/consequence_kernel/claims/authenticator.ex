# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Claims.Authenticator do
  alias AshA2A.ConsequenceKernel.Claims.Identity, as: ClaimIdentity
  alias AshA2A.ConsequenceKernel.Claims.EffectClaim
  alias AshA2A.Identity.Canonical

  @valid_states [
    :claimed,
    :doing,
    :completed,
    :failed,
    :unknown_outcome,
    :reconciled_completed,
    :reconciled_not_applied,
    :reconciled_unknown
  ]

  def issue(a, k) when is_map(a) and is_binary(k) and byte_size(k) >= 32 do
    with {:ok, request_id} <- fetch_non_empty_binary(a, :request_id),
         {:ok, effect_id} <- fetch_non_empty_binary(a, :effect_id),
         {:ok, prepared_digest} <- fetch_non_empty_binary(a, :prepared_digest),
         {:ok, subject_digest} <- fetch_non_empty_binary(a, :subject_digest),
         {:ok, owner} <- fetch_owner(a),
         {:ok, owner_str} <- owner_string(owner),
         {:ok, issued_at_ms} <- fetch_issued_at_ms(a),
         {:ok, id} <- ClaimIdentity.bind(request_id, effect_id, prepared_digest, subject_digest) do
      c =
        struct!(EffectClaim,
          claim_id: id,
          request_id: request_id,
          effect_id: effect_id,
          prepared_digest: prepared_digest,
          subject_digest: subject_digest,
          owner: owner_str,
          state: :claimed,
          issued_at_ms: issued_at_ms,
          mac: ""
        )

      with {:ok, b} <- Canonical.encode(EffectClaim.body(c)), do: {:ok, %{c | mac: mac(b, k)}}
    end
  end

  def issue(_, _), do: {:error, :effect_claim_key_invalid}

  def verify(%EffectClaim{} = c, k) when is_binary(k) and byte_size(k) >= 32 do
    with true <- c.state in @valid_states,
         {:ok, bound_id} <-
           ClaimIdentity.bind(c.request_id, c.effect_id, c.prepared_digest, c.subject_digest),
         true <- is_binary(c.claim_id) and c.claim_id === bound_id,
         {:ok, b} <- Canonical.encode(EffectClaim.body(c)) do
      e = mac(b, k)

      if is_binary(c.mac) and byte_size(c.mac) == byte_size(e) and
           :crypto.hash_equals(e, c.mac) do
        :ok
      else
        {:error, :effect_claim_authentication_failed}
      end
    else
      false -> {:error, :effect_claim_authentication_failed}
      :error -> {:error, :effect_claim_authentication_failed}
      {:error, _reason} -> {:error, :effect_claim_authentication_failed}
    end
  end

  def verify(_, _), do: {:error, :effect_claim_authentication_failed}
  # Claim owners must be canonical non-empty binaries or non-boolean/non-nil atoms.
  defp fetch_non_empty_binary(a, key) do
    case Map.fetch(a, key) do
      {:ok, v} when is_binary(v) and byte_size(v) > 0 -> {:ok, v}
      {:ok, _} -> {:error, :invalid_claim_identity}
      :error -> {:error, :effect_claim_attrs_incomplete}
    end
  end

  defp fetch_owner(a) do
    case Map.fetch(a, :owner) do
      {:ok, v} when not is_nil(v) -> {:ok, v}
      {:ok, _} -> {:error, :effect_claim_attrs_incomplete}
      :error -> {:error, :effect_claim_attrs_incomplete}
    end
  end

  defp fetch_issued_at_ms(a) do
    case Map.fetch(a, :issued_at_ms) do
      {:ok, v} when is_integer(v) -> {:ok, v}
      {:ok, _} -> {:error, :effect_claim_attrs_incomplete}
      :error -> {:ok, System.system_time(:millisecond)}
    end
  end

  defp owner_string(o) when is_binary(o) and byte_size(o) > 0, do: {:ok, o}

  defp owner_string(o) when is_atom(o) and not is_boolean(o) and not is_nil(o),
    do: {:ok, Atom.to_string(o)}

  defp owner_string(_), do: {:error, :invalid_claim_owner}

  defp mac(b, k), do: :crypto.mac(:hmac, :sha512, k, b) |> Base.encode16(case: :lower)
end
