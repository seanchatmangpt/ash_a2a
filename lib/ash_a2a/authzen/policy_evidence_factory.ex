# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.PolicyEvidenceFactory do
  @moduledoc """
  Builds `AshA2A.AuthZEN.PolicyEvidence` from an observed decision, prepared effect, and
  PDP metadata via `from_decision/4`. The product is authority-free evidence of what the
  PDP said; it never substitutes for a C2 certificate.
  """

  alias AshA2A.AuthZEN.{Metadata, PolicyEvidence, Types}
  alias AshA2A.C2.PreparedEffect

  def from_decision(
        decision,
        effect,
        metadata,
        observed_at \\ nil
      )

  def from_decision(
        %Types.Decision{source: source, decision: decision_value} = decision,
        %PreparedEffect{principal: principal, digest: digest},
        %Metadata{policy_decision_point: pdp},
        observed_at
      ) do
    cond do
      not valid_https_uri?(pdp) or source !== pdp ->
        {:error, :pdp_mixup}

      not is_boolean(decision_value) ->
        {:error, :invalid_decision}

      not non_blank_binary?(principal) or not valid_sha512_digest?(digest) ->
        {:error, :invalid_effect}

      true ->
        effective_observed_at =
          case decision.observed_at do
            val when is_nil(val) or val == "" -> observed_at || System.system_time(:millisecond)
            val -> val
          end

        %PolicyEvidence{
          decision: decision_value,
          policy_decision_point: pdp,
          principal: principal,
          effect_digest: digest,
          observed_at: effective_observed_at,
          context: decision.context || %{}
        }
    end
  end

  def from_decision(_decision, _effect, _metadata, _observed_at) do
    {:error, :invalid_policy_evidence_input}
  end

  defp valid_https_uri?(url) when is_binary(url) do
    if non_blank_binary?(url) do
      case URI.new(url) do
        {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
        when is_binary(host) and host != "" ->
          true

        _ ->
          false
      end
    else
      false
    end
  end

  defp valid_https_uri?(_), do: false

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>) when byte_size(hex) == 128 do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_), do: false

  defp non_blank_binary?(value) when is_binary(value), do: String.trim(value) != ""
  defp non_blank_binary?(_), do: false
end
