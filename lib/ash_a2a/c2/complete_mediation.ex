# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.CompleteMediation do
  alias AshA2A.C2.{Certificate, PolicyEpoch, RevocationEpoch, FencingToken, Principal}

  def admit(
        %{digest: e_digest, principal: _} = e,
        %{
          effect_digest: c_effect_digest,
          principal: _,
          policy_epoch: _,
          revocation_epoch: _,
          generation: _,
          audience: audience,
          threshold: threshold,
          not_before_ms: not_before_ms,
          expires_at_ms: expires_at_ms,
          nonce: nonce
        } = c,
        ctx
      )
      when is_map(ctx) do
    now = now_ms(ctx)

    with {:principal, {:ok, principal}} when not is_nil(principal) <-
           {:principal, Map.fetch(ctx, :principal)},
         {:policy_epoch, {:ok, policy_epoch}} when is_integer(policy_epoch) <-
           {:policy_epoch, Map.fetch(ctx, :policy_epoch)},
         {:revocation_epoch, {:ok, revocation_epoch}} when is_integer(revocation_epoch) <-
           {:revocation_epoch, Map.fetch(ctx, :revocation_epoch)},
         {:generation, {:ok, generation}} when is_integer(generation) <-
           {:generation, Map.fetch(ctx, :generation)} do
      admitted? =
        sha512_digest?(e_digest) and
          sha512_digest?(c_effect_digest) and
          Certificate.bound?(c, e) and
          PolicyEpoch.valid?(c, policy_epoch) and
          RevocationEpoch.valid?(c, revocation_epoch) and
          FencingToken.valid?(c, generation) and
          Principal.preserved?(e, c, principal) and
          is_binary(audience) and audience != "" and
          audience == Map.get(ctx, :audience) and
          is_integer(threshold) and threshold >= 1 and
          is_integer(not_before_ms) and not_before_ms >= 0 and
          is_integer(expires_at_ms) and
          not_before_ms <= now and now < expires_at_ms and
          is_binary(nonce) and byte_size(nonce) >= 16

      if admitted?, do: :ok, else: {:error, :refused}
    else
      {:principal, _bad} -> {:error, :refused}
      {:policy_epoch, _bad} -> {:error, :refused}
      {:revocation_epoch, _bad} -> {:error, :refused}
      {:generation, _bad} -> {:error, :refused}
    end
  end

  def admit(_e, _c, _ctx), do: {:error, :refused}

  defp sha512_digest?(<<"sha512:", hex::binary-size(128)>>),
    do: Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)

  defp sha512_digest?(_), do: false

  # Canonical time source: `:now_ms` (milliseconds) if given, else the verifier's `:now` (unix
  # seconds, the same value handed to Sa2aCrypto), else the system clock.
  defp now_ms(%{now_ms: ms}) when is_integer(ms), do: ms
  defp now_ms(%{now: s}) when is_integer(s), do: s * 1000
  defp now_ms(_), do: System.system_time(:millisecond)
end
