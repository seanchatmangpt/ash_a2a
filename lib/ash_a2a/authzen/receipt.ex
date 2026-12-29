# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.Receipt do
  @moduledoc """
  Receipt of one observed AuthZEN evaluation, built by `build/2` with request digest,
  effect digest, PDP, and decision. Authority is fixed at `:none` and consequence at
  `:evidence_only`; it records evidence and confers no authority.
  """

  alias AshA2A.AuthZEN.{PolicyEvidence, Types, Wire}
  alias AshA2A.Identity.Canonical

  @enforce_keys [:request_digest, :effect_digest, :policy_decision_point, :decision, :observed_at]
  defstruct @enforce_keys ++ [authority: :none, consequence: :evidence_only]

  @spec build(term(), term()) :: {:ok, %__MODULE__{}} | {:error, atom()}
  def build(request, evidence) do
    cond do
      not valid_request?(request) ->
        {:error, :invalid_request}

      not valid_evidence?(evidence) ->
        {:error, :invalid_evidence}

      true ->
        with {:ok, bytes} <- Canonical.encode(Wire.request(request)) do
          digest = "sha512:" <> Base.encode16(:crypto.hash(:sha512, bytes), case: :lower)

          {:ok,
           %__MODULE__{
             request_digest: digest,
             effect_digest: evidence.effect_digest,
             policy_decision_point: evidence.policy_decision_point,
             decision: evidence.decision,
             observed_at: evidence.observed_at
           }}
        end
    end
  end

  defp valid_request?(%Types.Request{
         subject: subject,
         action: action,
         resource: resource,
         context: context
       }) do
    valid_entity?(subject) and valid_action?(action) and valid_entity?(resource) and
      plain_map_or_nil?(context)
  end

  defp valid_request?(_), do: false

  defp valid_entity?(%Types.Entity{type: type, id: id, properties: props}) do
    is_binary(type) and is_binary(id) and plain_map_or_nil?(props)
  end

  defp valid_entity?(_), do: false

  defp valid_action?(%Types.Action{name: name, properties: props}) do
    is_binary(name) and plain_map_or_nil?(props)
  end

  defp valid_action?(_), do: false

  defp valid_evidence?(%PolicyEvidence{
         effect_digest: effect_digest,
         policy_decision_point: pdp,
         decision: decision,
         observed_at: observed_at
       }) do
    valid_sha512_digest?(effect_digest) and
      is_binary(pdp) and byte_size(pdp) > 0 and
      is_boolean(decision) and
      not is_nil(observed_at)
  end

  defp valid_evidence?(_), do: false

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>) when byte_size(hex) == 128 do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_), do: false

  defp plain_map_or_nil?(nil), do: true
  defp plain_map_or_nil?(term), do: is_map(term) and not is_struct(term)
end
