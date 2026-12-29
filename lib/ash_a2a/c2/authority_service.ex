# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.AuthorityService do
  @moduledoc """
  Policy/issuance logic for an authority release.

  This module is not invoked by the protected control-plane pipeline. Deploy it
  only in the independent authority trust domain with its key provider.
  """
  alias AshA2A.C2.{AuthorityRequest, AuthorityResponse, Certificate}
  alias Sa2aCrypto.Suite

  def authorize(policy, %AuthorityRequest{} = r, ctx) when is_map(ctx) do
    with :ok <- preserve_principal(r),
         :ok <- preserve_effect_digest(r),
         :ok <- current_epochs(r, ctx),
         :ok <- policy_evidence(r, ctx),
         :ok <- policy.admit(r, ctx),
         {:ok, cert} <- policy.issue(r, ctx),
         :ok <- valid_cert_profile(cert, ctx) do
      {:ok, AuthorityResponse.admit(cert)}
    else
      {:error, reason} -> {:ok, AuthorityResponse.refuse(reason)}
    end
  end

  def authorize(_policy, _r, _ctx), do: {:ok, AuthorityResponse.refuse(:invalid_context)}

  # Fail-closed precondition (`policy_evidence_required` defaults to `true`,
  # opt out only with `policy_evidence_required: false`): an external PDP allow
  # is evidence only. It must bind this exact request (and `:expected_pdp` if
  # provided) and never replaces `policy.admit/2` or certificate issuance.
  defp policy_evidence(r, ctx) do
    case Map.get(ctx, :policy_evidence_required, true) do
      false -> :ok
      _ -> verify_policy_evidence(r, ctx)
    end
  end

  defp verify_policy_evidence(r, ctx) do
    case Map.get(ctx, :policy_evidence) do
      %AshA2A.C2.PolicyEvidence{decision: :allow} = e ->
        cond do
          not expected_pdp_matches?(e, ctx) ->
            {:error, :pdp_mismatch}

          not AshA2A.C2.PolicyEvidence.binds?(e, r,
                now: evidence_now(ctx),
                expected_pdp: Map.get(ctx, :expected_pdp)
              ) ->
            {:error, :policy_evidence_mismatch}

          true ->
            :ok
        end

      _ ->
        {:error, :policy_evidence_missing}
    end
  end

  defp expected_pdp_matches?(e, ctx) do
    case Map.fetch(ctx, :expected_pdp) do
      :error ->
        false

      {:ok, expected_pdp} ->
        is_binary(expected_pdp) and byte_size(expected_pdp) > 0 and e.pdp === expected_pdp
    end
  end

  defp evidence_now(ctx) do
    case Map.get(ctx, :now) do
      nil -> System.os_time(:second)
      %DateTime{} = dt -> DateTime.to_unix(dt)
      now -> now
    end
  end

  defp preserve_principal(%{effect: %{principal: p}, principal: p})
       when is_binary(p) and byte_size(p) > 0 do
    if String.trim(p) == "", do: {:error, :principal_mismatch}, else: :ok
  end

  defp preserve_principal(_), do: {:error, :principal_mismatch}

  defp preserve_effect_digest(%{effect: %{digest: digest}, effect_digest: effect_digest})
       when is_binary(effect_digest) and is_binary(digest) and
              byte_size(effect_digest) == 135 and byte_size(digest) == 135 do
    if :crypto.hash_equals(effect_digest, digest) and valid_sha512_digest?(effect_digest),
      do: :ok,
      else: {:error, :effect_digest_mismatch}
  end

  defp preserve_effect_digest(_), do: {:error, :effect_digest_mismatch}

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>) when byte_size(hex) == 128,
    do: Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)

  defp valid_sha512_digest?(_), do: false

  defp current_epochs(
         %{policy_epoch: r_pe, revocation_epoch: r_re, generation: r_gen},
         %{policy_epoch: c_pe, revocation_epoch: c_re, generation: c_gen}
       )
       when is_integer(r_pe) and is_integer(c_pe) and
              is_integer(r_re) and is_integer(c_re) and
              is_integer(r_gen) and is_integer(c_gen) and
              r_pe >= 0 and r_re >= 0 and r_gen >= 0 and
              r_pe == c_pe and r_re == c_re and r_gen == c_gen,
       do: :ok

  defp current_epochs(_, _), do: {:error, :stale_fence}

  defp valid_cert_profile(%Certificate{signatures: [_ | _] = sigs, alg: cert_alg}, ctx) do
    with {:ok, profile} <- resolve_required_profile(ctx),
         :ok <- maybe_admit_alg(profile, cert_alg) do
      admit_signature_algs(profile, sigs, cert_alg)
    end
  end

  defp valid_cert_profile(_cert, _ctx), do: {:error, :malformed_certificate}

  defp resolve_required_profile(ctx) do
    case {Map.get(ctx, :required_profile), Map.get(ctx, :crypto_profile)} do
      {nil, nil} ->
        {:ok, 0x0014}

      {req, nil} ->
        validate_profile(req)

      {nil, cp} ->
        validate_profile(cp)

      {req, cp} ->
        case {validate_profile(req), validate_profile(cp)} do
          {{:ok, p}, {:ok, p}} -> {:ok, p}
          {{:ok, _}, {:ok, _}} -> {:error, {:"0xE820", {:profile_mismatch, {req, cp}}}}
          {{:error, _} = err, _} -> err
          {_, {:error, _} = err} -> err
        end
    end
  end

  defp validate_profile(p) when p in [0x0014, 0x0015], do: {:ok, p}
  defp validate_profile(p), do: {:error, {:"0xE820", {:unsupported_crypto_profile, p}}}

  defp maybe_admit_alg(_profile, nil), do: :ok
  defp maybe_admit_alg(profile, alg), do: Suite.admit(profile, alg, :admit)

  defp admit_signature_algs(profile, sigs, default_alg) do
    Enum.reduce_while(sigs, :ok, fn
      sig, :ok when is_map(sig) ->
        alg = Map.get(sig, :alg) || Map.get(sig, "alg") || default_alg

        case Suite.admit(profile, alg, :admit) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end

      _sig, :ok ->
        {:halt, {:error, :malformed_certificate}}
    end)
  end
end
