defmodule Sa2aCrypto.KeyRef do
  @moduledoc """
  Key identity: `kid` = base64url (no padding) of the first 16 bytes of
  `sha256(SPKI DER)`. ES256/EdDSA/ML-DSA/SLH-DSA use their standard SPKI; hybrid keys
  hash the concatenation of both component SPKIs.

  When scoped to the `0x0014` (`cnsa2-nss`) profile (the default for `validate_profile/2`),
  algorithms are gated via `Sa2aCrypto.Suite.admit_cnsa2(alg, :verify)`: `ML-DSA-44`, `ES256`,
  `EdDSA`, hybrid suites (such as `ES256+ML-DSA-87`), `ML-DSA-65`, `ML-KEM-768`, and
  stateless `SLH-DSA-*` are refused fail-closed with `{:error, {:"0xE820", detail}}`.
  """
  alias Sa2aCrypto.Suite

  @refusal_alg :"0xE820"
  @cnsa2_nss_profile 0x0014
  @profile_keys [:profile, :profile_id, :crypto_profile]
  @string_profile_keys ["profile", "profile_id", "crypto_profile"]

  @type refusal :: {:error, {:"0xE820", term()}}

  @p256_prefix Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @ed_prefix Base.decode16!("302A300506032B6570032100")

  @oids %{
    "ML-DSA-44" => [2, 16, 840, 1, 101, 3, 4, 3, 17],
    "ML-DSA-65" => [2, 16, 840, 1, 101, 3, 4, 3, 18],
    "ML-DSA-87" => [2, 16, 840, 1, 101, 3, 4, 3, 19],
    "SLH-DSA-SHA2-128S" => [2, 16, 840, 1, 101, 3, 4, 3, 20],
    "SLH-DSA-SHA2-128F" => [2, 16, 840, 1, 101, 3, 4, 3, 21],
    "SLH-DSA-SHA2-192S" => [2, 16, 840, 1, 101, 3, 4, 3, 22],
    "SLH-DSA-SHA2-192F" => [2, 16, 840, 1, 101, 3, 4, 3, 23],
    "SLH-DSA-SHA2-256S" => [2, 16, 840, 1, 101, 3, 4, 3, 24],
    "SLH-DSA-SHA2-256F" => [2, 16, 840, 1, 101, 3, 4, 3, 25],
    "SLH-DSA-SHAKE-128S" => [2, 16, 840, 1, 101, 3, 4, 3, 26],
    "SLH-DSA-SHAKE-128F" => [2, 16, 840, 1, 101, 3, 4, 3, 27],
    "SLH-DSA-SHAKE-192S" => [2, 16, 840, 1, 101, 3, 4, 3, 28],
    "SLH-DSA-SHAKE-192F" => [2, 16, 840, 1, 101, 3, 4, 3, 29],
    "SLH-DSA-SHAKE-256S" => [2, 16, 840, 1, 101, 3, 4, 3, 30],
    "SLH-DSA-SHAKE-256F" => [2, 16, 840, 1, 101, 3, 4, 3, 31]
  }

  @pk_sizes %{
    "ML-DSA-44" => 1312,
    "ML-DSA-65" => 1952,
    "ML-DSA-87" => 2592,
    "SLH-DSA-SHA2-128S" => 32,
    "SLH-DSA-SHA2-128F" => 32,
    "SLH-DSA-SHA2-192S" => 48,
    "SLH-DSA-SHA2-192F" => 48,
    "SLH-DSA-SHA2-256S" => 64,
    "SLH-DSA-SHA2-256F" => 64,
    "SLH-DSA-SHAKE-128S" => 32,
    "SLH-DSA-SHAKE-128F" => 32,
    "SLH-DSA-SHAKE-192S" => 48,
    "SLH-DSA-SHAKE-192F" => 48,
    "SLH-DSA-SHAKE-256S" => 64,
    "SLH-DSA-SHAKE-256F" => 64
  }

  @doc """
  Validates an algorithm against a key-reference profile (defaulting to `0x0014`).

  When `:profile` is omitted (`nil`, `[]`, or a map/list without a profile key),
  enforces `0x0014` (`cnsa2-nss`) by delegating to `Suite.admit_cnsa2(alg, :verify)`,
  refusing `ML-DSA-44`, `ES256`, `EdDSA`, `ES256+ML-DSA-87`, `ML-DSA-65`,
  `ML-KEM-768`, and stateless `SLH-DSA-*` with `{:error, {:"0xE820", detail}}`.
  """
  @spec validate_profile(term(), term()) :: :ok | refusal()
  def validate_profile(alg, profile_or_opts \\ @cnsa2_nss_profile) do
    profile = extract_profile(profile_or_opts)

    cond do
      cnsa2_nss_profile?(profile) ->
        Suite.admit_cnsa2(alg, :verify)

      eu_nato_hybrid_profile?(profile) ->
        Suite.admit_eu_nato_hybrid(alg)

      profile in [:classical, :hybrid, :pqc] ->
        if Suite.profile_of(alg) == profile do
          :ok
        else
          {:error, {@refusal_alg, {:profile_alg_mismatch, profile, alg}}}
        end

      true ->
        {:error, {@refusal_alg, {:unsupported_crypto_profile, profile}}}
    end
  end

  @spec spki(term(), term(), term()) :: {:ok, binary()} | :error | refusal()
  def spki(alg, pub, opts \\ [])

  def spki({alg, profile}, pub, []), do: spki(alg, pub, profile)

  def spki(alg, pub, opts) do
    with :ok <- validate_profile(alg, opts) do
      encode_spki(alg, pub)
    end
  end

  @spec spki(map()) :: {:ok, binary()} | :error | refusal()
  def spki(%{alg: alg, public_key: pub} = key_ref), do: spki(alg, pub, key_ref)
  def spki(%{"alg" => alg, "public_key" => pub} = key_ref), do: spki(alg, pub, key_ref)
  def spki(_), do: :error

  defp encode_spki("ES256", <<4, _::binary-size(64)>> = pub), do: {:ok, @p256_prefix <> pub}
  defp encode_spki("EdDSA", <<_::binary-size(32)>> = pub), do: {:ok, @ed_prefix <> pub}

  defp encode_spki(alg, pub) when is_binary(alg) and is_binary(pub) do
    with {:ok, oid} <- Map.fetch(@oids, alg),
         true <- valid_pq_pk_size?(alg, pub) do
      algid = der(0x30, der(0x06, oid_body(oid)))
      {:ok, der(0x30, algid <> der(0x03, <<0>> <> pub))}
    else
      :error -> :error
      false -> :error
    end
  end

  defp encode_spki(alg, {cpub, ppub}) when is_binary(alg) do
    with {:ok, {c, p}} <- Suite.hybrid_parts(alg),
         {:ok, cs} <- encode_spki(c, cpub),
         {:ok, ps} <- encode_spki(p, ppub) do
      {:ok, cs <> ps}
    else
      :error -> :error
    end
  end

  defp encode_spki(_, _), do: :error

  @spec kid(term(), term(), term()) :: {:ok, String.t()} | :error | refusal()
  def kid(alg, pub, opts \\ [])

  def kid({alg, profile}, pub, []), do: kid(alg, pub, profile)

  def kid(alg, pub, opts) do
    with :ok <- validate_profile(alg, opts),
         {:ok, spki_der} <- spki(alg, pub, opts) do
      <<h::binary-size(16), _::binary>> = :crypto.hash(:sha256, spki_der)
      {:ok, Base.url_encode64(h, padding: false)}
    end
  end

  @spec kid(map()) :: {:ok, String.t()} | :error | refusal()
  def kid(%{alg: alg, public_key: pub} = key_ref), do: kid(alg, pub, key_ref)
  def kid(%{"alg" => alg, "public_key" => pub} = key_ref), do: kid(alg, pub, key_ref)
  def kid(_), do: :error

  @doc "`kid/2` / `kid/3` that raises on unsupported or refused input (test/enrolment convenience)."
  @spec kid!(term(), term(), term()) :: String.t()
  def kid!(alg, pub, opts \\ []) do
    {:ok, k} = kid(alg, pub, opts)
    k
  end

  defp valid_pq_pk_size?(alg, pub) do
    case Map.fetch(@pk_sizes, alg) do
      {:ok, expected_size} -> byte_size(pub) == expected_size
      :error -> byte_size(pub) > 0
    end
  end

  defp extract_profile(opts) when is_list(opts) do
    Enum.reduce_while(opts, @cnsa2_nss_profile, fn
      {key, val}, _acc when key in @profile_keys and not is_nil(val) -> {:halt, val}
      _, acc -> {:cont, acc}
    end)
  end

  defp extract_profile(opts) when is_map(opts) do
    Enum.reduce_while(@profile_keys ++ @string_profile_keys, @cnsa2_nss_profile, fn key, acc ->
      case Map.fetch(opts, key) do
        {:ok, val} when not is_nil(val) -> {:halt, val}
        _ -> {:cont, acc}
      end
    end)
  end

  defp extract_profile(nil), do: @cnsa2_nss_profile
  defp extract_profile(profile), do: profile

  defp cnsa2_nss_profile?(@cnsa2_nss_profile), do: true
  defp cnsa2_nss_profile?(:cnsa2_nss), do: true
  defp cnsa2_nss_profile?(:"cnsa2-nss"), do: true
  defp cnsa2_nss_profile?(:"0x0014"), do: true

  defp cnsa2_nss_profile?(profile) when is_binary(profile) do
    String.downcase(profile) in ["0x0014", "cnsa2-nss", "cnsa2_nss", "nist-cnsa-2.0-pqc"]
  end

  defp cnsa2_nss_profile?(_), do: false

  defp eu_nato_hybrid_profile?(0x0015), do: true
  defp eu_nato_hybrid_profile?(:eu_nato_hybrid), do: true
  defp eu_nato_hybrid_profile?(:"eu-nato-pqc2-hybrid"), do: true
  defp eu_nato_hybrid_profile?(:"0x0015"), do: true

  defp eu_nato_hybrid_profile?(profile) when is_binary(profile) do
    String.downcase(profile) in ["0x0015", "eu-nato-pqc2-hybrid", "eu_nato_hybrid"]
  end

  defp eu_nato_hybrid_profile?(_), do: false

  defp oid_body([a, b | rest]),
    do: <<a * 40 + b>> <> IO.iodata_to_binary(Enum.map(rest, &base128/1))

  defp base128(n) when n < 128, do: <<n>>

  defp base128(n) do
    bytes =
      Stream.unfold(n, fn
        0 -> nil
        x -> {rem(x, 128), div(x, 128)}
      end)
      |> Enum.reverse()

    {init, [last]} = Enum.split(bytes, -1)
    IO.iodata_to_binary(Enum.map(init, &<<Bitwise.bor(&1, 0x80)>>) ++ [<<last>>])
  end

  defp der(tag, body), do: <<tag>> <> der_len(byte_size(body)) <> body
  defp der_len(l) when l < 0x80, do: <<l>>
  defp der_len(l) when l < 0x100, do: <<0x81, l>>
  defp der_len(l), do: <<0x82, l::16>>
end
