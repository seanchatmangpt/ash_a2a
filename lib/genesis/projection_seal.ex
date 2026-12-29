# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.ProjectionSeal do
  @moduledoc """
  Genesis projection-seal boot verification (`0xE811` / `0xE820` / `0xE824`).

  A projection seal is the parsed manifest map a Genesis projection carries
  at boot. `verify/2` is fail-closed over four laws, checked in order:

  1. **Manifest shape (`0xE811`)** — the input must be a map with the four
     required fields present; the `source_graph_sha512` field must be the
     canonical `ni:///sha-512;` 86-char unpadded Base64url form whose decode
     and re-encode round-trip through `AshA2A.Genesis.DigestCanon` (a form
     change is never a digest change — so a non-canonical textual form of a
     digest is malformed here even though `DigestCanon.decode/1` alone would
     accept it). An optional `:expected_digest` option binds the seal to a
     pinned expectation: a canonical-form digest that decodes to different
     raw bytes than the pin is a mismatch refusal.
  2. **DCAT off (`0xE811`)** — `dcat_enabled` must be exactly `false`
     (`true`, `nil`, and stringified values are all refusals).
  3. **Mutually exclusive crypto profile (`0xE824`)** — `crypto_profile` is
     exactly ONE of `NIST-CNSA-2.0-PQC` or `EU-NATO-PQC2-HYBRID`. A list
     carrying both (mixed), duplicate entries, or any unknown value is a
     typed refusal.
  4. **Digest algorithm class (`0xE820`)** — `digest_alg` is `SHA-512` or
     `SHA3-512` only; the `SHA-384` / `SHA-256` / BLAKE3 classes are
     refusals. `NIST-CNSA-2.0-PQC` (`0x0014`) is strictly bound to `SHA-512`;
     pairing it with `SHA3-512` refuses `0xE824`.

  Purity contract: `verify/2` is a pure function of its arguments; no
  process state, no clock, no I/O. Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  alias AshA2A.Genesis.DigestCanon

  @ni_prefix "ni:///sha-512;"
  @ni_form_bytes 100

  @crypto_profiles ["NIST-CNSA-2.0-PQC", "EU-NATO-PQC2-HYBRID"]
  @digest_algs ["SHA-512", "SHA3-512"]
  @profile_digest_algs %{
    "NIST-CNSA-2.0-PQC" => ["SHA-512"],
    "EU-NATO-PQC2-HYBRID" => ["SHA-512", "SHA3-512"]
  }

  @refusal_shape :"0xE811"
  @refusal_alg :"0xE820"
  @refusal_profile :"0xE824"

  @typedoc "Manifest field name."
  @type field :: String.t()

  @typedoc """
  Typed refusal: tampered/malformed seal field (`0xE811`). The detail names
  the field or carries the offending value.
  """
  @type shape_refusal :: {:error, {:"0xE811", term()}}

  @typedoc "Typed refusal: unsupported digest algorithm class (`0xE820`)."
  @type alg_refusal :: {:error, {:"0xE820", {:unsupported_digest_alg, term()}}}

  @typedoc "Typed refusal: crypto-profile exclusivity or binding violation (`0xE824`)."
  @type profile_refusal ::
          {:error, {:"0xE824", {:mixed_crypto_profiles, term()}}}
          | {:error, {:"0xE824", {:duplicate_crypto_profiles, term()}}}
          | {:error, {:"0xE824", {:unknown_crypto_profile, term()}}}
          | {:error, {:"0xE824", {:profile_digest_mismatch, {String.t(), String.t()}}}}

  @typedoc "Any `verify/2` refusal."
  @type refusal :: shape_refusal() | alg_refusal() | profile_refusal()

  @doc "The two mutually exclusive crypto profiles, in vocabulary order."
  @spec crypto_profiles() :: [String.t(), ...]
  def crypto_profiles, do: @crypto_profiles

  @doc "The two admitted digest algorithms, in vocabulary order."
  @spec digest_algs() :: [String.t(), ...]
  def digest_algs, do: @digest_algs

  @doc """
  Verifies a parsed projection-seal manifest, fail-closed.

  Options:

    * `:expected_digest` — canonical `ni:///sha-512;` digest the seal's
      `source_graph_sha512` must decode to (raw-byte equality via
      `DigestCanon`); a canonical-form tamper is caught here as
      `{:error, {:"0xE811", {:digest_mismatch, ...}}}`.

  Examples:

      iex> manifest = %{
      ...>   "source_graph_sha512" => "ni:///sha-512;" <> String.duplicate("B", 85) <> "Q",
      ...>   "dcat_enabled" => false,
      ...>   "crypto_profile" => "NIST-CNSA-2.0-PQC",
      ...>   "digest_alg" => "SHA-512"
      ...> }
      iex> AshA2A.Genesis.ProjectionSeal.verify(manifest)
      :ok
      iex> mixed = %{manifest | "crypto_profile" => ["NIST-CNSA-2.0-PQC", "EU-NATO-PQC2-HYBRID"]}
      iex> AshA2A.Genesis.ProjectionSeal.verify(mixed)
      {:error, {:"0xE824", {:mixed_crypto_profiles, ["NIST-CNSA-2.0-PQC", "EU-NATO-PQC2-HYBRID"]}}}
      iex> warmed = %{manifest | "digest_alg" => "SHA-384"}
      iex> AshA2A.Genesis.ProjectionSeal.verify(warmed)
      {:error, {:"0xE820", {:unsupported_digest_alg, "SHA-384"}}}

      iex> AshA2A.Genesis.ProjectionSeal.verify("not-a-map")
      {:error, {:"0xE811", :manifest_not_a_map}}

  Returns `:ok`, or one of the typed refusal bands documented on the
  module: `{:error, {:"0xE811", detail}}` for a non-map input, a missing
  field, a non-canonical or pinned-mismatched `source_graph_sha512`, or a
  `dcat_enabled` that is not exactly `false`; `{:error, {:"0xE824", detail}}`
  for a mixed, duplicated, unknown, or digest-mismatched crypto profile;
  `{:error, {:"0xE820", detail}}` for an unsupported digest algorithm.
  """
  @doc since: "26.12.15"
  @spec verify(term(), keyword()) :: :ok | refusal()
  def verify(manifest, opts \\ [])

  def verify(manifest, opts) when is_map(manifest) and is_list(opts) do
    with :ok <- check_expected_digest(opts),
         :ok <- check_source_digest(manifest),
         :ok <- check_binding(manifest, opts),
         :ok <- check_dcat_enabled(manifest),
         {:ok, profile} <- check_crypto_profile(manifest),
         :ok <- check_digest_alg(manifest, profile) do
      :ok
    end
  end

  def verify(_manifest, _opts), do: {:error, {@refusal_shape, :manifest_not_a_map}}

  # --- option pin validation (0xE811) ---------------------------------------

  defp check_expected_digest(opts) do
    case Keyword.fetch(opts, :expected_digest) do
      {:ok, expected} ->
        case canonical_digest(expected, :malformed_expected_digest) do
          {:ok, _raw} -> :ok
          refusal -> refusal
        end

      :error ->
        :ok
    end
  end

  # --- 0xE811: canonical source_graph_sha512 --------------------------------

  defp check_source_digest(manifest) do
    with {:ok, value} <- fetch_field(manifest, "source_graph_sha512") do
      case canonical_digest(value, :malformed_source_graph_digest) do
        {:ok, _raw} -> :ok
        refusal -> refusal
      end
    end
  end

  defp canonical_digest(value, malformed_tag) when not is_binary(value),
    do: {:error, {@refusal_shape, {malformed_tag, value}}}

  defp canonical_digest(value, malformed_tag) when byte_size(value) == @ni_form_bytes do
    case value do
      <<@ni_prefix::binary, _body::binary-size(86)>> ->
        with {:ok, raw} <- DigestCanon.decode(value),
             {:ok, ^value} <- DigestCanon.encode_canon(raw) do
          {:ok, raw}
        else
          {:error, _reason} -> {:error, {@refusal_shape, {malformed_tag, value}}}
        end

      _other ->
        {:error, {@refusal_shape, {malformed_tag, value}}}
    end
  end

  defp canonical_digest(value, malformed_tag),
    do: {:error, {@refusal_shape, {malformed_tag, value}}}

  # --- 0xE811: pinned-expectation binding -----------------------------------

  defp check_binding(manifest, opts) do
    case Keyword.fetch(opts, :expected_digest) do
      {:ok, expected} ->
        {:ok, expected_raw} = canonical_digest(expected, :malformed_expected_digest)

        sealed = manifest["source_graph_sha512"]

        case DigestCanon.decode(sealed) do
          {:ok, ^expected_raw} -> :ok
          _other -> {:error, {@refusal_shape, {:digest_mismatch, sealed}}}
        end

      :error ->
        :ok
    end
  end

  # --- 0xE811: dcat_enabled exactly false -----------------------------------

  defp check_dcat_enabled(manifest) do
    case fetch_field(manifest, "dcat_enabled") do
      {:ok, false} -> :ok
      {:ok, value} -> {:error, {@refusal_shape, {:invalid_field, {"dcat_enabled", value}}}}
      refusal -> refusal
    end
  end

  # --- 0xE824: mutually exclusive crypto profile ----------------------------

  defp check_crypto_profile(manifest) do
    with {:ok, value} <- fetch_field(manifest, "crypto_profile") do
      case normalize_profiles(value) do
        {:ok, [single]} ->
          if single in @crypto_profiles do
            {:ok, single}
          else
            {:error, {@refusal_profile, {:unknown_crypto_profile, value}}}
          end

        {:ok, _mixed} ->
          {:error, {@refusal_profile, {:mixed_crypto_profiles, value}}}

        {:error, _} = refusal ->
          refusal
      end
    end
  end

  defp normalize_profiles(value) when is_binary(value), do: {:ok, [value]}

  defp normalize_profiles(value) when is_list(value) do
    uniq = Enum.uniq(value)

    cond do
      not Enum.all?(value, &is_binary/1) ->
        {:error, {@refusal_profile, {:unknown_crypto_profile, value}}}

      length(value) != length(uniq) ->
        {:error, {@refusal_profile, {:duplicate_crypto_profiles, value}}}

      true ->
        {:ok, uniq}
    end
  end

  defp normalize_profiles(value),
    do: {:error, {@refusal_profile, {:unknown_crypto_profile, value}}}

  # --- 0xE820: digest algorithm class & 0xE824 profile binding --------------

  defp check_digest_alg(manifest, profile) do
    with {:ok, value} <- fetch_field(manifest, "digest_alg") do
      cond do
        value not in @digest_algs ->
          {:error, {@refusal_alg, {:unsupported_digest_alg, value}}}

        value not in Map.fetch!(@profile_digest_algs, profile) ->
          {:error, {@refusal_profile, {:profile_digest_mismatch, {profile, value}}}}

        true ->
          :ok
      end
    end
  end

  # --- shared field access (0xE811 on absence) ------------------------------

  defp fetch_field(manifest, field) do
    case Map.fetch(manifest, field) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {@refusal_shape, {:missing_field, field}}}
    end
  end
end
