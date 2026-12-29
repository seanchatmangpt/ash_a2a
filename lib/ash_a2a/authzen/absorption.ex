# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.Absorption do
  @moduledoc """
  End-to-end absorption of an external AuthZEN evaluation by `authorize/5`: binds the
  PDP to an attested SPIFFE identity, projects the effect, evaluates, and admits the
  resulting evidence below SA2A authority through `AshA2A.C2.AuthorityService`. A PDP
  allow never substitutes for a C2 certificate and never confers DO (actuation) authority.
  """

  alias AshA2A.AuthZEN.{
    AuthorityPolicy,
    Client,
    Metadata,
    PolicyEvidence,
    PolicyEvidenceFactory,
    Projection,
    Receipt
  }

  alias AshA2A.C2.{AuthorityRequest, AuthorityResponse, AuthorityService}
  alias AshA2A.C2.PolicyEvidence, as: C2PolicyEvidence
  alias AshA2A.SPIFFE.{AttestedIdentity, PDPBinding}

  @spec authorize(
          %AuthorityRequest{},
          %Client{},
          %AttestedIdentity{},
          %PDPBinding{},
          map()
        ) ::
          {:ok, %AuthorityResponse{}, %Receipt{}}
          | {:error, {:authority_refused, term(), %Receipt{}} | term()}
  def authorize(
        %AuthorityRequest{} = request,
        %Client{} = client,
        %AttestedIdentity{} = attested,
        %PDPBinding{} = binding,
        ctx
      )
      when is_map(ctx) do
    with :ok <- PDPBinding.admit(client.metadata, attested, binding),
         :ok <- verify_expected_pdp(ctx, client.metadata.policy_decision_point),
         {:ok, projected} <-
           Projection.from_effect(request.effect, Map.get(ctx, :authzen_context, %{})),
         {:ok, decision} <- Client.evaluate(client, projected),
         %PolicyEvidence{} = evidence <-
           PolicyEvidenceFactory.from_decision(decision, request.effect, client.metadata),
         {:ok, receipt} <- Receipt.build(projected, evidence),
         {:ok, c2_evidence} <-
           C2PolicyEvidence.from_response(
             request,
             %{"decision" => decision.decision},
             client.metadata.policy_decision_point,
             pdp_metadata(client.metadata)
           ),
         :ok <- ensure_allow(c2_evidence, receipt),
         authority_ctx <-
           ctx
           |> Map.put(:authzen_evidence, evidence)
           |> Map.put(:policy_evidence, c2_evidence)
           |> Map.put(:policy_evidence_required, true)
           |> put_if_nil(:authzen_expected_pdp, client.metadata.policy_decision_point)
           |> put_if_nil(:expected_pdp, client.metadata.policy_decision_point),
         {:ok, response} <-
           AuthorityService.authorize(AuthorityPolicy, request, authority_ctx) do
      case response do
        %AuthorityResponse{decision: :admit} ->
          {:ok, response, receipt}

        %AuthorityResponse{decision: :refuse, reason: reason} ->
          {:error, {:authority_refused, reason, receipt}}

        _ ->
          {:error, {:authority_refused, :invalid_authority_response, receipt}}
      end
    end
  end

  def authorize(_request, _client, _attested, _binding, _ctx),
    do: {:error, :invalid_absorption_input}

  defp verify_expected_pdp(ctx, expected_pdp) do
    Enum.reduce_while([:expected_pdp, :authzen_expected_pdp], :ok, fn key, :ok ->
      case Map.get(ctx, key) do
        nil -> {:cont, :ok}
        value when value === expected_pdp -> {:cont, :ok}
        _mismatch -> {:halt, {:error, :pdp_mixup}}
      end
    end)
  end

  defp put_if_nil(map, key, value) do
    case Map.get(map, key) do
      nil -> Map.put(map, key, value)
      _existing -> map
    end
  end

  defp ensure_allow(%C2PolicyEvidence{decision: :allow}, _receipt), do: :ok
  defp ensure_allow(_evidence, receipt), do: {:error, {:authority_refused, :denied, receipt}}

  defp pdp_metadata(%Metadata{} = metadata) do
    base = %{
      "policy_decision_point" => metadata.policy_decision_point,
      "access_evaluation_endpoint" => metadata.access_evaluation_endpoint
    }

    optional_endpoints =
      [
        {"access_evaluations_endpoint", metadata.access_evaluations_endpoint},
        {"search_subject_endpoint", metadata.search_subject_endpoint},
        {"search_resource_endpoint", metadata.search_resource_endpoint},
        {"search_action_endpoint", metadata.search_action_endpoint}
      ]
      |> Enum.reduce(%{}, fn
        {_key, nil}, acc -> acc
        {key, value}, acc -> Map.put(acc, key, value)
      end)

    extensions = if is_map(metadata.extensions), do: metadata.extensions, else: %{}

    extensions
    |> Map.merge(optional_endpoints)
    |> Map.merge(base)
  end
end
