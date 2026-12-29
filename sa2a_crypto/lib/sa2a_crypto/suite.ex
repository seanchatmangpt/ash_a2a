defmodule Sa2aCrypto.Suite do
  @moduledoc """
  Closed, versioned suite registry (RFC-SA2A-007 E-E) and CryptoProfile rules.

  Profiles are ordered `:classical < :hybrid < :pqc`. A required profile of
  `:classical` accepts anything; `:hybrid` accepts hybrid and pqc envelopes;
  `:pqc` accepts pqc only. Consequently a `:hybrid`/`:pqc` requirement refuses
  a classical-only envelope (downgrade).
  """

  @classical ["ES256", "EdDSA"]
  @mldsa %{"ML-DSA-44" => :mldsa44, "ML-DSA-65" => :mldsa65, "ML-DSA-87" => :mldsa87}
  @slh %{
    "SLH-DSA-SHA2-128S" => :slh_dsa_sha2_128s,
    "SLH-DSA-SHA2-128F" => :slh_dsa_sha2_128f,
    "SLH-DSA-SHA2-192S" => :slh_dsa_sha2_192s,
    "SLH-DSA-SHA2-192F" => :slh_dsa_sha2_192f,
    "SLH-DSA-SHA2-256S" => :slh_dsa_sha2_256s,
    "SLH-DSA-SHA2-256F" => :slh_dsa_sha2_256f,
    "SLH-DSA-SHAKE-128S" => :slh_dsa_shake_128s,
    "SLH-DSA-SHAKE-128F" => :slh_dsa_shake_128f,
    "SLH-DSA-SHAKE-192S" => :slh_dsa_shake_192s,
    "SLH-DSA-SHAKE-192F" => :slh_dsa_shake_192f,
    "SLH-DSA-SHAKE-256S" => :slh_dsa_shake_256s,
    "SLH-DSA-SHAKE-256F" => :slh_dsa_shake_256f
  }
  @pqc Map.merge(@mldsa, @slh)

  @type profile :: :classical | :hybrid | :pqc
  @type profile_id :: 0x0014 | 0x0015 | :cnsa2_nss | :eu_nato_hybrid | String.t()
  @type admission_op :: :admit | :verify
  @type refusal_0xe820 :: {:error, {:"0xE820", term()}}

  @profiles [:classical, :hybrid, :pqc]

  @cnsa2_nss_profile 0x0014
  @eu_nato_hybrid_profile 0x0015
  @cnsa2_profile_ids [@cnsa2_nss_profile, :cnsa2_nss, "cnsa2-nss", "NIST-CNSA-2.0-PQC"]
  @eu_nato_profile_ids [
    @eu_nato_hybrid_profile,
    :eu_nato_hybrid,
    "eu-nato-pqc2-hybrid",
    "EU-NATO-PQC2-HYBRID"
  ]
  @refusal_0xe820 :"0xE820"

  @cnsa2_sig_algs ["ML-DSA-87"]
  @cnsa2_stateful_verify_only_algs ["LMS", "XMSS"]
  @cnsa2_kem_algs ["ML-KEM-1024"]
  @cnsa2_digest_algs ["SHA-384", "SHA-512"]
  @cnsa2_symmetric_algs ["AES-256-GCM", "AES-256-GMAC", "HKDF-SHA-512", "HMAC-SHA-512"]
  @cnsa2_admitted_algs @cnsa2_sig_algs ++
                         @cnsa2_kem_algs ++ @cnsa2_digest_algs ++ @cnsa2_symmetric_algs
  @cnsa2_excluded_mldsa ["ML-DSA-44", "ML-DSA-65"]
  @cnsa2_excluded_mlkem ["ML-KEM-512", "ML-KEM-768"]

  @eu_nato_pqc_algs ["ML-DSA-87" | Map.keys(@slh)]
  @eu_nato_kem_algs ["ML-KEM-1024"]
  @eu_nato_digest_algs ["SHA-512", "SHA3-512"]

  @doc "Canonical numeric profile id for `cnsa2-nss` (`0x0014`)."
  @spec cnsa2_nss_profile_id() :: 0x0014
  def cnsa2_nss_profile_id, do: @cnsa2_nss_profile

  @doc "Canonical numeric profile id for `eu-nato-pqc2-hybrid` (`0x0015`)."
  @spec eu_nato_hybrid_profile_id() :: 0x0015
  def eu_nato_hybrid_profile_id, do: @eu_nato_hybrid_profile

  @doc "All algorithms unconditionally admitted under `0x0014` (`cnsa2-nss`)."
  @spec cnsa2_nss_algs() :: [String.t(), ...]
  def cnsa2_nss_algs, do: @cnsa2_admitted_algs

  @doc "Signature algorithms admitted under `0x0014` (`cnsa2-nss`)."
  @spec cnsa2_nss_sig_algs() :: [String.t(), ...]
  def cnsa2_nss_sig_algs, do: @cnsa2_sig_algs

  @doc "KEM algorithms admitted under `0x0014` (`cnsa2-nss`)."
  @spec cnsa2_nss_kem_algs() :: [String.t(), ...]
  def cnsa2_nss_kem_algs, do: @cnsa2_kem_algs

  @doc "Digest algorithms admitted under `0x0014` (`cnsa2-nss`)."
  @spec cnsa2_nss_digest_algs() :: [String.t(), ...]
  def cnsa2_nss_digest_algs, do: @cnsa2_digest_algs

  @doc "Stateful hash-based signature algorithms permitted verify-only (`0x02`) under `0x0014`."
  @spec cnsa2_nss_stateful_verify_only_algs() :: [String.t(), ...]
  def cnsa2_nss_stateful_verify_only_algs, do: @cnsa2_stateful_verify_only_algs

  @doc "Algorithms admitted under the separated `0x0015` (`eu-nato-pqc2-hybrid`) profile."
  @spec eu_nato_hybrid_algs() :: [String.t(), ...]
  def eu_nato_hybrid_algs do
    hybrids = for c <- @classical, p <- @eu_nato_pqc_algs, do: c <> "+" <> p
    @eu_nato_pqc_algs ++ hybrids ++ @eu_nato_kem_algs ++ @eu_nato_digest_algs ++ @cnsa2_symmetric_algs
  end

  @doc """
  Enforces profile-isolated admission for `0x0014` (`cnsa2-nss`) and `0x0015`
  (`eu-nato-pqc2-hybrid`), failing closed with `{:error, {:\"0xE820\", detail}}`.
  """
  @spec admit(profile_id(), term(), admission_op()) :: :ok | refusal_0xe820()
  def admit(profile, alg, op \\ :admit)

  def admit(profile, alg, op) when profile in @cnsa2_profile_ids do
    admit_cnsa2(alg, op)
  end

  def admit(profile, alg, op)
      when profile in @eu_nato_profile_ids and op in [:admit, :verify] do
    admit_eu_nato_hybrid(alg)
  end

  def admit(profile, _alg, _op) do
    {:error, {@refusal_0xe820, {:unsupported_crypto_profile, profile}}}
  end

  @doc """
  Fail-closed `0x0014` (`cnsa2-nss`) admission gate.

  Admits `ML-DSA-87`, `ML-KEM-1024`, `SHA-512`, `AES-256-GCM`/`AES-256-GMAC`,
  `HKDF-SHA-512`, and `HMAC-SHA-512` (plus stateful `LMS`/`XMSS` when `op == :verify`).
  Excludes `ML-DSA-65`, `ML-DSA-44`, all stateless `SLH-DSA-*`, `ML-KEM-768`, and
  classical/hybrid suites with `{:error, {:\"0xE820\", detail}}`.
  """
  @spec admit_cnsa2(term(), admission_op()) :: :ok | refusal_0xe820()
  def admit_cnsa2(alg, op \\ :admit)

  def admit_cnsa2(alg, op) when alg in @cnsa2_admitted_algs and op in [:admit, :verify], do: :ok

  def admit_cnsa2(alg, :verify) when alg in @cnsa2_stateful_verify_only_algs, do: :ok

  def admit_cnsa2(alg, _op) when alg in @cnsa2_stateful_verify_only_algs do
    {:error, {@refusal_0xe820, {:stateful_verify_only, alg}}}
  end

  def admit_cnsa2(alg, _op) when alg in @cnsa2_excluded_mldsa do
    {:error, {@refusal_0xe820, {:excluded_cnsa2_sig, alg}}}
  end

  def admit_cnsa2(alg, _op) when alg in @cnsa2_excluded_mlkem do
    {:error, {@refusal_0xe820, {:excluded_cnsa2_kem, alg}}}
  end

  def admit_cnsa2(alg, _op) when alg in @classical do
    {:error, {@refusal_0xe820, {:classical_alg_forbidden, alg}}}
  end

  def admit_cnsa2(alg, _op) when is_binary(alg) do
    cond do
      Map.has_key?(@slh, alg) or String.starts_with?(alg, "SLH-DSA") ->
        {:error, {@refusal_0xe820, {:stateless_slh_dsa_forbidden, alg}}}

      match?({:ok, _}, hybrid_parts(alg)) or String.contains?(alg, "+") ->
        {:error, {@refusal_0xe820, {:hybrid_alg_forbidden_in_0x0014, alg}}}

      true ->
        {:error, {@refusal_0xe820, {:unsupported_cnsa2_alg, alg}}}
    end
  end

  def admit_cnsa2(alg, _op) do
    {:error, {@refusal_0xe820, {:unsupported_cnsa2_alg, alg}}}
  end

  @doc "Boolean predicate for unconditional `0x0014` (`cnsa2-nss`) admission."
  @spec cnsa2_admitted?(term()) :: boolean()
  def cnsa2_admitted?(alg), do: admit_cnsa2(alg) == :ok

  @doc """
  Fail-closed `0x0015` (`eu-nato-pqc2-hybrid`) admission gate, strictly separated
  from `0x0014` (`cnsa2-nss`).
  """
  @spec admit_eu_nato_hybrid(term()) :: :ok | refusal_0xe820()
  def admit_eu_nato_hybrid(alg)
      when alg in @eu_nato_pqc_algs or alg in @eu_nato_kem_algs or alg in @eu_nato_digest_algs or
             alg in @cnsa2_symmetric_algs do
    :ok
  end

  def admit_eu_nato_hybrid(alg) when is_binary(alg) do
    case hybrid_parts(alg) do
      {:ok, {_classical, pqc}} when pqc in @eu_nato_pqc_algs ->
        :ok

      {:ok, {_classical, _pqc}} ->
        {:error, {@refusal_0xe820, {:excluded_eu_nato_alg, alg}}}

      :error ->
        {:error, {@refusal_0xe820, {:unsupported_eu_nato_alg, alg}}}
    end
  end

  def admit_eu_nato_hybrid(alg) do
    {:error, {@refusal_0xe820, {:unsupported_eu_nato_alg, alg}}}
  end

  @doc "OTP `:crypto` atom for a PQ suite id."
  @spec pq_atom(String.t()) :: atom() | nil
  def pq_atom(alg), do: Map.get(@pqc, alg)

  @doc "Classical suite ids."
  def classical_algs, do: @classical

  @doc "PQ suite ids."
  def pqc_algs, do: Map.keys(@pqc)

  @doc "Splits a hybrid id `\"ES256+ML-DSA-65\"` into `{classical, pqc}`."
  @spec hybrid_parts(String.t()) :: {:ok, {String.t(), String.t()}} | :error
  def hybrid_parts(alg) when is_binary(alg) do
    case String.split(alg, "+") do
      [c, p] when c in @classical ->
        if Map.has_key?(@pqc, p), do: {:ok, {c, p}}, else: :error

      _ ->
        :error
    end
  end

  def hybrid_parts(_), do: :error

  @doc "Profile a registered suite belongs to, or `nil` if unregistered."
  @spec profile_of(term()) :: profile() | nil
  def profile_of(alg) when alg in @classical, do: :classical
  def profile_of(alg) when alg in @cnsa2_stateful_verify_only_algs, do: :pqc

  def profile_of(alg) when is_binary(alg) do
    cond do
      Map.has_key?(@pqc, alg) -> :pqc
      match?({:ok, _}, hybrid_parts(alg)) -> :hybrid
      true -> nil
    end
  end

  def profile_of(_), do: nil

  @spec profiles() :: [profile()]
  def profiles, do: @profiles

  @doc "Does an envelope of profile `have` satisfy a requirement of `required`?"
  @spec satisfies?(profile() | profile_id(), profile() | profile_id()) :: boolean()
  def satisfies?(have, required) when have in @profiles and required in @profiles do
    rank(have) >= rank(required)
  end

  def satisfies?(have, required) when required in @cnsa2_profile_ids do
    have == :pqc or have in @cnsa2_profile_ids
  end

  def satisfies?(have, required) when required in @eu_nato_profile_ids do
    have in [:hybrid, :pqc] or have in @eu_nato_profile_ids
  end

  def satisfies?(have, required) when have in @cnsa2_profile_ids and required in @profiles do
    rank(:pqc) >= rank(required)
  end

  def satisfies?(have, required) when have in @eu_nato_profile_ids and required in @profiles do
    rank(:hybrid) >= rank(required)
  end

  def satisfies?(_, _), do: false

  defp rank(:classical), do: 0
  defp rank(:hybrid), do: 1
  defp rank(:pqc), do: 2
end
