# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.AuthorityPolicy do
  @moduledoc """
  Authority policy admitting an `AshA2A.C2.AuthorityRequest` in `admit/2` only when
  digest-consistent AuthZEN evidence from the expected PDP passes `admit/3` of
  `AshA2A.AuthZEN.DecisionGate`; `issue/2` still delegates to the local certificate
  issuer. A PDP allow never substitutes for the certificate.
  """

  alias AshA2A.AuthZEN.{DecisionGate, PolicyEvidence}
  alias AshA2A.C2.{AuthorityRequest, PreparedEffect}

  def admit(%AuthorityRequest{effect: %PreparedEffect{}} = request, ctx)
      when is_map(ctx) and not is_struct(ctx) do
    with {:ok, evidence} <- fetch_evidence(ctx),
         {:ok, expected} <- fetch_expected_pdp(ctx),
         :ok <- check_effect_digest(request),
         :ok <- DecisionGate.admit(evidence, request.effect, expected) do
      :ok
    else
      {:error, :missing_policy_evidence} = error -> error
      {:error, :invalid_policy_context} = error -> error
      {:error, :effect_digest_mismatch} = error -> error
      {:error, :denied} = error -> error
      {:error, :pdp_mixup} = error -> error
      {:error, :principal_mismatch} = error -> error
    end
  end

  def admit(_request, _ctx), do: {:error, :invalid_policy_context}

  def issue(%AuthorityRequest{} = request, ctx) when is_map(ctx) and not is_struct(ctx) do
    case Map.get(ctx, :local_certificate_issuer) do
      issuer when is_atom(issuer) and not is_nil(issuer) and not is_boolean(issuer) ->
        if Code.ensure_loaded?(issuer) and function_exported?(issuer, :issue, 2) do
          issuer.issue(request, ctx)
        else
          {:error, :missing_local_certificate_issuer}
        end

      _ ->
        {:error, :missing_local_certificate_issuer}
    end
  end

  def issue(_request, _ctx), do: {:error, :missing_local_certificate_issuer}

  defp fetch_evidence(ctx) do
    fetch_context_value(ctx, :authzen_evidence, fn
      %PolicyEvidence{} = evidence -> {:ok, evidence}
      _invalid -> {:error, :invalid_policy_context}
    end)
  end

  defp fetch_expected_pdp(ctx) do
    fetch_context_value(ctx, :authzen_expected_pdp, fn
      expected when is_binary(expected) ->
        validate_expected_pdp_uri(expected)

      _invalid ->
        {:error, :invalid_policy_context}
    end)
  end

  defp validate_expected_pdp_uri(url) do
    case {url == String.trim(url), URI.new(url)} do
      {true, {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil}}}
      when is_binary(host) and host != "" ->
        {:ok, url}

      _invalid ->
        {:error, :invalid_policy_context}
    end
  end

  defp fetch_context_value(ctx, key, validator) do
    case Map.get(ctx, key) do
      nil -> {:error, :missing_policy_evidence}
      value -> validator.(value)
    end
  end

  defp check_effect_digest(%AuthorityRequest{
         effect_digest: digest,
         effect: %PreparedEffect{digest: digest}
       })
       when is_binary(digest) and byte_size(digest) == 135 do
    if valid_sha512_digest?(digest) do
      :ok
    else
      {:error, :effect_digest_mismatch}
    end
  end

  defp check_effect_digest(%AuthorityRequest{}), do: {:error, :effect_digest_mismatch}

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>) when byte_size(hex) == 128 do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_other), do: false
end
