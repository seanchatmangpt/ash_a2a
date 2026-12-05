defmodule AshA2A.PQC.ChatmanConservation do
  @moduledoc """
  Chatman Conservation Law cryptographic verifier for AshA2A.

  Enforces the conservation congruence:

      ΔS_admitted + Φ_lease ≡ R_receipt (mod Σ)

  with real Ed25519 (`:crypto.verify(:eddsa, :none, ...)`) signature verification
  over the canonical conservation payload, explicit refusal of unsigned or
  tampered receipts, and fail-closed `TenantLaw` cross-tenant isolation refusal.
  """

  @equation "ΔS_admitted + Φ_lease ≡ R_receipt (mod Σ_PQC)"
  @domain_separator "ash_a2a:pqc:chatman_conservation:v27.1.1:ed25519"

  # Default 256-bit prime modulus for modular conservation arithmetic.
  @default_sigma_modulus Integer.pow(2, 256) - 189

  @ed25519_pk_bytes 32
  @ed25519_sk_bytes 32
  @ed25519_sig_bytes 64

  @crypto_suite %{
    algorithm: :ed25519,
    algorithm_name: "Ed25519",
    scheme: :eddsa,
    digest_type: :none,
    pk_bytes: @ed25519_pk_bytes,
    sk_bytes: @ed25519_sk_bytes,
    sig_bytes: @ed25519_sig_bytes
  }

  @type tenant_id :: String.t()

  @type refusal_reason ::
          :tenant_law_missing_tenant
          | :tenant_law_cross_tenant_violation
          | :unsupported_crypto_algorithm
          | :missing_or_invalid_public_key
          | :invalid_sigma_modulus
          | :invalid_conservation_input
          | :conservation_law_violated
          | :unsigned_receipt
          | :receipt_digest_mismatch
          | :invalid_signature
          | :invalid_nonce
          | :replay_attack_duplicate_nonce

  @type refusal :: {:error, {:refused, refusal_reason(), map()}}

  @type verification_receipt :: %{
          status: :conserved,
          equation: String.t(),
          tenant_id: tenant_id(),
          lhs_mod: non_neg_integer(),
          rhs_mod: non_neg_integer(),
          sigma_modulus: pos_integer(),
          digest: String.t(),
          verified_by: :ed25519,
          public_key_fingerprint: String.t()
        }

  @doc "Returns the canonical Chatman Conservation Law equation string."
  @spec equation() :: String.t()
  def equation, do: @equation

  @doc "Returns the active real cryptographic suite specification."
  @spec crypto_suite() :: map()
  def crypto_suite, do: @crypto_suite

  @doc "Returns the default modulus."
  @spec default_sigma_modulus() :: pos_integer()
  def default_sigma_modulus, do: @default_sigma_modulus

  @doc """
  Generates a real Ed25519 keypair `{public_key, private_key}` using `:crypto`.
  """
  @spec generate_keypair() :: {binary(), binary()}
  def generate_keypair do
    :crypto.generate_key(:eddsa, :ed25519)
  end

  @doc """
  Creates an ETS-backed nonce store for replay-attack detection.
  """
  @spec new_nonce_store() :: :ets.tid()
  def new_nonce_store do
    :ets.new(:chatman_conservation_nonces, [:set, :public])
  end

  @doc """
  Builds the canonical binary signing payload binding tenant, operands, modulus,
  and optional replay-protection nonce.
  """
  @spec signing_payload(tenant_id(), integer(), integer(), pos_integer(), String.t() | nil) ::
          binary()
  def signing_payload(tenant_id, delta_s_value, phi_lease_value, sigma_modulus, nonce \\ nil)
      when is_binary(tenant_id) and is_integer(delta_s_value) and is_integer(phi_lease_value) and
             is_integer(sigma_modulus) and sigma_modulus > 1 do
    lhs_mod = Integer.mod(delta_s_value + phi_lease_value, sigma_modulus)

    parts = [
      @domain_separator,
      tenant_id,
      @crypto_suite.algorithm_name,
      Integer.to_string(sigma_modulus),
      Integer.to_string(delta_s_value),
      Integer.to_string(phi_lease_value),
      Integer.to_string(lhs_mod)
    ]

    parts = if is_binary(nonce), do: parts ++ [nonce], else: parts
    Enum.join(parts, "|")
  end

  @doc """
  Computes the deterministic SHA-256 conservation digest over the canonical signing payload.
  """
  @spec compute_digest(tenant_id(), integer(), integer(), pos_integer(), String.t() | nil) ::
          String.t()
  def compute_digest(tenant_id, delta_s_value, phi_lease_value, sigma_modulus, nonce \\ nil) do
    signing_payload(tenant_id, delta_s_value, phi_lease_value, sigma_modulus, nonce)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc """
  Signs a conservation receipt using a real 32-byte Ed25519 private key.

  Accepts optional `opts` with `nonce: non_empty_binary` to bind a replay-protection
  nonce into the signed payload and returned receipt.

  Returns `{:ok, r_receipt}` containing `:tenant_id`, `:value`, `:digest`, `:signature`,
  and (when provided) `:nonce`.
  """
  @spec sign_receipt(tenant_id(), integer(), integer(), pos_integer(), binary(), keyword()) ::
          {:ok, map()} | {:error, {:refused, :invalid_conservation_input, map()}}
  def sign_receipt(
        tenant_id,
        delta_s_value,
        phi_lease_value,
        sigma_modulus,
        private_key,
        opts \\ []
      )

  def sign_receipt(tenant_id, delta_s_value, phi_lease_value, sigma_modulus, private_key, opts)
      when is_binary(tenant_id) and is_integer(delta_s_value) and is_integer(phi_lease_value) and
             is_integer(sigma_modulus) and sigma_modulus > 1 and
             is_binary(private_key) and byte_size(private_key) == @ed25519_sk_bytes and
             is_list(opts) do
    nonce = Keyword.get(opts, :nonce)

    cond do
      not valid_tenant_id?(tenant_id) ->
        {:error,
         {:refused, :invalid_conservation_input,
          %{reason: "tenant_id must be a non-empty string"}}}

      not is_nil(nonce) and not valid_nonce?(nonce) ->
        {:error, {:refused, :invalid_nonce, %{reason: "nonce must be a non-empty string"}}}

      true ->
        lhs_mod = Integer.mod(delta_s_value + phi_lease_value, sigma_modulus)
        payload = signing_payload(tenant_id, delta_s_value, phi_lease_value, sigma_modulus, nonce)
        digest = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
        signature = :crypto.sign(:eddsa, :none, payload, [private_key, :ed25519])

        receipt = %{
          tenant_id: tenant_id,
          value: lhs_mod,
          digest: digest,
          signature: signature
        }

        receipt = if is_binary(nonce), do: Map.put(receipt, :nonce, nonce), else: receipt
        {:ok, receipt}
    end
  end

  def sign_receipt(
        _tenant_id,
        _delta_s_value,
        _phi_lease_value,
        _sigma_modulus,
        _private_key,
        _opts
      ) do
    {:error,
     {:refused, :invalid_conservation_input,
      %{
        reason: "valid tenant_id, integers, modulus > 1, and 32-byte Ed25519 private_key required"
      }}}
  end

  @doc """
  Enforces `TenantLaw` cross-tenant isolation across `delta_s_admitted`, `phi_lease`,
  and `r_receipt` (plus optional `actor_tenant_id`).

  Fails closed if any tenant identifier is missing/blank or if any two operands
  belong to different tenants.
  """
  @spec check_tenant_law(map()) :: {:ok, tenant_id()} | refusal()
  def check_tenant_law(
        %{
          delta_s_admitted: delta_s,
          phi_lease: phi_lease,
          r_receipt: r_receipt
        } = input
      )
      when is_map(delta_s) and is_map(phi_lease) and is_map(r_receipt) do
    t_delta = Map.get(delta_s, :tenant_id)
    t_lease = Map.get(phi_lease, :tenant_id)
    t_receipt = Map.get(r_receipt, :tenant_id)
    t_actor = Map.get(input, :actor_tenant_id)

    required = [
      {:delta_s_admitted, t_delta},
      {:phi_lease, t_lease},
      {:r_receipt, t_receipt}
    ]

    case Enum.filter(required, fn {_k, v} -> not valid_tenant_id?(v) end) do
      [] ->
        observed =
          if is_nil(t_actor) do
            [t_delta, t_lease, t_receipt]
          else
            [t_delta, t_lease, t_receipt, t_actor]
          end

        if Enum.all?(observed, &(&1 == t_delta and valid_tenant_id?(&1))) do
          {:ok, t_delta}
        else
          {:error,
           {:refused, :tenant_law_cross_tenant_violation,
            %{
              law: "TenantLaw",
              delta_s_tenant: t_delta,
              phi_lease_tenant: t_lease,
              r_receipt_tenant: t_receipt,
              actor_tenant: t_actor
            }}}
        end

      missing ->
        {:error,
         {:refused, :tenant_law_missing_tenant,
          %{
            law: "TenantLaw",
            missing_fields: Enum.map(missing, &elem(&1, 0))
          }}}
    end
  end

  def check_tenant_law(_input) do
    {:error,
     {:refused, :invalid_conservation_input,
      %{reason: "expected maps for :delta_s_admitted, :phi_lease, and :r_receipt"}}}
  end

  @doc """
  Validates cryptographic verification parameters: requires Ed25519 algorithm,
  a real 32-byte Ed25519 public key, and a valid integer modulus > 1.
  """
  @spec validate_crypto_config(map()) ::
          {:ok, %{algorithm: :ed25519, public_key: binary(), modulus: pos_integer()}} | refusal()
  def validate_crypto_config(sigma_pqc) when is_map(sigma_pqc) do
    alg = Map.get(sigma_pqc, :algorithm, :ed25519)
    public_key = Map.get(sigma_pqc, :public_key)
    modulus = Map.get(sigma_pqc, :modulus, @default_sigma_modulus)

    cond do
      alg not in [:ed25519, "Ed25519"] ->
        {:error, {:refused, :unsupported_crypto_algorithm, %{expected: :ed25519, observed: alg}}}

      not (is_binary(public_key) and byte_size(public_key) == @ed25519_pk_bytes) ->
        {:error,
         {:refused, :missing_or_invalid_public_key,
          %{requirement: "32-byte Ed25519 public key binary"}}}

      not (is_integer(modulus) and modulus > 1) ->
        {:error,
         {:refused, :invalid_sigma_modulus,
          %{observed_modulus: modulus, requirement: "integer > 1"}}}

      true ->
        {:ok, %{algorithm: :ed25519, public_key: public_key, modulus: modulus}}
    end
  end

  def validate_crypto_config(other) do
    {:error,
     {:refused, :missing_or_invalid_public_key,
      %{reason: "sigma_pqc must be a map containing a 32-byte :public_key", observed: other}}}
  end

  @doc """
  Verifies the Chatman Conservation Law:

      ΔS_admitted + Φ_lease ≡ R_receipt (mod Σ)

  Checks `TenantLaw` isolation first, validates real Ed25519 public key and modulus,
  verifies modular conservation, requires a matching SHA-256 digest, and verifies the
  Ed25519 cryptographic signature via `:crypto.verify(:eddsa, :none, ...)`.
  Unsigned or tampered receipts are explicitly refused.
  """
  @spec verify(map()) :: {:ok, verification_receipt()} | refusal()
  def verify(input) when is_map(input) do
    with {:ok, tenant_id} <- check_tenant_law(input),
         {:ok, cfg} <- validate_crypto_config(Map.get(input, :sigma_pqc)),
         {:ok, delta_val} <- fetch_integer(input.delta_s_admitted, :value, :delta_s_admitted),
         {:ok, lease_val} <- fetch_integer(input.phi_lease, :value, :phi_lease),
         {:ok, receipt_val} <- fetch_integer(input.r_receipt, :value, :r_receipt),
         {:ok, nonce} <- validate_nonce_input(input.r_receipt, Map.get(input, :nonce_store)) do
      modulus = cfg.modulus
      lhs_mod = Integer.mod(delta_val + lease_val, modulus)
      rhs_mod = Integer.mod(receipt_val, modulus)
      payload = signing_payload(tenant_id, delta_val, lease_val, modulus, nonce)
      expected_digest = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
      observed_digest = Map.get(input.r_receipt, :digest)
      signature = Map.get(input.r_receipt, :signature)

      cond do
        lhs_mod != rhs_mod ->
          {:error,
           {:refused, :conservation_law_violated,
            %{
              equation: @equation,
              tenant_id: tenant_id,
              lhs_mod: lhs_mod,
              rhs_mod: rhs_mod,
              sigma_modulus: modulus
            }}}

        is_nil(signature) or signature == "" ->
          {:error,
           {:refused, :unsigned_receipt,
            %{tenant_id: tenant_id, reason: "r_receipt.signature is required"}}}

        not (is_binary(observed_digest) and observed_digest != "") ->
          {:error,
           {:refused, :unsigned_receipt,
            %{tenant_id: tenant_id, reason: "r_receipt.digest is required"}}}

        not secure_compare(observed_digest, expected_digest) ->
          {:error,
           {:refused, :receipt_digest_mismatch,
            %{
              tenant_id: tenant_id,
              expected_digest: expected_digest,
              observed_digest: observed_digest
            }}}

        not (is_binary(signature) and byte_size(signature) == @ed25519_sig_bytes) ->
          {:error,
           {:refused, :invalid_signature,
            %{
              tenant_id: tenant_id,
              reason: "signature must be a 64-byte Ed25519 binary"
            }}}

        not :crypto.verify(:eddsa, :none, payload, signature, [cfg.public_key, :ed25519]) ->
          {:error,
           {:refused, :invalid_signature,
            %{
              tenant_id: tenant_id,
              algorithm: :ed25519,
              reason: "Ed25519 signature verification failed"
            }}}

        true ->
          case claim_nonce(Map.get(input, :nonce_store), tenant_id, nonce) do
            :ok ->
              pk_fingerprint =
                :crypto.hash(:sha256, cfg.public_key) |> Base.encode16(case: :lower)

              {:ok,
               %{
                 status: :conserved,
                 equation: @equation,
                 tenant_id: tenant_id,
                 lhs_mod: lhs_mod,
                 rhs_mod: rhs_mod,
                 sigma_modulus: modulus,
                 digest: expected_digest,
                 verified_by: :ed25519,
                 public_key_fingerprint: pk_fingerprint
               }}

            {:error, _} = refusal ->
              refusal
          end
      end
    end
  end

  def verify(_other) do
    {:error, {:refused, :invalid_conservation_input, %{reason: "input must be a map"}}}
  end

  defp valid_tenant_id?(v) when is_binary(v), do: String.trim(v) != ""
  defp valid_tenant_id?(_), do: false

  defp valid_nonce?(v) when is_binary(v), do: String.trim(v) != ""
  defp valid_nonce?(_), do: false

  defp validate_nonce_input(r_receipt, nil) do
    case Map.fetch(r_receipt, :nonce) do
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, nonce} ->
        if valid_nonce?(nonce) do
          {:ok, nonce}
        else
          {:error,
           {:refused, :invalid_nonce,
            %{reason: "r_receipt.nonce must be a non-empty string", observed: nonce}}}
        end
    end
  end

  defp validate_nonce_input(r_receipt, _nonce_store) do
    case Map.get(r_receipt, :nonce) do
      nonce when is_binary(nonce) ->
        if valid_nonce?(nonce) do
          {:ok, nonce}
        else
          {:error,
           {:refused, :invalid_nonce,
            %{reason: "r_receipt.nonce must be a non-empty string when nonce_store is active"}}}
        end

      other ->
        {:error,
         {:refused, :invalid_nonce,
          %{
            reason: "r_receipt.nonce is required when nonce_store is active",
            observed: other
          }}}
    end
  end

  defp claim_nonce(nil, _tenant_id, _nonce), do: :ok

  defp claim_nonce(nonce_store, tenant_id, nonce) do
    if :ets.insert_new(nonce_store, {{tenant_id, nonce}, true}) do
      :ok
    else
      {:error,
       {:refused, :replay_attack_duplicate_nonce,
        %{
          tenant_id: tenant_id,
          nonce: nonce,
          reason: "duplicate nonce detected; replay attack refused"
        }}}
    end
  end

  defp fetch_integer(map, key, label) do
    case Map.get(map, key) do
      val when is_integer(val) ->
        {:ok, val}

      other ->
        {:error,
         {:refused, :invalid_conservation_input,
          %{field: label, key: key, observed: other, requirement: "integer"}}}
    end
  end

  defp secure_compare(a, b) when byte_size(a) == byte_size(b) do
    :crypto.hash_equals(a, b)
  end

  defp secure_compare(_a, _b), do: false
end
