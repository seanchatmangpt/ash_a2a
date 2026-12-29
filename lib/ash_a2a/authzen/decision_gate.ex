# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.DecisionGate do
  @moduledoc """
  Re-checks observed AuthZEN policy evidence against a `AshA2A.C2.PreparedEffect` in
  `admit/3`: allow, expected PDP, effect digest, and principal must all hold. A PDP
  allow is evidence only and never substitutes for admission.

  ## Delegation-aware admission (FR-01.4)

  `admit_delegated/4` is a strictly-additive extension: it is `admit/3`, and
  additionally requires a non-nil delegation chain (`AshA2A.AuthZEN.Monotonic`
  struct) and requires the effect's capability to lie inside the chain's
  effective (narrowed) set. An expansion attempt refuses with the typed
  `AshA2A.AuthZEN.Monotonic.Refusal` receipt
  (`:refused_non_monotonic_grant`) before any downstream dispatch; `nil` or
  invalid chain arguments fail closed with `{:error, :invalid_delegation_chain}`.
  The existing `admit/3` clauses are untouched for non-delegated admission.
  """

  alias AshA2A.AuthZEN.PolicyEvidence
  alias AshA2A.C2.PreparedEffect

  @doc """
  Admits `evidence` against `effect` and `expected_pdp`. Fails closed: a missing
  (`nil`) or blank expected PDP, effect digest, or principal never matches a
  missing or blank value on the evidence side (`nil == nil` or `"" == ""` is not
  a binding).
  """
  @spec admit(%PolicyEvidence{}, %PreparedEffect{}, term()) ::
          :ok | {:error, :denied | :pdp_mixup | :effect_digest_mismatch | :principal_mismatch}
  def admit(%PolicyEvidence{} = evidence, %PreparedEffect{} = effect, expected_pdp) do
    cond do
      evidence.decision != true ->
        {:error, :denied}

      not is_binary(expected_pdp) or blank?(expected_pdp) or
          not valid_https_uri?(expected_pdp) or
          evidence.policy_decision_point != expected_pdp ->
        {:error, :pdp_mixup}

      not valid_sha512_digest?(effect.digest) or
          evidence.effect_digest != effect.digest ->
        {:error, :effect_digest_mismatch}

      not is_binary(effect.principal) or blank?(effect.principal) or
          evidence.principal != effect.principal ->
        {:error, :principal_mismatch}

      true ->
        :ok
    end
  end

  def admit(_evidence, _effect, _expected_pdp), do: {:error, :denied}

  @doc """
  Delegation-aware admission (FR-01.4): `admit/3`, plus a monotonic-narrowing
  check of the effect's capability against the required non-nil delegation
  `chain` (`%AshA2A.AuthZEN.Monotonic{}`).

  Refuses in gate order: first every `admit/3` condition, then -- only after
  the evidence binds the exact effect -- the chain check, so a refused
  capability surfaces as the typed
  `{:error, %AshA2A.AuthZEN.Monotonic.Refusal{}}` receipt with code
  `:refused_non_monotonic_grant` and zero downstream dispatch. Missing (`nil`)
  or non-`Monotonic` chain arguments fail closed with
  `{:error, :invalid_delegation_chain}`.
  """
  @spec admit_delegated(%PolicyEvidence{}, %PreparedEffect{}, term(), term()) ::
          :ok
          | {:error,
             :denied
             | :pdp_mixup
             | :effect_digest_mismatch
             | :principal_mismatch
             | :invalid_delegation_chain
             | AshA2A.AuthZEN.Monotonic.Refusal.t()}
  def admit_delegated(evidence, effect, expected_pdp, %AshA2A.AuthZEN.Monotonic{} = chain) do
    with :ok <- admit(evidence, effect, expected_pdp) do
      AshA2A.AuthZEN.Monotonic.authorize(chain, effect.capability)
    end
  end

  def admit_delegated(_evidence, _effect, _expected_pdp, _invalid_chain) do
    {:error, :invalid_delegation_chain}
  end

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>) when byte_size(hex) == 128 do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_), do: false

  defp valid_https_uri?(url) when is_binary(url) do
    if url == String.trim(url) do
      case URI.new(url) do
        {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil}}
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

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: true
end
