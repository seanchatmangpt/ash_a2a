# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C3.SignerSet do
  @moduledoc """
  C3 signer quorum. Delegates to `Sa2aCrypto.Quorum`: a signer counts only through a
  registry-verified signature under an active, non-revoked kid, and independence is
  counted over DISTINCT `custodian_id` at the required tier (RFC-SA2A-007 E-C), never over
  a `.signer` label or a `kid`.

  Crypto standing certifies; this module counts. It never authorizes an effect.

    * `quorum/2,3` - over standings already computed per signature
      (`AshA2A.CryptoStanding`): `{:ok, %{custodians, tier, ...}} | {:error, code}`
    * `evaluate/4` - over raw envelopes plus the signed bytes and a registry view
  """
  alias Sa2aCrypto.Quorum

  @profile_cnsa2 0x0014

  @spec quorum([term()], pos_integer(), atom()) :: {:ok, map()} | {:error, atom()}
  def quorum(standings, k, min_tier \\ :i1), do: Quorum.from_standings(standings, k, min_tier)

  @spec evaluate([term()], term(), {module(), term()}, map() | keyword()) ::
          {:ok, map()} | {:error, atom()}
  def evaluate(envelopes, message, registry, policy) do
    if (is_map(policy) and not is_struct(policy)) or Keyword.keyword?(policy) do
      Quorum.evaluate(envelopes, message, registry, default_required_profile(policy))
    else
      {:error, :invalid_policy}
    end
  end

  defp default_required_profile(policy) when is_map(policy) do
    case Map.get(policy, :required_profile) do
      nil -> Map.put(policy, :required_profile, @profile_cnsa2)
      _ -> policy
    end
  end

  defp default_required_profile(policy) when is_list(policy) do
    case Keyword.get(policy, :required_profile) do
      nil -> Keyword.put(policy, :required_profile, @profile_cnsa2)
      _ -> policy
    end
  end
end
