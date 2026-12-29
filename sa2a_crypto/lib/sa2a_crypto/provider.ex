defmodule Sa2aCrypto.Provider do
  @moduledoc """
  Provider behaviour and `0x0014` (`cnsa2-nss`) cryptographic profile gate.

  SA2A never calls algorithms directly; it consumes standing from a provider.
  `verify/4` is required on provider implementations; `sign/3` is optional
  (verifiers and registries never hold private keys).

  ## `0x0014` (`cnsa2-nss`) Fail-Closed Profile Gate

  `admit_algorithm/2`, `supports?/2`, `verify/5`, and `sign/4` enforce the
  `0x0014` (`cnsa2-nss`) profile and fail closed with `{:error, {:"0xE820", reason}}`
  for non-`0x0014` algorithms including `ML-DSA-65`, `ML-KEM-768`, stateless
  `SLH-DSA` (`FIPS 205`), and legacy/unadmitted suites.

  Admitted `0x0014` suites preserved: `ML-DSA-87`, `ML-KEM-1024`, `SHA-512`,
  `HKDF-SHA-512`, `AES-256-GCM`, `AES-256-GMAC`, and stateful `LMS`/`XMSS`
  (`RFC 8554` / `SP 800-208`, verify-only `0x02`).
  """

  @profile_id :"0x0014"
  @refusal_code :"0xE820"

  @admitted_0x0014 %{
    "ML-DSA-87" => {"ML-DSA-87", [:verify, :sign]},
    :mldsa87 => {"ML-DSA-87", [:verify, :sign]},
    :ml_dsa_87 => {"ML-DSA-87", [:verify, :sign]},
    "ML-KEM-1024" => {"ML-KEM-1024", [:kem]},
    :mlkem1024 => {"ML-KEM-1024", [:kem]},
    :ml_kem_1024 => {"ML-KEM-1024", [:kem]},
    "SHA-384" => {"SHA-384", [:digest]},
    :sha384 => {"SHA-384", [:digest]},
    "SHA-512" => {"SHA-512", [:digest]},
    :sha512 => {"SHA-512", [:digest]},
    "HKDF-SHA-512" => {"HKDF-SHA-512", [:digest]},
    :hkdf_sha512 => {"HKDF-SHA-512", [:digest]},
    "HMAC-SHA-512" => {"HMAC-SHA-512", [:digest]},
    :hmac_sha512 => {"HMAC-SHA-512", [:digest]},
    "AES-256-GCM" => {"AES-256-GCM", [:aead]},
    :aes_256_gcm => {"AES-256-GCM", [:aead]},
    "AES-256-GMAC" => {"AES-256-GMAC", [:aead]},
    :aes_256_gmac => {"AES-256-GMAC", [:aead]},
    "LMS" => {"LMS", [:verify]},
    :lms => {"LMS", [:verify]},
    "XMSS" => {"XMSS", [:verify]},
    :xmss => {"XMSS", [:verify]}
  }

  @type refusal_reason ::
          {:non_0x0014_algorithm, term()}
          | {:stateless_slh_dsa_forbidden, term()}
          | {:verify_only_algorithm, String.t()}
          | {:unsupported_operation, term()}

  @type refusal_0xe820 :: {:"0xE820", refusal_reason()}

  @type error ::
          :bad_signature
          | :bad_key
          | :provider_required
          | :unsupported_algorithm
          | refusal_0xe820()

  @type operation :: :verify | :sign | :kem | :digest | :aead

  @callback supports?(alg :: String.t()) :: boolean()
  @callback verify(
              alg :: String.t(),
              message :: binary(),
              signature :: binary(),
              public_key :: term()
            ) :: :ok | {:error, error()}
  @callback sign(alg :: String.t(), message :: binary(), private_key :: term()) ::
              {:ok, binary()} | {:error, error()}

  @optional_callbacks sign: 3

  @doc "Canonical profile identifier (`:\"0x0014\"`)."
  @spec profile_id() :: :"0x0014"
  def profile_id, do: @profile_id

  @doc "Refusal code emitted for non-`0x0014` algorithm requests (`:\"0xE820\"`)."
  @spec refusal_code() :: :"0xE820"
  def refusal_code, do: @refusal_code

  @doc """
  Checks whether `alg` is admitted under profile `0x0014` (`cnsa2-nss`) for `op`.

  Fails closed with `{:error, {:"0xE820", reason}}` for `ML-DSA-65`, `ML-KEM-768`,
  stateless `SLH-DSA`, verify-only stateful `LMS`/`XMSS` when `op == :sign`, and
  any other non-`0x0014` algorithm.
  """
  @spec admit_algorithm(term(), operation()) :: {:ok, String.t()} | {:error, refusal_0xe820()}
  def admit_algorithm(alg, op \\ :verify)

  def admit_algorithm(alg, op) when op in [:verify, :sign, :kem, :digest, :aead] do
    case Map.fetch(@admitted_0x0014, alg) do
      {:ok, {canonical, ops}} ->
        cond do
          op in ops ->
            {:ok, canonical}

          op == :sign and :verify in ops ->
            {:error, {@refusal_code, {:verify_only_algorithm, canonical}}}

          true ->
            {:error, {@refusal_code, {:unsupported_operation, {canonical, op}}}}
        end

      :error ->
        {:error, {@refusal_code, refusal_detail(alg)}}
    end
  end

  def admit_algorithm(_alg, op),
    do: {:error, {@refusal_code, {:unsupported_operation, op}}}

  @doc "Returns `true` only when `alg` is admitted under `0x0014` and supported by `provider`."
  @spec supports?(module(), term()) :: boolean()
  def supports?(provider, alg)
      when is_atom(provider) and not is_nil(provider) and not is_boolean(provider) do
    case admit_algorithm(alg, :verify) do
      {:ok, canonical} ->
        provider_exports?(provider, :supports?, 1) and provider.supports?(canonical)

      {:error, _} ->
        false
    end
  end

  def supports?(_provider, _alg), do: false

  @doc "Verifies a signature through `provider` after enforcing `0x0014` admission."
  @spec verify(module(), term(), binary(), binary(), term()) :: :ok | {:error, error()}
  def verify(provider, alg, message, signature, public_key) do
    with {:ok, canonical} <- admit_algorithm(alg, :verify),
         :ok <- ensure_provider(provider, :verify, 4),
         true <- (is_binary(message) and is_binary(signature)) or {:error, :bad_signature} do
      provider.verify(canonical, message, signature, public_key)
    end
  end

  @doc "Signs a message through `provider` after enforcing `0x0014` admission."
  @spec sign(module(), term(), binary(), term()) :: {:ok, binary()} | {:error, error()}
  def sign(provider, alg, message, private_key) do
    with {:ok, canonical} <- admit_algorithm(alg, :sign),
         :ok <- ensure_provider(provider, :sign, 3),
         true <- is_binary(message) or {:error, :bad_key} do
      provider.sign(canonical, message, private_key)
    end
  end

  defp ensure_provider(provider, fun, arity)
       when is_atom(provider) and not is_nil(provider) and not is_boolean(provider) do
    if provider_exports?(provider, fun, arity), do: :ok, else: {:error, :provider_required}
  end

  defp ensure_provider(_provider, _fun, _arity), do: {:error, :provider_required}

  defp provider_exports?(provider, fun, arity) do
    Code.ensure_loaded?(provider) and function_exported?(provider, fun, arity)
  end

  defp refusal_detail(alg) do
    if stateless_slh_dsa?(alg) do
      {:stateless_slh_dsa_forbidden, alg}
    else
      {:non_0x0014_algorithm, alg}
    end
  end

  defp stateless_slh_dsa?(alg) when is_binary(alg) do
    upper = String.upcase(alg)
    String.contains?(upper, "SLH-DSA") or String.contains?(upper, "SLH_DSA")
  end

  defp stateless_slh_dsa?(alg) when is_atom(alg) and not is_nil(alg) and not is_boolean(alg) do
    alg |> Atom.to_string() |> stateless_slh_dsa?()
  end

  defp stateless_slh_dsa?(_), do: false
end
