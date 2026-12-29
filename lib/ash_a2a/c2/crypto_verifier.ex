# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.CryptoVerifier do
  @moduledoc """
  Primitive verification for the C2 kernel with strict `0x0014` (`cnsa2-nss`),
  `0x0015` (`eu-nato-pqc2-hybrid`), and explicit `:classical` cryptographic
  profile segregation.

  All 1-arg (`supported?/1`, `otp_atom/1`, `suite_id/1`) and 4-arg (`verify/4`)
  entry points default strictly to the `0x0014` (`cnsa2-nss`) post-quantum-only
  profile:

    * `0x0014` (`cnsa2-nss`, default, PQ-only):
      * `:ml_dsa_87` -> `"ML-DSA-87"` (`:mldsa87`)
      * Classical suites (`:es256`, `:eddsa`) are strictly segregated out of
        `0x0014` and fail closed in `verify/4,5` with
        `{:error, {:"0xE820", {:classical_alg_forbidden_in_0x0014, alg}}}`.
      * Prohibited `0x0014` algorithms — specifically `ML-DSA-65` (including
        the legacy `:ml_dsa` placeholder), `ML-DSA-44`, `ML-KEM-768` (including
        hybrid encapsulations containing `ML-KEM-768`), and stateless `SLH-DSA`
        (FIPS 205) — fail closed with
        `{:error, {:"0xE820", {:prohibited_cnsa2_nss_alg, class, alg}}}`.

    * `0x0015` (`eu-nato-pqc2-hybrid`, explicit opt-in via 2-arg / 5-arg API):
      * Admits only PQ (`:ml_dsa_87` / `"ML-DSA-87"` and `SLH-DSA-*`) and
        PQ+classical hybrid (`"ES256+<PQ>"`, `"EdDSA+<PQ>"`) signature suites
        gated by `Sa2aCrypto.Suite.admit(0x0015, ..., :verify)`.
      * Standalone classical suites (`:es256`, `:eddsa`) are excluded from
        `0x0015` and fail closed with `{:error, {:"0xE820", ...}}`.

    * `:classical` (explicit opt-in only via 2-arg / 5-arg API):
      * `:es256` -> `"ES256"` (strict X9.62 DER, OTP atom `nil`)
      * `:eddsa` -> `"EdDSA"` (OTP atom `nil`)

  Unknown profiles fail closed in `verify/5` with
  `{:error, {:"0xE820", {:unsupported_crypto_profile, profile}}}`.

  Returns `true` on a valid signature; every failure is a typed `{:error, code}`
  (`:bad_signature`, `:bad_key`, `:provider_required` when the OTP atom is absent,
  `:unsupported_algorithm`, or a `0xE820` profile/algorithm refusal) and nothing
  raises on hostile input.
  """
  alias Sa2aCrypto.{Native, Suite}

  @refusal_alg :"0xE820"

  @profile_cnsa2 0x0014
  @profile_eu_nato_hybrid 0x0015

  @suites_0x0014 %{
    :ml_dsa_87 => {"ML-DSA-87", :mldsa87},
    "ML-DSA-87" => {"ML-DSA-87", :mldsa87}
  }

  @classical_suites %{
    "ES256" => {"ES256", nil},
    "EdDSA" => {"EdDSA", nil},
    es256: {"ES256", nil},
    eddsa: {"EdDSA", nil}
  }

  @slh_suites_0x0015 [
    {:slh_dsa_sha2_128s, "SLH-DSA-SHA2-128S"},
    {:slh_dsa_sha2_128f, "SLH-DSA-SHA2-128F"},
    {:slh_dsa_sha2_192s, "SLH-DSA-SHA2-192S"},
    {:slh_dsa_sha2_192f, "SLH-DSA-SHA2-192F"},
    {:slh_dsa_sha2_256s, "SLH-DSA-SHA2-256S"},
    {:slh_dsa_sha2_256f, "SLH-DSA-SHA2-256F"},
    {:slh_dsa_shake_128s, "SLH-DSA-SHAKE-128S"},
    {:slh_dsa_shake_128f, "SLH-DSA-SHAKE-128F"},
    {:slh_dsa_shake_192s, "SLH-DSA-SHAKE-192S"},
    {:slh_dsa_shake_192f, "SLH-DSA-SHAKE-192F"},
    {:slh_dsa_shake_256s, "SLH-DSA-SHAKE-256S"},
    {:slh_dsa_shake_256f, "SLH-DSA-SHAKE-256F"}
  ]

  @pqc_suites_0x0015 [{:ml_dsa_87, "ML-DSA-87", :mldsa87}] ++
                       for({atom, id} <- @slh_suites_0x0015, do: {atom, id, atom})

  @hybrid_classical_prefixes [
    {:es256, "ES256"},
    {:eddsa, "EdDSA"}
  ]

  @pqc_entries_0x0015 Enum.flat_map(@pqc_suites_0x0015, fn {atom_key, id, otp_atom} ->
                        [{atom_key, {id, otp_atom}}, {id, {id, otp_atom}}]
                      end)

  @hybrid_entries_0x0015 (for {c_atom, c_id} <- @hybrid_classical_prefixes,
                              {p_atom, p_id, _otp} <- @pqc_suites_0x0015,
                              hybrid_id = c_id <> "+" <> p_id,
                              hybrid_atom = :"#{c_atom}_#{p_atom}",
                              entry <- [
                                {hybrid_atom, {hybrid_id, nil}},
                                {hybrid_id, {hybrid_id, nil}}
                              ] do
                            entry
                          end)

  @suites_0x0015 Map.new(@pqc_entries_0x0015 ++ @hybrid_entries_0x0015)

  @prohibited_tokens %{
    "mldsa" => :ml_dsa_65,
    "mldsa65" => :ml_dsa_65,
    "dilithium3" => :ml_dsa_65,
    "mldsa44" => :ml_dsa_44,
    "dilithium2" => :ml_dsa_44,
    "mlkem768" => :ml_kem_768,
    "kyber768" => :ml_kem_768,
    "slhdsa" => :slh_dsa,
    "sphincs" => :slh_dsa,
    "sphincs+" => :slh_dsa,
    "sphincsplus" => :slh_dsa
  }

  @doc "Returns `true` only for suites permitted under the default `0x0014` (`cnsa2-nss`, PQ-only) profile."
  def supported?(a), do: supported?(a, @profile_cnsa2)

  @doc "Returns `true` only for suites permitted under `profile` (`0x0014` PQ-only, `0x0015` `eu-nato-pqc2-hybrid`, or explicit `:classical`)."
  def supported?(a, profile) do
    match?({:ok, _}, fetch_suite(a, profile))
  end

  @doc "Real OTP `:crypto` atom behind a suite permitted under the default `0x0014` (`cnsa2-nss`) profile (`nil` otherwise)."
  def otp_atom(a), do: otp_atom(a, @profile_cnsa2)

  @doc "Real OTP `:crypto` atom behind a suite permitted under `profile` (`nil` for classical, hybrid, unsupported, or unknown profile)."
  def otp_atom(a, profile) do
    case fetch_suite(a, profile) do
      {:ok, {_, atom}} -> atom
      :error -> nil
    end
  end

  @doc "Registry suite id for a suite permitted under the default `0x0014` (`cnsa2-nss`) profile (`nil` otherwise)."
  def suite_id(a), do: suite_id(a, @profile_cnsa2)

  @doc "Registry suite id for a suite permitted under `profile` (`nil` for unsupported suites or unknown profile)."
  def suite_id(a, profile) do
    case fetch_suite(a, profile) do
      {:ok, {id, _}} -> id
      :error -> nil
    end
  end

  @doc """
  Verifies `sig` over `msg` under `pub` for `alg` under `profile`
  (defaults to `0x0014` `cnsa2-nss`, PQ-only).

  Under `0x0014` (`cnsa2-nss`, PQ-only):
    * Prohibited `0x0014` algorithms (`ML-DSA-65`, `ML-DSA-44`, `ML-KEM-768`,
      and stateless `SLH-DSA`) fail closed with
      `{:error, {:"0xE820", {:prohibited_cnsa2_nss_alg, class, alg}}}`.
    * Classical suites (`:es256`, `:eddsa`) fail closed with
      `{:error, {:"0xE820", {:classical_alg_forbidden_in_0x0014, alg}}}`.
    * Permitted suite (`:ml_dsa_87`) delegates to `Sa2aCrypto.Native.verify/4`.

  Under `0x0015` (`eu-nato-pqc2-hybrid`):
    * Permitted PQ (`:ml_dsa_87`, `SLH-DSA-*`) and PQ+classical hybrid suites
      gated by `Sa2aCrypto.Suite.admit(0x0015, ..., :verify)` delegate to
      `Sa2aCrypto.Native.verify/4`; standalone classical and excluded suites
      fail closed with `{:error, {:"0xE820", ...}}`.

  Under `:classical` (explicit opt-in only):
    * Classical suites (`:es256`, `:eddsa`) delegate to `Sa2aCrypto.Native.verify/4`.

  Any other profile fails closed with
  `{:error, {:"0xE820", {:unsupported_crypto_profile, profile}}}`.
  """
  def verify(alg, msg, sig, pub, profile \\ @profile_cnsa2)
      when is_binary(msg) and is_binary(sig) do
    do_verify(alg, msg, sig, pub, normalize_profile(profile))
  end

  defp do_verify(alg, msg, sig, pub, @profile_cnsa2) do
    case prohibited_0x0014_class(alg) do
      {:prohibited, class} ->
        {:error, {@refusal_alg, {:prohibited_cnsa2_nss_alg, class, alg}}}

      :ok ->
        if Map.has_key?(@classical_suites, alg) do
          {:error, {@refusal_alg, {:classical_alg_forbidden_in_0x0014, alg}}}
        else
          verify_admitted_suite(@profile_cnsa2, @suites_0x0014, alg, msg, sig, pub)
        end
    end
  end

  defp do_verify(alg, msg, sig, pub, @profile_eu_nato_hybrid) do
    verify_admitted_suite(@profile_eu_nato_hybrid, @suites_0x0015, alg, msg, sig, pub)
  end

  defp do_verify(alg, msg, sig, pub, :classical) do
    verify_in_suites(@classical_suites, alg, msg, sig, pub)
  end

  defp do_verify(_alg, _msg, _sig, _pub, profile) do
    {:error, {@refusal_alg, {:unsupported_crypto_profile, profile}}}
  end

  defp fetch_suite(alg, profile), do: do_fetch_suite(alg, normalize_profile(profile))

  defp do_fetch_suite(alg, @profile_cnsa2), do: Map.fetch(@suites_0x0014, alg)

  defp do_fetch_suite(alg, @profile_eu_nato_hybrid) do
    case Map.fetch(@suites_0x0015, alg) do
      {:ok, {id, _} = entry} ->
        case Suite.admit(@profile_eu_nato_hybrid, id, :verify) do
          :ok -> {:ok, entry}
          {:error, _reason} -> :error
        end

      :error ->
        :error
    end
  end

  defp do_fetch_suite(alg, :classical), do: Map.fetch(@classical_suites, alg)
  defp do_fetch_suite(_alg, _profile), do: :error

  defp normalize_profile(profile) when profile in [@profile_cnsa2, :cnsa2_nss, "cnsa2-nss"],
    do: @profile_cnsa2

  defp normalize_profile(profile)
       when profile in [@profile_eu_nato_hybrid, :eu_nato_hybrid, "eu-nato-pqc2-hybrid"],
       do: @profile_eu_nato_hybrid

  defp normalize_profile(profile), do: profile

  defp admit_candidate_id(alg) do
    case Map.fetch(@classical_suites, alg) do
      {:ok, {id, _}} ->
        id

      :error ->
        case Map.fetch(@suites_0x0015, alg) do
          {:ok, {id, _}} -> id
          :error -> alg
        end
    end
  end

  defp verify_admitted_suite(profile, suites, alg, msg, sig, pub) do
    case Map.fetch(suites, alg) do
      {:ok, {id, _}} ->
        case Suite.admit(profile, id, :verify) do
          :ok -> verify_native(id, msg, sig, pub)
          {:error, _} = refusal -> refusal
        end

      :error ->
        case Suite.admit(profile, admit_candidate_id(alg), :verify) do
          {:error, _} = refusal -> refusal
          :ok -> {:error, :unsupported_algorithm}
        end
    end
  end

  defp verify_in_suites(suites, alg, msg, sig, pub) do
    case Map.fetch(suites, alg) do
      {:ok, {id, _}} -> verify_native(id, msg, sig, pub)
      :error -> {:error, :unsupported_algorithm}
    end
  end

  defp verify_native(id, msg, sig, pub) do
    case Native.verify(id, msg, sig, pub) do
      :ok -> true
      {:error, _} = e -> e
    end
  end

  defp prohibited_0x0014_class(alg) when is_atom(alg) do
    alg |> Atom.to_string() |> classify_alg_string()
  end

  defp prohibited_0x0014_class(alg) when is_binary(alg) and byte_size(alg) <= 128 do
    classify_alg_string(alg)
  end

  defp prohibited_0x0014_class(_), do: :ok

  defp classify_alg_string(str) do
    str
    |> String.split("+")
    |> Enum.find_value(:ok, fn part ->
      part
      |> normalize_token()
      |> classify_token()
      |> case do
        {:prohibited, _} = found -> found
        :ok -> nil
      end
    end)
  end

  defp normalize_token(part) do
    part
    |> String.trim()
    |> String.downcase()
    |> String.replace(["-", "_"], "")
  end

  defp classify_token(token) do
    case Map.fetch(@prohibited_tokens, token) do
      {:ok, class} ->
        {:prohibited, class}

      :error ->
        cond do
          String.starts_with?(token, "slhdsa") or String.starts_with?(token, "sphincs") ->
            {:prohibited, :slh_dsa}

          String.contains?(token, "mlkem768") ->
            {:prohibited, :ml_kem_768}

          String.contains?(token, "mldsa65") ->
            {:prohibited, :ml_dsa_65}

          String.contains?(token, "mldsa44") ->
            {:prohibited, :ml_dsa_44}

          true ->
            :ok
        end
    end
  end
end
