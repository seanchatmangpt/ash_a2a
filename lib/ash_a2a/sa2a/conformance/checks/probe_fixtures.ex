# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SA2A.Conformance.Checks.ProbeFixtures do
  @moduledoc """
  Real cryptographic fixtures for the C2/C3 probes: real ML-DSA-87 (`0x0014`
  `cnsa2-nss` default) and optional `EdDSA+ML-DSA-87` hybrid (`0x0015`) keys,
  real `Sa2aCrypto` registry records and views, real signatures over the RFC-007
  domain-separated approval message (`AshA2A.CryptoStanding.signed_message/1`).
  The oracle for validity is `:crypto.sign/4`, independent of the verifier under
  probe. `Sa2aCrypto` is reached through runtime `apply`/`struct` so this
  module compiles even if that project is absent (the probe then fails closed).
  """

  alias AshA2A.C2.{Certificate, PreparedEffect}

  @now 1_800_000_000
  @audience "actuator:conformance-probe"
  @principal "conformance-probe-principal"

  def now, do: @now
  def audience, do: @audience
  def principal, do: @principal

  @spec available?() :: boolean()
  def available? do
    Enum.all?(
      [Sa2aCrypto, Sa2aCrypto.KeyRecord, Sa2aCrypto.KeyRef, Sa2aCrypto.Registry.Static],
      &Code.ensure_loaded?/1
    )
  end

  @doc """
  A real ML-DSA-87 (default, `0x0014`) or `EdDSA+ML-DSA-87` (`0x0015`) signer
  registered under `custodian`.
  """
  def signer(custodian, opts \\ []) do
    alg = Keyword.get(opts, :alg, "ML-DSA-87")
    default_profile = if(alg == "EdDSA+ML-DSA-87", do: 0x0015, else: 0x0014)
    profile = Keyword.get(opts, :profile, default_profile)
    {pub, priv} = keypair(alg)
    kid = apply(Sa2aCrypto.KeyRef, :kid!, [alg, pub, [profile: profile]])

    rec =
      struct(
        Sa2aCrypto.KeyRecord,
        Keyword.merge(
          [
            kid: kid,
            alg: alg,
            public_key: pub,
            custodian_id: custodian,
            custody_tier: :i2,
            state: :active,
            revocation_epoch: 0
          ],
          Keyword.get(opts, :record, [])
        )
      )

    %{kid: kid, alg: alg, priv: priv, pub: pub, rec: rec}
  end

  defp keypair("ML-DSA-87"), do: :crypto.generate_key(:mldsa87, [])

  defp keypair("EdDSA+ML-DSA-87") do
    {cpub, cpriv} = :crypto.generate_key(:eddsa, :ed25519)
    {ppub, ppriv} = :crypto.generate_key(:mldsa87, [])
    {{cpub, ppub}, {cpriv, ppriv}}
  end

  defp keypair(alg) do
    raise ArgumentError, "unsupported probe fixture signer algorithm: #{inspect(alg)}"
  end

  def effect(payload \\ %{n: 1}),
    do: PreparedEffect.new(@principal, "conformance-cap", "subject", payload)

  def registry(signers),
    do: apply(Sa2aCrypto.Registry.Static, :view, [Enum.map(signers, & &1.rec)])

  def fields(effect, signer, over \\ %{}) do
    Map.merge(
      %{
        "v" => 1,
        "alg" => signer.alg,
        "kid" => signer.kid,
        "effect_digest" => effect.digest,
        "principal" => effect.principal,
        "policy_epoch" => 5,
        "revocation_epoch" => 2,
        "generation" => 9,
        "nonce" => "n-#{signer.kid}",
        "not_before" => @now - 10,
        "expires" => @now + 100,
        "audience" => @audience
      },
      over
    )
  end

  @doc "A real signature entry over the approval message (oracle: `:crypto.sign`)."
  def sign(effect, signer, over \\ %{}) do
    {:ok, bytes} = AshA2A.CryptoStanding.signed_message(fields(effect, signer, over))

    %{
      signer: signer.kid,
      kid: signer.kid,
      alg: signer.alg,
      nonce: "n-#{signer.kid}",
      signature: raw_sign(signer.alg, bytes, signer.priv)
    }
  end

  defp raw_sign("ML-DSA-87", bytes, priv), do: :crypto.sign(:mldsa87, :none, bytes, priv)

  defp raw_sign("EdDSA+ML-DSA-87", bytes, {cpriv, ppriv}) do
    csig = :crypto.sign(:eddsa, :none, bytes, [cpriv, :ed25519])
    psig = :crypto.sign(:mldsa87, :none, bytes, ppriv)
    <<byte_size(csig)::32, csig::binary, psig::binary>>
  end

  def certificate(effect, sigs) do
    struct!(Certificate, %{
      effect_digest: effect.digest,
      principal: effect.principal,
      policy_epoch: 5,
      revocation_epoch: 2,
      generation: 9,
      signatures: sigs,
      version: 1,
      nonce: "probe-cert-nonce",
      threshold: 1,
      not_before_ms: (@now - 10) * 1000,
      expires_at_ms: (@now + 100) * 1000,
      audience: @audience
    })
  end

  def verify_ctx(signers, opts \\ []) do
    if not is_list(signers) or signers == [] or
         not Enum.all?(signers, &(is_map(&1) and Map.has_key?(&1, :rec))) do
      raise ArgumentError, "verify_ctx/2 requires a non-empty list of signer fixtures"
    end

    %{
      policy_epoch: 5,
      revocation_epoch: 2,
      generation: 9,
      principal: @principal,
      registry: registry(signers),
      audience: @audience,
      now: @now,
      required_profile: Keyword.get(opts, :required_profile, 0x0014)
    }
  end
end
