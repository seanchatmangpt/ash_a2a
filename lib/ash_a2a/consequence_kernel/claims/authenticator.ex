# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Claims.Authenticator do
  alias AshA2A.ConsequenceKernel.Claims.Identity, as: ClaimIdentity
  alias AshA2A.ConsequenceKernel.Claims.EffectClaim
  alias AshA2A.Identity.Canonical

  def issue(a, k) when is_map(a) and is_binary(k) and byte_size(k) >= 16 do
    with {:ok, request_id} <- fetch(a, :request_id),
         {:ok, effect_id} <- fetch(a, :effect_id),
         {:ok, prepared_digest} <- fetch(a, :prepared_digest),
         {:ok, subject_digest} <- fetch(a, :subject_digest),
         {:ok, owner} <- fetch(a, :owner),
         {:ok, id} <- ClaimIdentity.bind(request_id, effect_id, prepared_digest, subject_digest) do
      c =
        struct!(EffectClaim,
          claim_id: id,
          request_id: request_id,
          effect_id: effect_id,
          prepared_digest: prepared_digest,
          subject_digest: subject_digest,
          owner: owner_string(owner),
          state: :claimed,
          issued_at_ms: Map.get(a, :issued_at_ms, System.system_time(:millisecond)),
          mac: ""
        )

      with {:ok, b} <- Canonical.encode(EffectClaim.body(c)), do: {:ok, %{c | mac: mac(b, k)}}
    end
  end

  def issue(_, _), do: {:error, :effect_claim_key_invalid}

  def verify(%EffectClaim{} = c, k) when is_binary(k) and byte_size(k) >= 16 do
    with {:ok, b} <- Canonical.encode(EffectClaim.body(c)),
         e <- mac(b, k),
         true <- is_binary(c.mac) and byte_size(c.mac) == byte_size(e),
         true <- :crypto.hash_equals(e, c.mac),
         do: :ok,
         else: (_ -> {:error, :effect_claim_authentication_failed})
  end

  def verify(_, _), do: {:error, :effect_claim_authentication_failed}
  # Runtime owners are arbitrary terms (pids, atoms); the claim body carries their stable text.
  defp fetch(a, key) do
    case Map.fetch(a, key) do
      {:ok, v} -> {:ok, v}
      :error -> {:error, :effect_claim_attrs_incomplete}
    end
  end

  defp owner_string(o) when is_binary(o), do: o
  defp owner_string(o), do: inspect(o)

  defp mac(b, k), do: :crypto.mac(:hmac, :sha256, k, b) |> Base.encode16(case: :lower)
end
