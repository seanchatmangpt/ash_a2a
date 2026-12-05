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

  def admit(%AuthorityRequest{effect: %PreparedEffect{}} = request, ctx) when is_map(ctx) do
    with %PolicyEvidence{} = evidence <- Map.get(ctx, :authzen_evidence),
         expected when is_binary(expected) <- Map.get(ctx, :authzen_expected_pdp),
         true <- request.effect_digest == request.effect.digest,
         :ok <- DecisionGate.admit(evidence, request.effect, expected) do
      :ok
    else
      nil -> {:error, :missing_policy_evidence}
      false -> {:error, :effect_digest_mismatch}
      {:error, _} = error -> error
      _ -> {:error, :invalid_policy_context}
    end
  end

  def admit(_request, _ctx), do: {:error, :invalid_policy_context}

  def issue(%AuthorityRequest{} = request, ctx) when is_map(ctx) do
    case Map.get(ctx, :local_certificate_issuer) do
      issuer when is_atom(issuer) and not is_nil(issuer) ->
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
end
