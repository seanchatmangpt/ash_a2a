# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Plug) do
  defmodule AshA2A.SPIFFE.SvidValidator do
    @moduledoc """
    Plug that authenticates the caller as a SPIFFE workload from the TLS peer
    certificate (X.509-SVID) and stamps the verified identity into
    `conn.assigns` for the AuthZEN gate.

    Fail-closed by construction: a missing, malformed, expired, or untrusted
    SVID — or an unavailable trust bundle — is a typed refusal, never an
    ambient pass. Authentication is evidence, not authority: the stamped
    identity grants nothing by itself.

    ## Options

      * `:trust_domain` — the local trust domain (required). The SVID's SPIFFE
        ID must live in this trust domain.
      * `:bundle_source` — module exporting `bundle/0` (required; default
        `AshA2A.SPIFFE.WorkloadWatcher`, the workload watcher's cached
        trust bundle). The callback returns `{:ok, bundle}` or
        `{:error, term}`, where `bundle` is a map with:

        * `:trust_domain` — the trust domain the bundle belongs to (binary);
        * `:root_certificates` — trust anchors of that trust domain (DER
          binaries);
        * `:intermediate_certificates` — optional off-bundle CA material (DER
          binaries) needed to build the certification path from an SVID to a
          root (defaults to `[]`).

      * `:assign` — the `conn.assigns` key the verified identity is stamped
        under (default `:spiffe_identity`).
      * `:crypto_profile` — cryptographic profile (default `0x0014`
        `cnsa2-nss`, accepting `0x0014`, `:"0x0014"`, `:cnsa2_nss`, or
        `"cnsa2-nss"`). Enforces TLS 1.3 + CNSA 2.0 cipher/group and
        certificate signature/SPKI allowlists fail-closed.

    ## Verified identity

    On success `conn.assigns[:spiffe_identity]` holds an
    `AshA2A.SPIFFE.AttestedIdentity` whose `identity` is the parsed
    `AshA2A.SPIFFE.Identity` (`spiffe://<td>/ns/<ns>/sa/<sa>`). Helpers:

      * `get_spiffe_identity/1` — the attested identity, or `nil`;
      * `workload/1` — `{:ok, %{trust_domain:, namespace:, service_account:}}`
        for the required `/ns/<ns>/sa/<sa>` path shape, else
        `{:error, :identity_path_invalid}`.

    ## Refusals

    Every refusal is a typed JSON body — HTTP 401 for SVID faults, 503 for a
    faulting bundle source (still fail-closed):

        {"error": "spiffe_svid_refused", "reason": "<typed reason>"}

    Reasons: `missing_svid`, `svid_malformed`, `svid_expired`,
    `svid_untrusted`, `svid_identity_absent`, `svid_multiple_uris`,
    `svid_algorithm_forbidden`, `tls_profile_forbidden`,
    `trust_domain_mismatch`, `identity_path_invalid`,
    `bundle_source_unavailable`, `trust_bundle_unavailable`,
    `trust_bundle_empty`.
    """

    @behaviour Plug

    import Plug.Conn

    alias AshA2A.SPIFFE.{AttestedIdentity, Identity}

    @default_assign :spiffe_identity
    @default_bundle_source AshA2A.SPIFFE.WorkloadWatcher
    @profile_cnsa2 0x0014
    @default_crypto_profile @profile_cnsa2

    @oid_ml_dsa_87 {2, 16, 840, 1, 101, 3, 4, 3, 19}
    @oid_ecdsa_with_sha384 {1, 2, 840, 10045, 4, 3, 3}
    @oid_ecdsa_with_sha512 {1, 2, 840, 10045, 4, 3, 4}
    @oid_sha384_with_rsa {1, 2, 840, 113549, 1, 1, 12}
    @oid_sha512_with_rsa {1, 2, 840, 113549, 1, 1, 13}
    @oid_rsa_encryption {1, 2, 840, 113549, 1, 1, 1}
    @oid_rsassa_pss {1, 2, 840, 113549, 1, 1, 10}
    @oid_mgf1 {1, 2, 840, 113549, 1, 1, 8}
    @oid_sha384 {2, 16, 840, 1, 101, 3, 4, 2, 2}
    @oid_sha512 {2, 16, 840, 1, 101, 3, 4, 2, 3}
    @oid_lms {1, 2, 840, 113549, 1, 9, 16, 3, 17}
    @oid_xmss {1, 3, 6, 1, 5, 5, 7, 6, 34}
    @oid_ec_public_key {1, 2, 840, 10045, 2, 1}
    @oid_secp384r1 {1, 3, 132, 0, 34}
    @oid_secp521r1 {1, 3, 132, 0, 35}
    @min_rsa_modulus Bitwise.bsl(1, 3071)

    @pkcs1_rsa_sig_oids [
      @oid_sha384_with_rsa,
      @oid_sha512_with_rsa
    ]

    @no_param_0x0014_sig_oids [
      @oid_ml_dsa_87,
      @oid_ecdsa_with_sha384,
      @oid_ecdsa_with_sha512,
      @oid_lms,
      @oid_xmss
    ]

    @refusal_reasons [
      :missing_svid,
      :svid_malformed,
      :svid_expired,
      :svid_untrusted,
      :svid_identity_absent,
      :svid_multiple_uris,
      :svid_algorithm_forbidden,
      :tls_profile_forbidden,
      :trust_domain_mismatch,
      :identity_path_invalid,
      :bundle_source_unavailable,
      :trust_bundle_unavailable,
      :trust_bundle_empty
    ]

    # -- Plug callbacks ----------------------------------------------------------

    @impl Plug
    def init(opts) do
      trust_domain =
        case Keyword.fetch(opts, :trust_domain) do
          {:ok, td} ->
            td

          :error ->
            raise ArgumentError, "AshA2A.SPIFFE.SvidValidator requires :trust_domain option"
        end

      bundle_source = Keyword.get(opts, :bundle_source, @default_bundle_source)
      assign = Keyword.get(opts, :assign, @default_assign)

      crypto_profile =
        opts
        |> Keyword.get(:crypto_profile, @default_crypto_profile)
        |> normalize_crypto_profile!()

      unless is_binary(trust_domain) and trust_domain != "" do
        raise ArgumentError,
              "AshA2A.SPIFFE.SvidValidator :trust_domain must be a non-empty binary"
      end

      unless is_atom(bundle_source) do
        raise ArgumentError, "AshA2A.SPIFFE.SvidValidator :bundle_source must be a module"
      end

      unless is_atom(assign) do
        raise ArgumentError, "AshA2A.SPIFFE.SvidValidator :assign must be an atom"
      end

      %{
        trust_domain: trust_domain,
        bundle_source: bundle_source,
        assign: assign,
        crypto_profile: crypto_profile
      }
    end

    defp normalize_crypto_profile!(profile)
         when profile in [@profile_cnsa2, :"0x0014", :cnsa2_nss, "cnsa2-nss"],
         do: @profile_cnsa2

    defp normalize_crypto_profile!(_other) do
      raise ArgumentError,
            "AshA2A.SPIFFE.SvidValidator unsupported :crypto_profile [REDACTED]; expected 0x0014 (cnsa2-nss)"
    end

    @impl Plug
    @spec call(Plug.Conn.t(), %{
            required(:trust_domain) => String.t(),
            required(:bundle_source) => module(),
            required(:assign) => atom(),
            optional(:crypto_profile) => 0x0014
          }) :: Plug.Conn.t()
    def call(conn, %{trust_domain: trust_domain} = opts) do
      crypto_profile = Map.get(opts, :crypto_profile, @default_crypto_profile)

      with {:ok, bundle} <- load_bundle(opts.bundle_source),
           {:ok, svid_der} <- peer_certificate(conn),
           :ok <- validate_tls_profile(conn, crypto_profile),
           {:ok, otp_cert} <- decode_svid(svid_der),
           :ok <- validate_cert_profile(otp_cert, crypto_profile, :leaf),
           {:ok, root_der} <- validate_chain(svid_der, bundle, crypto_profile),
           {:ok, spiffe_uri} <- svid_spiffe_uri(otp_cert),
           {:ok, identity} <- parse_identity(spiffe_uri),
           :ok <- check_trust_domain(identity, bundle.trust_domain),
           :ok <- check_trust_domain(identity, trust_domain),
           {:ok, _workload} <- workload_or_refuse(identity) do
        digest = "sha512:" <> Base.encode16(:crypto.hash(:sha512, root_der), case: :lower)

        case AttestedIdentity.from_verified(identity.uri,
               svid_type: :x509,
               bundle_digest: digest,
               observed_at: System.system_time(:millisecond)
             ) do
          {:ok, attested} -> assign(conn, opts.assign, attested)
          {:error, _} -> refuse(conn, 401, :svid_malformed)
        end
      else
        {:refuse, status, reason} -> refuse(conn, status, reason)
      end
    end

    # -- Accessors ----------------------------------------------------------------

    @doc "The verified SPIFFE identity stamped by this plug, or `nil`."
    @spec get_spiffe_identity(Plug.Conn.t(), atom()) :: AttestedIdentity.t() | nil
    def get_spiffe_identity(conn, key \\ @default_assign), do: conn.assigns[key]

    @doc """
    The `/ns/<namespace>/sa/<service-account>` segments of a
    `AshA2A.SPIFFE.Identity`, or `{:error, :identity_path_invalid}`.
    """
    @spec workload(Identity.t()) ::
            {:ok, %{trust_domain: String.t(), namespace: String.t(), service_account: String.t()}}
            | {:error, :identity_path_invalid}
    def workload(%Identity{trust_domain: td, path: path}) when is_binary(path) do
      case String.split(path, "/", trim: false) do
        ["", "ns", ns, "sa", sa] when ns != "" and sa != "" ->
          {:ok, %{trust_domain: td, namespace: ns, service_account: sa}}

        _ ->
          {:error, :identity_path_invalid}
      end
    end

    def workload(_), do: {:error, :identity_path_invalid}

    # -- Steps ---------------------------------------------------------------------

    # Bundle faults are server-side, but still fail-closed: 503, never a pass.
    defp load_bundle(source) do
      cond do
        not Code.ensure_loaded?(source) ->
          {:refuse, 503, :bundle_source_unavailable}

        true ->
          case bundle_result(source) do
            {:ok, %{trust_domain: td, root_certificates: roots} = bundle}
            when is_binary(td) and td != "" and is_list(roots) ->
              clean_roots = Enum.filter(roots, &is_binary/1)

              if clean_roots == [] do
                {:refuse, 503, :trust_bundle_empty}
              else
                {:ok,
                 %{
                   trust_domain: td,
                   roots: clean_roots,
                   intermediates: clean_intermediates(bundle)
                 }}
              end

            _ ->
              {:refuse, 503, :trust_bundle_unavailable}
          end
      end
    end

    defp bundle_result(source) do
      source.bundle()
    catch
      _kind, _reason -> {:error, :bundle_raised}
    end

    defp clean_intermediates(%{intermediate_certificates: inters}) when is_list(inters) do
      Enum.filter(inters, &is_binary/1)
    end

    defp clean_intermediates(_), do: []

    defp peer_certificate(conn) do
      case Plug.Conn.get_peer_data(conn) do
        %{ssl_cert: der} when is_binary(der) and der != "" -> {:ok, der}
        _ -> {:refuse, 401, :missing_svid}
      end
    rescue
      _ -> {:refuse, 401, :missing_svid}
    end

    defp validate_tls_profile(conn, @profile_cnsa2) do
      try do
        case extract_ssl_fields(Plug.Conn.get_ssl_data(conn)) do
          {:ok, :"tlsv1.3", %{cipher: :aes_256_gcm, prf: prf}, group}
          when prf == :sha384 and group == :mlkem1024 ->
            :ok

          _ ->
            {:refuse, 401, :tls_profile_forbidden}
        end
      rescue
        UndefinedFunctionError -> {:refuse, 401, :tls_profile_forbidden}
        RuntimeError -> {:refuse, 401, :tls_profile_forbidden}
      catch
        _kind, _reason -> {:refuse, 401, :tls_profile_forbidden}
      end
    end

    defp validate_tls_profile(_conn, _other_profile), do: {:refuse, 401, :tls_profile_forbidden}

    defp extract_ssl_fields(ssl_data) when is_map(ssl_data) do
      {:ok, Map.get(ssl_data, :protocol), Map.get(ssl_data, :selected_cipher_suite),
       Map.get(ssl_data, :selected_group)}
    end

    defp extract_ssl_fields(ssl_data) when is_list(ssl_data) do
      {:ok, ssl_field(ssl_data, :protocol), ssl_field(ssl_data, :selected_cipher_suite),
       ssl_field(ssl_data, :selected_group)}
    end

    defp extract_ssl_fields(_), do: :error

    defp ssl_field(list, key) do
      case List.keyfind(list, key, 0) do
        {^key, val} -> val
        _ -> nil
      end
    end

    defp decode_svid(der) when is_binary(der) do
      {:ok, :public_key.pkix_decode_cert(der, :otp)}
    rescue
      _ -> {:refuse, 401, :svid_malformed}
    catch
      _kind, _reason -> {:refuse, 401, :svid_malformed}
    end

    defp decode_svid(_), do: {:refuse, 401, :svid_malformed}

    defp validate_cert_profile(
           {:OTPCertificate, tbs, outer_sig_alg, _sig} = otp_cert,
           @profile_cnsa2,
           role
         )
         when is_tuple(tbs) and tuple_size(tbs) >= 11 and role in [:leaf, :ca] do
      inner_sig_alg = elem(tbs, 3)

      with true <- elem(otp_cert, 2) == inner_sig_alg,
           :ok <- validate_signature_algorithm(outer_sig_alg, @profile_cnsa2),
           :ok <- validate_spki(elem(tbs, 7), @profile_cnsa2, role) do
        :ok
      else
        false -> {:refuse, 401, :svid_algorithm_forbidden}
        {:refuse, 401, reason} -> {:refuse, 401, reason}
      end
    end

    defp validate_cert_profile(_otp_cert, _profile, _role),
      do: {:refuse, 401, :svid_algorithm_forbidden}

    defp validate_signature_algorithm({:SignatureAlgorithm, @oid_rsassa_pss, params}, @profile_cnsa2) do
      validate_pss_params(params)
    end

    defp validate_signature_algorithm({:SignatureAlgorithm, oid, params}, @profile_cnsa2)
         when oid in @pkcs1_rsa_sig_oids and params in [:asn1_NOVALUE, :NULL] do
      :ok
    end

    defp validate_signature_algorithm({:SignatureAlgorithm, oid, :asn1_NOVALUE}, @profile_cnsa2)
         when oid in @no_param_0x0014_sig_oids do
      :ok
    end

    defp validate_signature_algorithm(_sig_alg, _profile),
      do: {:refuse, 401, :svid_algorithm_forbidden}

    defp validate_pss_params(
           {:"RSASSA-PSS-params", {:HashAlgorithm, hash_oid, hash_params},
            {:MaskGenAlgorithm, @oid_mgf1, {:HashAlgorithm, mgf_hash_oid, mgf_params}},
            salt_len, trailer}
         )
         when hash_oid in [@oid_sha384, @oid_sha512] and
                mgf_hash_oid == hash_oid and
                hash_params in [:asn1_NOVALUE, :NULL] and
                mgf_params in [:asn1_NOVALUE, :NULL] and
                is_integer(salt_len) and salt_len >= 48 and
                trailer in [:asn1_NOVALUE, 1] do
      :ok
    end

    defp validate_pss_params(_), do: {:refuse, 401, :svid_algorithm_forbidden}

    defp validate_spki(
           {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, @oid_ml_dsa_87, params},
            {:"ML-DSAPublicKey", :mldsa87, key}},
           @profile_cnsa2,
           _role
         )
         when params in [:asn1_NOVALUE, :NULL] and is_binary(key) and byte_size(key) > 0 do
      :ok
    end

    defp validate_spki(
           {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, @oid_ec_public_key, {:namedCurve, curve}},
            {:ECPoint, point}},
           @profile_cnsa2,
           _role
         )
         when curve in [@oid_secp384r1, @oid_secp521r1] and is_binary(point) and
                byte_size(point) > 0 do
      :ok
    end

    defp validate_spki(
           {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, @oid_rsa_encryption, params},
            {:RSAPublicKey, modulus, exponent}},
           @profile_cnsa2,
           _role
         )
         when params in [:asn1_NOVALUE, :NULL] and is_integer(modulus) and
                modulus >= @min_rsa_modulus and is_integer(exponent) and exponent >= 3 and
                rem(exponent, 2) == 1 do
      :ok
    end

    defp validate_spki(
           {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, @oid_rsassa_pss, :asn1_NOVALUE},
            {:RSAPublicKey, modulus, exponent}},
           @profile_cnsa2,
           _role
         )
         when is_integer(modulus) and modulus >= @min_rsa_modulus and is_integer(exponent) and
                exponent >= 3 and rem(exponent, 2) == 1 do
      :ok
    end

    defp validate_spki(
           {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, @oid_rsassa_pss, params},
            {:RSAPublicKey, modulus, exponent}},
           @profile_cnsa2,
           _role
         )
         when is_integer(modulus) and modulus >= @min_rsa_modulus and is_integer(exponent) and
                exponent >= 3 and rem(exponent, 2) == 1 do
      validate_pss_params(params)
    end

    defp validate_spki(
           {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, oid, params}, spk},
           @profile_cnsa2,
           :ca
         )
         when oid in [@oid_lms, @oid_xmss] and params in [:asn1_NOVALUE, :NULL] and
                not is_nil(spk) do
      :ok
    end

    defp validate_spki(_spki, _profile, _role), do: {:refuse, 401, :svid_algorithm_forbidden}

    defp svid_spiffe_uri(otp_cert) do
      # :otp-mode record layout: element 1 is tbsCertificate; extensions is the
      # 10th field of OTPTBSCertificate. In :otp mode known extension values are
      # already decoded, so SAN entries are {:uniformResourceIdentifier, charlist}.
      tbs = elem(otp_cert, 1)

      san_extensions =
        for {:Extension, {2, 5, 29, 17}, _critical, entries} <- elem(tbs, 10) |> List.wrap() do
          List.wrap(entries)
        end

      case san_extensions do
        [] -> {:refuse, 401, :svid_identity_absent}
        [entries] -> validate_san_entries(entries)
        [_ | _] -> {:refuse, 401, :svid_malformed}
      end
    end

    defp validate_san_entries(entries) do
      case entries do
        [] ->
          {:refuse, 401, :svid_identity_absent}

        [{:uniformResourceIdentifier, uri}] ->
          if ascii_uri?(uri) do
            uri_str = to_string(uri)

            if String.starts_with?(uri_str, "spiffe://") do
              {:ok, uri_str}
            else
              {:refuse, 401, :svid_identity_absent}
            end
          else
            {:refuse, 401, :svid_malformed}
          end

        [_single_non_uri] ->
          {:refuse, 401, :svid_identity_absent}

        many ->
          raw_uris = for {:uniformResourceIdentifier, uri} <- many, do: uri

          if Enum.all?(raw_uris, &ascii_uri?/1) do
            uris = Enum.map(raw_uris, &to_string/1)

            cond do
              not Enum.any?(uris, &String.starts_with?(&1, "spiffe://")) ->
                {:refuse, 401, :svid_identity_absent}

              length(uris) > 1 ->
                {:refuse, 401, :svid_multiple_uris}

              true ->
                {:refuse, 401, :svid_malformed}
            end
          else
            {:refuse, 401, :svid_malformed}
          end
      end
    end

    defp ascii_uri?(uri) when is_list(uri), do: Enum.all?(uri, &(&1 in 0..0x7F))
    defp ascii_uri?(_), do: false

    defp parse_identity(spiffe_uri) do
      case Identity.parse(spiffe_uri) do
        {:ok, identity} -> {:ok, identity}
        {:error, _} -> {:refuse, 401, :svid_malformed}
      end
    end

    defp check_trust_domain(%Identity{trust_domain: td}, td), do: :ok
    defp check_trust_domain(_identity, _td), do: {:refuse, 401, :trust_domain_mismatch}

    defp workload_or_refuse(identity) do
      case workload(identity) do
        {:ok, _wl} -> {:ok, identity}
        {:error, reason} -> {:refuse, 401, reason}
      end
    end

    defp validate_chain(svid_der, %{roots: roots, intermediates: inters}, crypto_profile) do
      if leaf_extensions_valid?(svid_der) do
        # pkix_path_validation/3 takes the path as [anchor's child..., leaf]:
        # the first element is the certificate signed by the trust anchor and the
        # SVID must be last (last_cert=true skips the CA keyUsage check for it).
        path = inters ++ [svid_der]

        case validate_path_profiles(inters, svid_der, crypto_profile) do
          :ok ->
            results =
              for root <- roots do
                {root, validate_path(root, path, crypto_profile)}
              end

            case Enum.find(results, &match?({_root, {:ok, _}}, &1)) do
              {root, {:ok, _root_der}} ->
                {:ok, root}

              _ ->
                # Expiry is reported ahead of distrust: an SVID whose own chain is
                # time-expired is expired even when no anchor matched.
                cond do
                  Enum.any?(results, &match?({_root, :svid_expired}, &1)) ->
                    {:refuse, 401, :svid_expired}

                  Enum.any?(results, &match?({_root, :svid_algorithm_forbidden}, &1)) ->
                    {:refuse, 401, :svid_algorithm_forbidden}

                  true ->
                    {:refuse, 401, :svid_untrusted}
                end
            end

          {:refuse, 401, reason} ->
            {:refuse, 401, reason}
        end
      else
        {:refuse, 401, :svid_untrusted}
      end
    end

    defp validate_path_profiles(inters, svid_der, crypto_profile) do
      certs_with_roles = Enum.map(inters, &{&1, :ca}) ++ [{svid_der, :leaf}]

      Enum.reduce_while(certs_with_roles, :ok, fn {cert_der, role}, :ok ->
        case decode_chain_cert(cert_der) do
          {:ok, otp_cert} ->
            case validate_cert_profile(otp_cert, crypto_profile, role) do
              :ok -> {:cont, :ok}
              {:refuse, 401, reason} -> {:halt, {:refuse, 401, reason}}
            end

          :error ->
            {:halt, {:refuse, 401, :svid_untrusted}}
        end
      end)
    end

    defp decode_chain_cert(der) when is_binary(der) do
      {:ok, :public_key.pkix_decode_cert(der, :otp)}
    rescue
      _ -> :error
    catch
      _kind, _reason -> :error
    end

    defp decode_chain_cert(_), do: :error

    # pkix_path_validation/3 treats the leaf as last_cert=true and skips CA
    # extension checks on it; enforce SPIFFE leaf BasicConstraints and KeyUsage
    # when present so a CA certificate cannot authenticate as a workload SVID.
    defp leaf_extensions_valid?(svid_der) do
      {:OTPCertificate, tbs, _sig_alg, _sig} = :public_key.pkix_decode_cert(svid_der, :otp)

      extensions =
        case elem(tbs, 10) do
          list when is_list(list) -> list
          _ -> []
        end

      Enum.all?(extensions, fn
        {:Extension, {2, 5, 29, 19}, _critical, {:BasicConstraints, ca, _path_len}} ->
          ca != true

        {:Extension, {2, 5, 29, 19}, _critical, _other} ->
          false

        {:Extension, {2, 5, 29, 15}, _critical, usages} when is_list(usages) ->
          :digitalSignature in usages and :keyCertSign not in usages and :cRLSign not in usages

        {:Extension, {2, 5, 29, 15}, _critical, _other} ->
          false

        _other ->
          true
      end)
    rescue
      _ -> false
    catch
      _kind, _reason -> false
    end

    # Malformed anchor/intermediate DER from a bundle source must refuse, never raise.
    # pkix_path_validation/3 skips validity checks on the trust anchor itself, so
    # verify root notBefore <= now < notAfter once the chain validates to it.
    defp validate_path(root, path, crypto_profile) do
      verify_fun = fn
        _otp_cert, {:bad_cert, _} = reason, _state ->
          {:fail, reason}

        _otp_cert, {:extension, _}, state ->
          {:unknown, state}

        otp_cert, event, state when event in [:valid, :valid_peer] ->
          role = if event == :valid_peer, do: :leaf, else: :ca

          case validate_cert_profile(otp_cert, crypto_profile, role) do
            :ok -> {:valid, state}
            {:refuse, 401, reason} -> {:fail, {:bad_cert, reason}}
          end
      end

      case :public_key.pkix_path_validation(root, path, verify_fun: {verify_fun, []}) do
        {:ok, _state} ->
          case validate_root_validity(root, crypto_profile) do
            :ok -> {:ok, root}
            :expired -> :svid_expired
            :algorithm_forbidden -> :svid_algorithm_forbidden
            :untrusted -> :svid_untrusted
          end

        {:error, {:bad_cert, :cert_expired}} ->
          :svid_expired

        {:error, {:bad_cert, :svid_algorithm_forbidden}} ->
          :svid_algorithm_forbidden

        {:error, _other} ->
          :svid_untrusted
      end
    rescue
      _ -> :svid_untrusted
    catch
      _kind, _reason -> :svid_untrusted
    end

    defp validate_root_validity(root_der, crypto_profile) do
      {:OTPCertificate, tbs, _sig_alg, _sig} =
        otp_cert = :public_key.pkix_decode_cert(root_der, :otp)

      case validate_cert_profile(otp_cert, crypto_profile, :ca) do
        :ok ->
          {:Validity, not_before, not_after} = elem(tbs, 5)

          with {:ok, nb_sec} <- parse_x509_time(not_before),
               {:ok, na_sec} <- parse_x509_time(not_after) do
            now = :calendar.datetime_to_gregorian_seconds(:calendar.universal_time())
            if nb_sec <= now and now < na_sec, do: :ok, else: :expired
          else
            :error -> :untrusted
          end

        {:refuse, 401, :svid_algorithm_forbidden} ->
          :algorithm_forbidden
      end
    rescue
      _ -> :untrusted
    catch
      _kind, _reason -> :untrusted
    end

    defp parse_x509_time({:utcTime, [y1, y2, m1, m2, d1, d2, h1, h2, i1, i2, s1, s2, ?Z]}) do
      yy = List.to_integer([y1, y2])
      year = if yy >= 50, do: 1900 + yy, else: 2000 + yy
      to_gregorian_seconds(year, [m1, m2], [d1, d2], [h1, h2], [i1, i2], [s1, s2])
    end

    defp parse_x509_time(
           {:generalTime, [y1, y2, y3, y4, m1, m2, d1, d2, h1, h2, i1, i2, s1, s2, ?Z]}
         ) do
      year = List.to_integer([y1, y2, y3, y4])
      to_gregorian_seconds(year, [m1, m2], [d1, d2], [h1, h2], [i1, i2], [s1, s2])
    end

    defp parse_x509_time(_), do: :error

    defp to_gregorian_seconds(year, m, d, h, i, s) do
      month = List.to_integer(m)
      day = List.to_integer(d)
      hour = List.to_integer(h)
      min = List.to_integer(i)
      sec = List.to_integer(s)

      if :calendar.valid_date(year, month, day) and
           hour in 0..23 and min in 0..59 and sec in 0..59 do
        {:ok, :calendar.datetime_to_gregorian_seconds({{year, month, day}, {hour, min, sec}})}
      else
        :error
      end
    rescue
      _ -> :error
    end

    # -- Refusal response ----------------------------------------------------------

    @reason_strings Map.new(@refusal_reasons, &{&1, Atom.to_string(&1)})

    defp refuse(conn, status, reason) when status in [401, 503] do
      body = %{"error" => "spiffe_svid_refused", "reason" => Map.fetch!(@reason_strings, reason)}

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
      |> halt()
    end
  end
end
