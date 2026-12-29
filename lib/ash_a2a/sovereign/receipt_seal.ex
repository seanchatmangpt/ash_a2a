# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Sovereign.ReceiptSeal do
  @moduledoc """
  Phase-0 honest Sovereign Control-Plane receipt sealer, 768-byte `PccfV2`
  dossier compiler, and EARL 1.0 RDF serializer for `W-C2` (`RFC-HOR-0001` and
  `RFC-BCR-0001` Core + Amendment `A2` EHT).

  Composes `AshA2A.Genesis.DigestCanon`, `AshA2A.Genesis.Ingress`,
  `AshA2A.ConsequenceKernel.RefusalCodes`, `:jcs` (RFC 8785), and `:rdf`
  with zero floats, zero `A1` V-TAS / deferred OSIRIS band references (`B-9`
  deferred), and honest `"SHA-512-CHAIN-PHASE0"` local chain attestation
  (never spoofing hardware HSM/TEE ML-DSA-87 signatures).
  """

  import Bitwise

  alias AshA2A.ConsequenceKernel.RefusalCodes
  alias AshA2A.Genesis.{DigestCanon, Ingress}

  @pccfv2_bytes 768
  @allowed_digest_algs ["SHA-512"]
  @allowed_sig_algs ["ML-DSA-87"]
  @receipt_profile "SHA-512-CHAIN-PHASE0"
  @g_shadow "urn:oid:2.999.2.1"

  @domain_separators [
    "RFC-HOR-0001|ORACLE-RECEIPT|v1|",
    "RFC-HOR-0001|NON-ATTESTATION|v1|",
    "RFC-BCR-0001|RECEIPT|v1|",
    "RFC-BCR-0001-A2|SHADOW-CAPACITY|v1|"
  ]

  @non_sovereign_separators MapSet.new([
                              "RFC-BCR-0001-A2|SHADOW-CAPACITY|v1|"
                            ])

  @public_hosts MapSet.new([
                  "www.w3.org",
                  "purl.org",
                  "a2a-protocol.org",
                  "spec.edmcouncil.org",
                  "www.gleif.org",
                  "qudt.org",
                  "spdx.org",
                  "www.omg.org",
                  "omg.org",
                  "www.openownership.org",
                  "openownership.org",
                  "open-services.net"
                ])

  @symbolic_to_atom %{
    "HOR-E001" => :hor_e001,
    "HOR-E002" => :hor_e002,
    "HOR-E003" => :hor_e003,
    "HOR-E004" => :hor_e004,
    "HOR-E005" => :hor_e005,
    "BCR-E001" => :bcr_e001,
    "BCR-E002" => :bcr_e002,
    "BCR-E003" => :bcr_e003,
    "BCR-E004" => :bcr_e004,
    "BCR-E005" => :bcr_e005,
    "BCR-E006" => :bcr_e006,
    "BCR-E007" => :bcr_e007,
    "BCR-E008" => :bcr_e008,
    "BCR-E009" => :bcr_e009,
    "BCR-E010" => :bcr_e010,
    "BCR-E011" => :bcr_e011,
    "BCR-E012" => :bcr_e012,
    "BCR-E013" => :bcr_e013,
    "BCR-E014" => :bcr_e014,
    "BCR-E015" => :bcr_e015,
    "BCR-E022" => :bcr_e022,
    "BCR-E023" => :bcr_e023,
    "BCR-E024" => :bcr_e024,
    "BCR-E025" => :bcr_e025,
    "0xE549" => :pccf_len_vault_spill
  }

  @doc "Normative W-C2 ASCII receipt domain separators (zero A1 V-TAS)."
  @spec domain_separators() :: [String.t()]
  def domain_separators, do: @domain_separators

  @doc "Maps a W-C2 symbolic refusal code onto `{atom_code, kernel_blocked_class}`."
  @spec classify_code(String.t()) :: {:ok, {atom(), atom()}} | {:error, :unknown_symbolic_code}
  def classify_code(symbolic) when is_binary(symbolic) do
    with {:ok, atom_code} <- Map.fetch(@symbolic_to_atom, symbolic),
         {:ok, blocked_class} <- RefusalCodes.classify(atom_code) do
      {:ok, {atom_code, blocked_class}}
    else
      :error -> {:error, :unknown_symbolic_code}
    end
  end

  def classify_code(_), do: {:error, :unknown_symbolic_code}

  @doc "Checks whether a predicate/object IRI stays inside the pinned public host catalog."
  @spec public_iri?(term()) :: boolean()
  def public_iri?(iri) when is_binary(iri) do
    cond do
      not String.valid?(iri) or has_whitespace_or_control?(iri) ->
        false

      String.starts_with?(iri, @g_shadow) ->
        false

      String.starts_with?(iri, "urn:") or String.starts_with?(iri, "ni:") or
          String.starts_with?(iri, "did:") ->
        true

      String.starts_with?(iri, "http://") or String.starts_with?(iri, "https://") ->
        case URI.parse(iri) do
          %URI{userinfo: nil, host: host} when is_binary(host) ->
            MapSet.member?(@public_hosts, host)

          _ ->
            false
        end

      true ->
        false
    end
  end

  def public_iri?(_), do: false

  defp has_whitespace_or_control?(iri) do
    Regex.match?(~r/\s/u, iri) or
      Enum.any?(String.to_charlist(iri), fn cp ->
        cp <= 0x20 or (cp >= 0x7F and cp <= 0x9F)
      end)
  end

  @doc "Detects floating-point values recursively anywhere inside a term."
  @spec contains_float?(term()) :: boolean()
  def contains_float?(val) when is_float(val), do: true
  def contains_float?(val) when is_list(val), do: Enum.any?(val, &contains_float?/1)

  def contains_float?(val) when is_struct(val) do
    val |> Map.from_struct() |> contains_float?()
  end

  def contains_float?(val) when is_map(val) and not is_struct(val) do
    Enum.any?(val, fn {k, v} -> contains_float?(k) or contains_float?(v) end)
  end

  def contains_float?(val) when is_tuple(val) do
    val |> Tuple.to_list() |> Enum.any?(&contains_float?/1)
  end

  def contains_float?(_), do: false

  @doc "Computes canonical `ni:///sha-512;<86-b64url>` via `AshA2A.Genesis.DigestCanon`."
  @spec ni_sha512(binary()) :: String.t()
  def ni_sha512(bytes) when is_binary(bytes) do
    {:ok, ni} = DigestCanon.encode_canon(:crypto.hash(:sha512, bytes))
    ni
  end

  @doc "Constant-time binary equality."
  @spec ct_eq?(binary(), binary()) :: boolean()
  def ct_eq?(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b) do
    ct_xor(a, b, 0) == 0
  end

  def ct_eq?(_, _), do: false

  defp ct_xor(<<>>, <<>>, acc), do: acc

  defp ct_xor(<<x, xs::binary>>, <<y, ys::binary>>, acc) do
    ct_xor(xs, ys, bor(acc, bxor(x, y)))
  end

  @doc """
  Compiles a minimal proof dossier into an exact 768-byte (`12 x 64`-byte)
  `PccfV2` envelope gated through `AshA2A.Genesis.Ingress.check_proof_envelope/1`.
  """
  @spec compile_pccfv2_dossier(map(), keyword()) ::
          {:ok, %{envelope: binary(), dossier_ni: String.t(), byte_length: 768}}
          | {:error, atom()}
  def compile_pccfv2_dossier(facts, opts \\ []) when is_map(facts) and is_list(opts) do
    cond do
      contains_vault_attachment?(facts) ->
        {:error, :pccf_len_vault_spill}

      contains_float?(facts) ->
        {:error, :canonical_float_forbidden}

      true ->
        with {:ok, max_rank} <- fetch_max_clearance_rank(opts),
             {:ok, clearance_rank} <- fetch_clearance_rank(facts),
             :ok <- validate_clearance_rank(clearance_rank, max_rank),
             {:ok, normalized_facts} <- normalize_keys(facts) do
          canonical = Jcs.encode(normalized_facts)
          digest_raw = :crypto.hash(:sha512, "PCCFV2|DOSSIER|v1|" <> canonical)
          {:ok, dossier_ni} = DigestCanon.encode_canon(digest_raw)

          header =
            <<"PCCFV2\0\0", 768::unsigned-big-16, 1::unsigned-big-16,
              clearance_rank::unsigned-big-32, 0::size(384)>>

          meta_json =
            Jcs.encode(%{
              "dossier_ni" => dossier_ni,
              "zero_vault_disclosure" => true,
              "clearance_rank" => clearance_rank
            })

          body_cap = @pccfv2_bytes - byte_size(header) - byte_size(digest_raw)

          if byte_size(meta_json) > body_cap do
            {:error, :pccf_len_vault_spill}
          else
            pad_len = body_cap - byte_size(meta_json)
            envelope = header <> digest_raw <> meta_json <> :binary.copy(<<0>>, pad_len)

            case Ingress.check_proof_envelope(envelope) do
              :ok ->
                {:ok, %{envelope: envelope, dossier_ni: dossier_ni, byte_length: @pccfv2_bytes}}

              {:error, reason} ->
                {:error, reason}
            end
          end
        end
    end
  end

  @doc """
  Seals a canonical domain-separated receipt using honest Phase-0 local
  `SHA-512-CHAIN-PHASE0` chaining (`HMAC-SHA-512` over RFC 8785 JCS canonical
  bytes) while enforcing the `0x0014` CNSA 2.0 policy allowlist on input
  algorithm declarations (`SHA-512` + `ML-DSA-87` target profile).
  """
  @spec seal_receipt(String.t(), map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def seal_receipt(domain_sep, payload, opts \\ [])
      when is_binary(domain_sep) and is_map(payload) and is_list(opts) do
    digest_alg = Keyword.get(opts, :digest_alg, "SHA-512")
    target_sig_alg = Keyword.get(opts, :sig_alg, "ML-DSA-87")
    signer_did = Keyword.get(opts, :signer_did, "did:key:zSovereignFoundryRing0")

    cond do
      domain_sep not in @domain_separators ->
        {:error, :unknown_domain_separator}

      digest_alg not in @allowed_digest_algs or target_sig_alg not in @allowed_sig_algs ->
        {:error, :algo_downgrade}

      not (is_binary(signer_did) and String.starts_with?(signer_did, "did:")) ->
        {:error, :invalid_signer_did}

      contains_float?(payload) ->
        {:error, :canonical_float_forbidden}

      true ->
        with {:ok, key} <- fetch_hmac_key(opts),
             {:ok, normalized_payload} <- normalize_keys(payload) do
          base =
            normalized_payload
            |> Map.put("domain_separator", domain_sep)
            |> Map.put("receipt_profile", @receipt_profile)
            |> Map.put("attestation", %{
              "profile" => @receipt_profile,
              "hardware_hsm_present" => false,
              "signer_did" => signer_did,
              "target_sig_alg" => target_sig_alg,
              "digest_alg" => digest_alg
            })

          canonical = Jcs.encode(base)
          mac_raw = compute_chain_mac(digest_alg, key, domain_sep <> canonical)
          mac_b64 = Base.url_encode64(mac_raw, padding: false)
          receipt = put_in(base, ["attestation", "chain_mac_b64url"], mac_b64)
          receipt_ni = ni_sha512(domain_sep <> Jcs.encode(receipt))
          {:ok, Map.put(receipt, "receipt_ni", receipt_ni)}
        end
    end
  end

  @doc "Verifies a sealed Phase-0 chain receipt using constant-time comparison."
  @spec verify_receipt(map(), keyword()) :: :ok | {:error, atom()}
  def verify_receipt(receipt, opts \\ []) when is_map(receipt) and is_list(opts) do
    expected_domain = Keyword.get(opts, :expected_domain)
    sovereign_only? = Keyword.get(opts, :sovereign_only, true)

    domain_sep = receipt["domain_separator"]
    att = receipt["attestation"]

    with true <- is_binary(domain_sep) and domain_sep in @domain_separators,
         true <- expected_domain == nil or domain_sep == expected_domain,
         true <- not (sovereign_only? and MapSet.member?(@non_sovereign_separators, domain_sep)),
         true <- is_map(att),
         %{
           "profile" => @receipt_profile,
           "hardware_hsm_present" => false,
           "target_sig_alg" => target_sig_alg,
           "digest_alg" => digest_alg,
           "signer_did" => signer_did,
           "chain_mac_b64url" => mac_b64
         } <- att,
         true <- digest_alg in @allowed_digest_algs and target_sig_alg in @allowed_sig_algs,
         true <- is_binary(signer_did) and String.starts_with?(signer_did, "did:"),
         true <- is_binary(mac_b64),
         {:ok, key} <- fetch_hmac_key(opts),
         {:ok, given_mac} <- Base.url_decode64(mac_b64, padding: false) do
      unsigned =
        receipt
        |> Map.delete("receipt_ni")
        |> update_in(["attestation"], &Map.delete(&1, "chain_mac_b64url"))

      canonical = Jcs.encode(unsigned)
      expected_mac = compute_chain_mac(digest_alg, key, domain_sep <> canonical)

      expected_ni =
        ni_sha512(domain_sep <> Jcs.encode(Map.delete(receipt, "receipt_ni")))

      cond do
        not ct_eq?(given_mac, expected_mac) ->
          {:error, :signature_mismatch}

        not ct_eq?(receipt["receipt_ni"] || "", expected_ni) ->
          {:error, :receipt_digest_mismatch}

        true ->
          :ok
      end
    else
      {:error, reason} ->
        {:error, reason}

      false ->
        cond do
          sovereign_only? and MapSet.member?(@non_sovereign_separators, domain_sep) ->
            {:error, :non_sovereign_domain_separator}

          is_map(att) and
              (att["digest_alg"] not in @allowed_digest_algs or att["target_sig_alg"] not in @allowed_sig_algs) ->
            {:error, :algo_downgrade}

          expected_domain != nil and domain_sep != expected_domain ->
            {:error, :domain_separator_mismatch}

          true ->
            {:error, :malformed_receipt}
        end

      %{} ->
        {:error, :malformed_receipt}

      :error ->
        {:error, :malformed_receipt}
    end
  end

  defp fetch_max_clearance_rank(opts) do
    case Keyword.fetch(opts, :max_clearance_rank) do
      {:ok, max_rank} when is_integer(max_rank) and max_rank >= 0 and max_rank <= 0xFFFF_FFFF ->
        {:ok, max_rank}

      {:ok, _invalid} ->
        {:error, :invalid_max_clearance_rank}

      :error ->
        {:error, :missing_max_clearance_rank}
    end
  end

  defp fetch_clearance_rank(facts) do
    case {Map.fetch(facts, :clearance_rank), Map.fetch(facts, "clearance_rank")} do
      {{:ok, _}, {:ok, _}} -> {:error, :canonical_key_collision}
      {{:ok, rank}, :error} -> {:ok, rank}
      {:error, {:ok, rank}} -> {:ok, rank}
      {:error, :error} -> {:error, :missing_clearance_rank}
    end
  end

  defp validate_clearance_rank(clearance_rank, max_rank)
       when is_integer(clearance_rank) and clearance_rank >= 0 and
              clearance_rank <= 0xFFFF_FFFF and clearance_rank <= max_rank,
       do: :ok

  defp validate_clearance_rank(_clearance_rank, _max_rank), do: {:error, :pccf_len_vault_spill}

  defp contains_vault_attachment?(val) when is_struct(val) do
    val |> Map.from_struct() |> contains_vault_attachment?()
  end

  defp contains_vault_attachment?(val) when is_map(val) do
    Enum.any?(val, fn {k, v} ->
      k in [:vault_attachment, "vault_attachment", :attachments, "attachments"] or
        contains_vault_attachment?(k) or
        contains_vault_attachment?(v)
    end)
  end

  defp contains_vault_attachment?(val) when is_list(val) do
    Enum.any?(val, &contains_vault_attachment?/1)
  end

  defp contains_vault_attachment?(val) when is_tuple(val) do
    val |> Tuple.to_list() |> Enum.any?(&contains_vault_attachment?/1)
  end

  defp contains_vault_attachment?(_), do: false

  defp fetch_hmac_key(opts) do
    case Keyword.fetch(opts, :key) do
      {:ok, ""} ->
        {:error, :missing_hmac_key}

      {:ok, key} when is_binary(key) and byte_size(key) >= 32 ->
        if degenerate_hmac_key?(key) do
          {:error, :weak_hmac_key}
        else
          {:ok, key}
        end

      {:ok, key} when is_binary(key) ->
        {:error, :weak_hmac_key}

      {:ok, _} ->
        {:error, :invalid_hmac_key}

      :error ->
        {:error, :missing_hmac_key}
    end
  end

  defp degenerate_hmac_key?(key) do
    key == :binary.copy(<<0>>, byte_size(key)) or
      distinct_bytes_lt?(key, MapSet.new(), 8)
  end

  defp distinct_bytes_lt?(<<>>, seen, limit), do: MapSet.size(seen) < limit

  defp distinct_bytes_lt?(<<b, rest::binary>>, seen, limit) do
    seen = MapSet.put(seen, b)
    if MapSet.size(seen) >= limit, do: false, else: distinct_bytes_lt?(rest, seen, limit)
  end

  defp compute_chain_mac("SHA-512", key, msg), do: :crypto.mac(:hmac, :sha512, key, msg)

  defp normalize_keys(val) when is_struct(val), do: {:error, :canonical_type_forbidden}

  defp normalize_keys(map) when is_map(map) and not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case normalize_key(k) do
        {:ok, str_k} ->
          if Map.has_key?(acc, str_k) do
            {:halt, {:error, :canonical_key_collision}}
          else
            case normalize_keys(v) do
              {:ok, normalized_v} -> {:cont, {:ok, Map.put(acc, str_k, normalized_v)}}
              {:error, _} = err -> {:halt, err}
            end
          end

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp normalize_keys(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case normalize_keys(item) do
        {:ok, normalized_item} -> {:cont, {:ok, [normalized_item | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      {:error, _} = err -> err
    end
  end

  defp normalize_keys(other), do: {:ok, other}

  defp normalize_key(k) when is_binary(k), do: {:ok, k}
  defp normalize_key(k) when is_atom(k) and not is_nil(k), do: {:ok, Atom.to_string(k)}
  defp normalize_key(k) when is_integer(k), do: {:ok, Integer.to_string(k)}

  defp normalize_key(k) when not is_list(k) and not is_float(k) and not is_nil(k) do
    if String.Chars.impl_for(k) do
      {:ok, to_string(k)}
    else
      {:error, :canonical_key_type_forbidden}
    end
  end

  defp normalize_key(_k), do: {:error, :canonical_key_type_forbidden}
end
