if Code.ensure_loaded?(Plug) do
  defmodule AshA2A.Protocol.Plug.SecurityValidators do
    @moduledoc """
    Built-in credential validators for the full A2A v1 security-scheme surface.

    `AshA2A.Protocol.Plug.Auth` extracts credentials per scheme and delegates
    validation to a `verify/3` callback. This module supplies real validators
    for every declared scheme type so that `:schemes` is not merely
    declared-only:

    - `t:AshA2A.Protocol.SecurityScheme.APIKey` — constant-time value
      comparison against the configured key set; the extraction location
      (header/query/cookie) is enforced by `AshA2A.Protocol.Plug.Auth`.
    - `t:AshA2A.Protocol.SecurityScheme.HTTPAuth` (bearer) — JWT signature
      verification (HS256 via `:crypto`, RS256 via `:public_key`), claims
      validation (required/iss/aud/exp/nbf) and optional scope check.
    - `t:AshA2A.Protocol.SecurityScheme.OAuth2` — bearer JWT verification
      (same core) or RFC 7662 token introspection (`active`, exp, iss, aud,
      scope), plus required-scope enforcement.
    - `t:AshA2A.Protocol.SecurityScheme.OpenIDConnect` — OIDC discovery
      document fetch, JWKS retrieval and RS256 verification against the
      provider's published keys, plus claims/scope validation.
    - mTLS is extraction-unsupported by design (TLS-layer concern) and is
      refused upstream with `:unsupported`.

    Errors are typed maps: `{:error, %{code: atom(), detail: term()}}`, so
    callers (and courts) can assert on the exact failure class.

    ## Usage

        plug AshA2A.Protocol.Plug.Auth,
          schemes: %{
            "bearer" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"},
            "key" => %AshA2A.Protocol.SecurityScheme.APIKey{in: "header", name: "x-api-key"}
          },
          verify: AshA2A.Protocol.Plug.SecurityValidators.verifier(%{
            "bearer" => [secret: "s3cret", issuer: "https://auth.example.com"],
            "key" => [kind: :key, keys: ["k-123"]]
          })

    Validator config is looked up by scheme NAME (the keys of the plug's
    `:schemes` map); each config carries `:kind` (`:bearer` default, `:key`,
    `:oauth2`, `:oidc`) to select the validator. A scheme name with no config
    entry is refused fail-closed with
    `{:error, %{code: :unconfigured_scheme}}`.

    ## Egress policy

    The OIDC discovery URL, the document-derived `jwks_uri`, configured JWKS
    URIs and the introspection URL are admitted by
    `AshA2A.Protocol.FetchPolicy` (https required; private, loopback,
    link-local and metadata ranges refused) before fetching, and redirects are
    never followed (so `Authorization` cannot follow one). Refusals surface as
    the call's usual error code (`:discovery_error`, `:jwks_error`,
    `:introspection_error`). Opt out with `config :ash_a2a, :fetch_policy,
    security_validators: [require_https: false, block_private_ips: false]`.
    """

    @jwks_cache_table :a2a_jwks_cache

    # -- Public entrypoints ----------------------------------------------------

    @doc """
    Builds a `verify/3` callback for `AshA2A.Protocol.Plug.Auth` from a map
    of per-scheme validator configs keyed by scheme NAME (matching the keys
    of the plug's `:schemes` map).

    See each validator's docs for the config keys it accepts.
    """
    @spec verifier(keyword()) ::
            (String.t(), term(), Plug.Conn.t() -> {:ok, map()} | {:error, map()})
    @spec verifier(%{String.t() => keyword()}) ::
            (String.t(), term(), Plug.Conn.t() -> {:ok, map()} | {:error, map()})
    def verifier(opts) when is_map(opts) do
      fn scheme_name, credential, conn ->
        case Map.fetch(opts, scheme_name) do
          {:ok, config} ->
            if Keyword.keyword?(config) do
              config = with_declared_scopes(config, conn)
              kind = Keyword.get(config, :kind, :bearer)
              validate(kind, credential, config)
            else
              validate(:invalid_config, credential, config)
            end

          :error ->
            {:error, %{code: :unconfigured_scheme, detail: scheme_name}}
        end
      end
    end

    # Scopes declared in the card's security requirement (set by `Auth` in
    # `conn.private[:a2a][:required_scopes]`, with a fallback to the legacy
    # `conn.assigns[:a2a_required_scopes]`) apply when the config carries no
    # explicit `:required_scopes`.
    defp with_declared_scopes(config, %{private: %{a2a: %{required_scopes: [_ | _] = scopes}}}) do
      put_default_required_scopes(config, scopes)
    end

    defp with_declared_scopes(config, %{assigns: %{a2a_required_scopes: [_ | _] = scopes}}) do
      put_default_required_scopes(config, scopes)
    end

    defp with_declared_scopes(config, _conn), do: config

    defp put_default_required_scopes(config, scopes) do
      if Keyword.has_key?(config, :required_scopes) do
        config
      else
        Keyword.put(config, :required_scopes, scopes)
      end
    end

    @doc """
    Validates `credential` against `config` for the given scheme kind
    (`:bearer`, `:key`, `:oauth2`, `:oidc`, `:mtls`).
    """
    @spec validate(atom(), term(), keyword()) :: {:ok, map()} | {:error, map()}
    def validate(kind, credential, config) do
      if kind in [:bearer, :key, :oauth2, :oidc, :mtls] do
        dispatch_validate(kind, credential, config)
      else
        {:error, %{code: :invalid_kind, detail: "unsupported validator kind"}}
      end
    rescue
      e -> {:error, %{code: :validator_crashed, detail: redact(e, "validator crashed")}}
    end

    defp dispatch_validate(:bearer, credential, config), do: validate_bearer(credential, config)
    defp dispatch_validate(:key, credential, config), do: validate_api_key(credential, config)
    defp dispatch_validate(:oauth2, credential, config), do: validate_oauth2(credential, config)
    defp dispatch_validate(:oidc, credential, config), do: validate_oidc(credential, config)
    defp dispatch_validate(:mtls, credential, config), do: validate_mtls(credential, config)

    # -- mTLS --------------------------------------------------------------------

    @doc """
    Validates a client-certificate credential
    (`%{der: binary | nil, fingerprint: hex, source: atom}`).

    ## Config

    - `:fingerprints` - allowed lowercase-hex SHA-256 certificate fingerprints
    - `:san_allowlist` - allowed SAN values (DNS names / emails / URIs); needs
      a full DER certificate (not a bare forwarded fingerprint)

    At least one allowlist is required; with neither configured the
    credential is refused fail-closed (`:unconfigured_scheme`). When both
    are configured, either match admits.
    """
    @spec validate_mtls(term(), keyword()) :: {:ok, map()} | {:error, map()}
    def validate_mtls(%{fingerprint: fp} = cred, config) when is_binary(fp) do
      fp = normalize_fp(fp)
      fps =
        config
        |> Keyword.get(:fingerprints, [])
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&normalize_fp/1)
        |> Enum.reject(&(&1 == ""))
      sans = Keyword.get(config, :san_allowlist, [])

      cond do
        fps == [] and sans == [] ->
          {:error, %{code: :unconfigured_scheme, detail: "mtls allowlist empty"}}

        fp != "" and fp in fps ->
          {:ok, %{scheme_kind: :mtls, fingerprint: fp, source: cred[:source]}}

        is_binary(cred[:der]) and sans != [] ->
          present = cert_sans(cred.der)

          case Enum.find(present, &(&1 in sans)) do
            nil -> {:error, %{code: :invalid_client_cert, detail: "no allowed SAN"}}
            san -> {:ok, %{scheme_kind: :mtls, fingerprint: fp, san: san, source: cred[:source]}}
          end

        true ->
          {:error, %{code: :invalid_client_cert, detail: "fingerprint not allowed"}}
      end
    end

    def validate_mtls(_cred, _config) do
      {:error, %{code: :invalid_client_cert, detail: "no client certificate"}}
    end

    defp normalize_fp(fp), do: fp |> String.replace(":", "") |> String.downcase()

    defp cert_sans(der) do
      cert = :public_key.pkix_decode_cert(der, :otp)
      # OTPCertificate -> OTPTBSCertificate (element 10 = extensions)
      exts = cert |> elem(1) |> elem(10) |> List.wrap()

      Enum.flat_map(exts, fn
        {:Extension, {2, 5, 29, 17}, _crit, names} when is_list(names) ->
          Enum.flat_map(names, fn
            {:dNSName, n} -> [to_string(n)]
            {:rfc822Name, n} -> [to_string(n)]
            {:uniformResourceIdentifier, n} -> [to_string(n)]
            _ -> []
          end)

        _ ->
          []
      end)
    rescue
      _e in [
        MatchError,
        ArgumentError,
        ErlangError,
        FunctionClauseError,
        Protocol.UndefinedError
      ] ->
        []
    end

    # -- API key ---------------------------------------------------------------

    @doc """
    Validates an API-key credential: the value must match one of the
    configured keys.

    ## Config

    - `:keys` — allowed key values as a list of binaries.
    """
    @spec validate_api_key(term(), keyword()) :: {:ok, map()} | {:error, map()}
    def validate_api_key(credential, config) when is_binary(credential) do
      case Keyword.get(config, :keys, []) do
        [] ->
          {:error, %{code: :unconfigured_scheme, detail: "api key allowlist empty"}}

        allowed when is_list(allowed) ->
          # Empty / non-binary entries are never valid keys: drop them so an
          # empty credential can never match an empty configured entry.
          valid = Enum.filter(allowed, &(is_binary(&1) and &1 != ""))

          if credential != "" and constant_time_member?(valid, credential) do
            digest = api_key_identity(credential)
            {:ok, %{scheme_kind: :key, authenticated: true, id: digest, sub: digest}}
          else
            {:error, %{code: :invalid_api_key, detail: "api key rejected"}}
          end
      end
    end

    def validate_api_key(_credential, _config) do
      {:error, %{code: :invalid_api_key, detail: "credential must be a binary"}}
    end

    # Opaque per-key owner identity: truncated keyed HMAC of the presented key.
    # The secret is `config :ash_a2a, :api_key_identity_secret` (>= 16 bytes,
    # stable across restarts) or a per-VM random secret. The raw key is never
    # included.
    defp api_key_identity(credential) do
      mac = :crypto.mac(:hmac, :sha512, api_key_identity_secret(), credential)
      Base.encode16(binary_part(mac, 0, 16), case: :lower)
    end

    defp api_key_identity_secret do
      case Application.get_env(:ash_a2a, :api_key_identity_secret) do
        secret when is_binary(secret) and byte_size(secret) >= 16 ->
          secret

        other ->
          warn_short_identity_secret(other)

          case Application.get_env(:ash_a2a, :standing_ledger_key) do
            ledger when is_binary(ledger) and byte_size(ledger) >= 16 ->
              :crypto.mac(:hmac, :sha512, ledger, "ash_a2a/api_key_identity/v1")

            _ ->
              vm_random_identity_secret()
          end
      end
    end

    # A configured-but-unusable secret (binary < 16 bytes, or wrong type) is
    # logged once per VM, naming the config key only, never the value.
    defp warn_short_identity_secret(nil), do: :ok

    defp warn_short_identity_secret(_configured) do
      flag = {__MODULE__, :short_identity_secret_warned}

      if :persistent_term.get(flag, false) do
        :ok
      else
        :persistent_term.put(flag, true)
        require Logger

        Logger.warning(
          "ash_a2a: config :ash_a2a, :api_key_identity_secret is set but is not a " <>
            "binary of at least 16 bytes; ignoring it and falling back to a derived or " <>
            "per-VM random secret"
        )
      end
    end

    # Last resort: per-VM random secret, generated under a global lock with a
    # re-check inside so concurrent first callers converge on one secret.
    defp vm_random_identity_secret do
      key = {__MODULE__, :api_key_identity_secret}

      case :persistent_term.get(key, nil) do
        nil ->
          result =
            :global.trans(
              {:ash_a2a_api_key_secret, self()},
              fn ->
                case :persistent_term.get(key, nil) do
                  nil ->
                    require Logger

                    Logger.warning(
                      "ash_a2a: no :api_key_identity_secret (or :standing_ledger_key) " <>
                        "configured; API-key identities are not stable across restarts or nodes"
                    )

                    secret = :crypto.strong_rand_bytes(32)
                    :persistent_term.put(key, secret)
                    secret

                  secret ->
                    secret
                end
              end,
              [node()]
            )

          case result do
            secret when is_binary(secret) -> secret
            _ -> :persistent_term.get(key, nil) || vm_random_identity_secret()
          end

        secret ->
          secret
      end
    end

    defp constant_time_member?(allowed, credential) do
      # Compare against every configured key in constant time without
      # short-circuiting; membership is decided on keyed HMAC digests of the
      # credential and each configured key, so raw values are never compared
      # directly and key position is not leaked via timing.
      expected = :crypto.mac(:hmac, :sha512, <<0>>, credential)

      Enum.reduce(allowed, false, fn key, matched ->
        eq =
          is_binary(key) and
            :crypto.hash_equals(expected, :crypto.mac(:hmac, :sha512, <<0>>, key))

        matched or eq
      end)
    end

    # -- Bearer JWT (HTTPAuth / OAuth2 JWT path) -------------------------------

    @doc """
    Verifies a bearer JWT (HS256 or RS256) and validates claims/scopes.

    ## Config

    - `:secret` — HMAC secret (HS256 path)
    - `:jwks` — pre-loaded JWKS map (RS256 path, no network)
    - `:jwks_uri` — JWKS URL (RS256 path, fetched + cached)
    - `:discovery` — OIDC discovery URL (RS256 path: discovery → jwks_uri)
    - `:issuer`, `:audience`, `:required_claims`, `:clock_skew` — claim checks
    - `:required_scopes` — scopes that must all be present in the token's
      `scope`/`scp` claim
    """
    @spec validate_bearer(term(), keyword()) :: {:ok, map()} | {:error, map()}
    def validate_bearer(token, config) when is_binary(token) do
      with {:ok, claims} <- verify_jwt(token, config),
           :ok <- check_scopes(claims, config) do
        {:ok, Map.put(claims, :scheme_kind, :bearer)}
      end
    end

    def validate_bearer(_token, _config) do
      {:error, %{code: :invalid_token, detail: "token must be a binary"}}
    end

    # -- OAuth2 ------------------------------------------------------------------

    @doc """
    Validates an OAuth2 bearer token: JWT verification (same core as
    `validate_bearer/2`) or RFC 7662 introspection when `:introspection_url`
    is configured. Enforces `:required_scopes` on the effective claims.

    ## Config

    All `validate_bearer/2` keys, plus:

    - `:introspection_url` — RFC 7662 introspection endpoint. When set, the
      token is POSTed there as `token=<credential>` (with `:client_id`/
      `:client_secret` sent as HTTP Basic when configured) and the response
      must be `active: true` with unexpired `exp` and the required scopes.
    """
    @spec validate_oauth2(term(), keyword()) :: {:ok, map()} | {:error, map()}
    def validate_oauth2(token, config) when is_binary(token) do
      if Keyword.get(config, :introspection_url) do
        introspect_token(token, config)
      else
        case validate_bearer(token, config) do
          {:ok, claims} -> {:ok, Map.put(claims, :scheme_kind, :oauth2)}
          other -> other
        end
      end
    end

    def validate_oauth2(_token, _config) do
      {:error, %{code: :invalid_token, detail: "token must be a binary"}}
    end

    defp introspect_token(token, config) do
      url = Keyword.fetch!(config, :introspection_url)

      headers =
        case Keyword.get(config, :client_id) do
          nil ->
            []

          client_id ->
            cred = Base.encode64("#{client_id}:#{Keyword.get(config, :client_secret, "")}")
            [{"authorization", "Basic #{cred}"}]
        end

      body = URI.encode_query(%{"token" => token, "token_type_hint" => "access_token"})

      with {:ok, pin} <- admit_fetch(url, :introspection_error) do
        post_introspection(url, pin, headers, body, config)
      end
    end

    # Egress caps: JWKS / discovery / introspection bodies are limited to
    # 1 MB; the connect target is the admitted IP (FetchPolicy.fetch/5).
    @max_fetch_bytes 1_048_576

    defp admit_fetch(url, code) do
      case AshA2A.Protocol.FetchPolicy.admit_pinned(url, :security_validators) do
        {:ok, pin} -> {:ok, pin}
        err -> {:error, AshA2A.Protocol.FetchPolicy.error_map(err, code)}
      end
    end

    defp too_large(code, max),
      do: {:error, %{code: code, detail: "response body exceeds #{max} bytes"}}

    defp post_introspection(url, pin, headers, body, config) do
      case AshA2A.Protocol.FetchPolicy.fetch(:post, url, pin, @max_fetch_bytes,
             headers: headers,
             body: body
           ) do
        {:error, {:refused_fetch_too_large, max}} ->
          too_large(:introspection_error, max)

        {:ok, %Req.Response{status: 200, body: result}} ->
          introspection_verdict(result, config)

        {:ok, %Req.Response{status: status}} ->
          {:error,
           %{code: :introspection_error, detail: "introspection endpoint returned #{status}"}}

        {:error, err} ->
          {:error, %{code: :introspection_error, detail: redact(err, "introspection failed")}}
      end
    end

    @doc false
    def introspection_verdict(result, _config) when not is_map(result) do
      {:error,
       %{code: :introspection_error, detail: "introspection endpoint returned a non-object body"}}
    end

    def introspection_verdict(result, config) do
      if result["active"] == true do
        claims = %{
          "iss" => result["iss"],
          "aud" => result["aud"],
          "exp" => result["exp"],
          "nbf" => result["nbf"],
          "scope" => result["scope"] || result["scp"],
          "sub" => result["sub"]
        }

        with :ok <- check_introspection_expiry(claims, config),
             :ok <- check_not_before(claims, config),
             :ok <- check_issuer(claims, config),
             :ok <- check_audience(claims, config),
             :ok <- check_scopes(claims, config) do
          {:ok, Map.put(claims, :scheme_kind, :oauth2)}
        end
      else
        {:error, %{code: :token_inactive, detail: "token not active per introspection"}}
      end
    end

    defp check_introspection_expiry(claims, config) do
      skew = Keyword.get(config, :clock_skew, 60)
      exp = claims["exp"]
      now = now_seconds()

      cond do
        is_nil(exp) and require_exp?(config) ->
          {:error, %{code: :missing_claim, detail: ["exp"]}}

        is_nil(exp) ->
          :ok

        is_number(exp) and exp + skew >= now ->
          :ok

        true ->
          {:error, %{code: :token_expired, detail: "introspected token expired"}}
      end
    end

    # -- OpenID Connect ------------------------------------------------------------

    @doc """
    Validates an OpenID Connect ID/access token: fetches the provider's
    discovery document (`:discovery` URL or the scheme's
    `open_id_connect_url`), resolves `jwks_uri`, verifies the RS256 signature
    against the published keys and validates claims/scopes.

    ## Config

    Same keys as `validate_bearer/2` (`:jwks`/`:jwks_uri` override discovery
    when provided), plus `:discovery` for the discovery-document URL.
    """
    @spec validate_oidc(term(), keyword()) :: {:ok, map()} | {:error, map()}
    def validate_oidc(token, config) when is_binary(token) do
      case resolve_oidc_config(config) do
        {:ok, resolved} -> validate_bearer(token, resolved)
        {:error, _} = err -> err
      end
    end

    def validate_oidc(_token, _config) do
      {:error, %{code: :invalid_token, detail: "token must be a binary"}}
    end

    # Binds the discovery document's `issuer` to the token when no explicit
    # `:issuer` is configured, and fails closed if an explicit `:issuer`
    # disagrees with the discovery document. Refuses discovery documents
    # missing a non-empty binary `issuer`.
    defp put_discovery(config, jwks_uri, issuer) when is_binary(issuer) and issuer != "" do
      case Keyword.get(config, :issuer) do
        nil ->
          config =
            config
            |> Keyword.put(:jwks_uri, jwks_uri)
            |> Keyword.put(:issuer, issuer)

          {:ok, config}

        ^issuer ->
          {:ok, Keyword.put(config, :jwks_uri, jwks_uri)}

        _other ->
          {:error, %{code: :discovery_error, detail: "issuer mismatch"}}
      end
    end

    defp put_discovery(_config, _jwks_uri, _issuer) do
      {:error, %{code: :discovery_error, detail: "discovery document missing issuer"}}
    end

    defp resolve_oidc_config(config) do
      expected_issuer = Keyword.get(config, :issuer)

      case {Keyword.get(config, :jwks), Keyword.get(config, :jwks_uri),
            Keyword.get(config, :discovery)} do
        {nil, nil, discovery} when is_binary(discovery) ->
          with {:ok, jwks_uri, issuer} <- fetch_jwks_uri(discovery, expected_issuer) do
            put_discovery(config, jwks_uri, issuer)
          end

        {nil, nil, nil} ->
          # RFC 8414 discovery via the scheme's `:oauth2_metadata_url`.
          case Keyword.get(config, :oauth2_metadata_url) do
            url when is_binary(url) ->
              with {:ok, jwks_uri, issuer} <- fetch_jwks_uri(url, expected_issuer) do
                put_discovery(config, jwks_uri, issuer)
              end

            _ ->
              {:ok, config}
          end

        _ ->
          {:ok, config}
      end
    end

    # -- JWT core (HS256 + RS256) ---------------------------------------------------

    @doc """
    Verifies a JWT: parses header/payload/signature, checks the header
    algorithm, verifies the signature (HS256 via `:crypto`, RS256 via
    `:public_key` against a JWKS RSA key) and validates claims.

    Returns `{:ok, claims}` or `{:error, %{code: atom(), detail: term()}}`.
    """
    @spec verify_jwt(String.t(), keyword()) :: {:ok, map()} | {:error, map()}
    def verify_jwt(token, config) when is_binary(token) do
      with {:ok, header, payload, signing_input, sig} <- parse_token(token),
           :ok <- check_alg(header, config),
           :ok <- verify_signature(header, signing_input, sig, config),
           :ok <- check_required_claims(payload, config),
           :ok <- check_issuer(payload, config),
           :ok <- check_audience(payload, config),
           :ok <- check_expiration(payload, config),
           :ok <- check_not_before(payload, config),
           :ok <- check_scopes(payload, config) do
        {:ok, payload}
      end
    end

    def verify_jwt(_token, _config) do
      {:error, %{code: :invalid_token, detail: "token must be a binary"}}
    end

    defp parse_token(token) do
      case String.split(token, ".", parts: 3) do
        [h, p, s] ->
          with {:ok, header} <- b64_json(h),
               {:ok, payload} <- b64_json(p),
               {:ok, sig} <- b64url_decode(s) do
            {:ok, header, payload, Enum.join([h, p], "."), sig}
          end

        _ ->
          {:error, %{code: :malformed_token, detail: "token does not have 3 segments"}}
      end
    end

    defp b64_json(seg) do
      with {:ok, json} <- b64url_decode(seg),
           {:ok, map} <- Jason.decode(json) do
        if is_map(map) do
          {:ok, map}
        else
          {:error, %{code: :malformed_token, detail: "segment is not a JSON object"}}
        end
      end
    end

    defp b64url_decode(seg) do
      case Base.url_decode64(seg, padding: false) do
        {:ok, bin} -> {:ok, bin}
        :error -> {:error, %{code: :malformed_token, detail: "invalid base64url segment"}}
      end
    end

    defp check_alg(header, config) do
      expected = Keyword.get(config, :algorithms)

      case header["alg"] do
        nil ->
          {:error, %{code: :malformed_token, detail: "missing alg header"}}

        alg when not is_binary(alg) ->
          {:error, %{code: :malformed_token, detail: "alg header must be a string"}}

        alg when is_binary(expected) and alg != expected ->
          {:error, %{code: :algorithm_mismatch, detail: "algorithm mismatch"}}

        alg when is_list(expected) ->
          if alg in expected do
            :ok
          else
            {:error, %{code: :algorithm_mismatch, detail: "algorithm not allowed"}}
          end

        _alg ->
          # No expected algorithm configured: accept only the algorithms the
          # signature verifier itself supports.
          if header["alg"] in ["HS256", "RS256"] do
            :ok
          else
            {:error, %{code: :unsupported_algorithm, detail: header["alg"]}}
          end
      end
    end

    defp verify_signature(header, signing_input, sig, config) do
      case header["alg"] do
        "HS256" -> verify_hs256(signing_input, sig, config)
        "RS256" -> verify_rs256(header, signing_input, sig, config)
        alg -> {:error, %{code: :unsupported_algorithm, detail: alg}}
      end
    end

    defp verify_hs256(signing_input, sig, config) do
      case Keyword.get(config, :secret) do
        secret when is_binary(secret) and secret != "" ->
          expected = :crypto.mac(:hmac, :sha256, secret, signing_input)

          if :crypto.hash_equals(expected, sig) do
            :ok
          else
            {:error, %{code: :bad_signature, detail: "HMAC verification failed"}}
          end

        _ ->
          {:error, %{code: :missing_secret, detail: "no HMAC secret configured"}}
      end
    end

    # RFC 7518 RS256 is RSASSA-PKCS1-v1_5 over SHA-256 of the signing input
    # (`:public_key.verify/4` hashes the message itself). The pre-1.1 verifier
    # signed/verified a pre-hashed digest (double hash), which rejects every
    # standards-conformant token; that legacy form is still accepted so
    # previously issued tokens keep verifying.
    defp rsa_verify?(signing_input, sig, key) do
      :public_key.verify(signing_input, :sha256, sig, key) or
        :public_key.verify(:crypto.hash(:sha256, signing_input), :sha256, sig, key)
    end

    defp verify_rs256(header, signing_input, sig, config) do
      with {:ok, jwk} <- resolve_jwk(header, config) do
        case jwk["kty"] do
          "RSA" ->
            n = jwk_int(jwk["n"])
            e = jwk_int(jwk["e"])

            cond do
              is_nil(n) or is_nil(e) ->
                {:error, %{code: :invalid_jwk, detail: "RSA JWK missing n/e"}}

              not (is_integer(n) and is_integer(e) and n > 0 and e > 1) ->
                {:error, %{code: :invalid_jwk, detail: "RSA JWK has invalid n/e"}}

              rsa_verify?(signing_input, sig, {:RSAPublicKey, n, e}) ->
                :ok

              true ->
                {:error, %{code: :bad_signature, detail: "RSA signature verification failed"}}
            end

          kty ->
            {:error, %{code: :unsupported_jwk_type, detail: kty}}
        end
      end
    end

    defp resolve_jwk(header, config) do
      cond do
        jwks = Keyword.get(config, :jwks) ->
          pick_jwk(jwks, header, config)

        uri = Keyword.get(config, :jwks_uri) ->
          with {:ok, jwks} <- fetch_jwks_cached(uri, config) do
            pick_jwk(jwks, header, config)
          end

        true ->
          {:error, %{code: :missing_jwks, detail: "no JWKS source configured for RS256"}}
      end
    end

    defp pick_jwk(jwks, header, config) do
      keys = (is_map(jwks) and Map.get(jwks, "keys")) || []

      kid = header["kid"]

      candidates =
        keys
        |> Enum.filter(fn k ->
          is_map(k) and k["kty"] == "RSA" and k["use"] in [nil, "sig"] and
            k["alg"] in [nil, "RS256"] and (is_nil(kid) or k["kid"] == kid)
        end)
        |> then(fn cands ->
          use_x5c = Keyword.get(config, :use_x5c, false)

          if use_x5c and is_nil(kid) do
            Enum.filter(cands, &Map.has_key?(&1, "x5c"))
          else
            cands
          end
        end)

      case candidates do
        [] -> {:error, %{code: :unknown_kid, detail: kid || "no matching RSA key in JWKS"}}
        [jwk | _] -> {:ok, jwk}
      end
    end

    defp jwk_int(b64) when is_binary(b64) do
      case Base.url_decode64(b64, padding: false) do
        {:ok, bin} when byte_size(bin) > 0 -> :binary.decode_unsigned(bin)
        _ -> nil
      end
    end

    defp jwk_int(_), do: nil

    # -- JWKS fetch + cache ----------------------------------------------------------

    defp discovery_issuer(%{"issuer" => iss}) when is_binary(iss) and iss != "", do: iss
    defp discovery_issuer(_doc), do: nil

    # Logs the real error at debug and returns a fixed, caller-safe reason.
    defp redact(err, reason) do
      require Logger

      Logger.debug(fn ->
        "SecurityValidators #{reason}: " <>
          if(is_exception(err), do: Exception.message(err), else: inspect(err))
      end)

      reason
    end

    defp fetch_jwks_uri(discovery_url, expected_issuer) do
      with {:ok, pin} <- admit_fetch(discovery_url, :discovery_error) do
        do_fetch_jwks_uri(discovery_url, pin, expected_issuer)
      end
    end

    defp do_fetch_jwks_uri(discovery_url, pin, expected_issuer) do
      case AshA2A.Protocol.FetchPolicy.fetch(:get, discovery_url, pin, @max_fetch_bytes) do
        {:error, {:refused_fetch_too_large, max}} ->
          too_large(:discovery_error, max)

        {:ok, %Req.Response{status: 200, body: %{"jwks_uri" => jwks_uri} = doc}}
        when is_binary(jwks_uri) and jwks_uri != "" ->
          case discovery_issuer(doc) do
            nil ->
              {:error, %{code: :discovery_error, detail: "discovery document missing issuer"}}

            iss when not is_nil(expected_issuer) and iss != expected_issuer ->
              {:error, %{code: :discovery_error, detail: "issuer mismatch"}}

            iss ->
              {:ok, jwks_uri, iss}
          end

        {:ok, %Req.Response{status: 200}} ->
          {:error, %{code: :discovery_error, detail: "invalid discovery document"}}

        {:ok, %Req.Response{status: status}} ->
          {:error, %{code: :discovery_error, detail: "discovery endpoint returned #{status}"}}

        {:error, err} ->
          {:error, %{code: :discovery_error, detail: redact(err, "discovery fetch failed")}}
      end
    end

    defp fetch_jwks_cached(uri, config) do
      ttl = Keyword.get(config, :jwks_cache_ttl, 300)

      ensure_cache_table()

      case :ets.lookup(@jwks_cache_table, uri) do
        [{^uri, jwks, fetched_at}] ->
          if monotonic_seconds() - fetched_at < ttl do
            {:ok, jwks}
          else
            fetch_jwks_fresh(uri, config)
          end

        [] ->
          fetch_jwks_fresh(uri, config)
      end
    end

    defp fetch_jwks_fresh(uri, config) do
      with {:ok, pin} <- admit_fetch(uri, :jwks_error) do
        do_fetch_jwks_fresh(uri, pin, config)
      end
    end

    defp do_fetch_jwks_fresh(uri, pin, config) do
      case AshA2A.Protocol.FetchPolicy.fetch(:get, uri, pin, @max_fetch_bytes) do
        {:error, {:refused_fetch_too_large, max}} ->
          too_large(:jwks_error, max)

        {:ok, %Req.Response{status: 200, body: jwks}} when is_map(jwks) ->
          cache_jwks(uri, jwks, ttl: Keyword.get(config, :jwks_cache_ttl, 300))
          {:ok, jwks}

        {:ok, %Req.Response{status: status}} ->
          {:error, %{code: :jwks_error, detail: "JWKS endpoint returned #{status}"}}

        {:error, err} ->
          {:error, %{code: :jwks_error, detail: redact(err, "jwks fetch failed")}}
      end
    end

    @jwks_cache_max_default 64
    @jwks_cache_ttl_default 300

    # Inserts, then bounds the table: expired entries go first, then oldest
    # (smallest fetched_at) until at most the cap remain. Options: `:ttl`
    # (seconds, default 300), `:now` (monotonic seconds, injectable for tests),
    # `:max` (default `config :ash_a2a, :jwks_cache_max_entries`, else 64).
    @doc false
    def cache_jwks(uri, jwks, opts \\ []) do
      ensure_cache_table()
      now = Keyword.get_lazy(opts, :now, &monotonic_seconds/0)
      ttl = Keyword.get(opts, :ttl, @jwks_cache_ttl_default)

      max =
        case Keyword.get_lazy(opts, :max, fn ->
               Application.get_env(:ash_a2a, :jwks_cache_max_entries, @jwks_cache_max_default)
             end) do
          val when is_integer(val) and val > 0 -> val
          _ -> @jwks_cache_max_default
        end

      :ets.insert(@jwks_cache_table, {uri, jwks, now})

      :ets.select_delete(@jwks_cache_table, [
        {{:"$1", :_, :"$2"}, [{:andalso, {:"=/=", :"$1", uri}, {:<, :"$2", now - ttl}}], [true]}
      ])

      over = :ets.info(@jwks_cache_table, :size) - max

      if over > 0 do
        @jwks_cache_table
        |> :ets.tab2list()
        |> Enum.reject(fn {u, _, _} -> u == uri end)
        |> Enum.sort_by(fn {_, _, at} -> at end)
        |> Enum.take(over)
        |> Enum.each(fn {u, _, _} -> :ets.delete(@jwks_cache_table, u) end)
      end

      :ok
    end

    # The table is owned by `JwksCacheOwner` (a supervised child when listed in
    # a supervision tree via its `child_spec/1`; otherwise started once,
    # unlinked from the request process, so request exit never drops the table).
    defp ensure_cache_table do
      if :ets.whereis(@jwks_cache_table) in [nil, :undefined] do
        case AshA2A.Protocol.Plug.SecurityValidators.JwksCacheOwner.ensure_started() do
          :ok -> :ok
          {:error, _} -> :ok
        end
      end

      :ok
    end

    # -- Claims ------------------------------------------------------------------------

    defp check_required_claims(payload, config) do
      required = Keyword.get(config, :required_claims, ["sub"])

      missing =
        Enum.reject(required, fn claim ->
          case Map.fetch(payload, claim) do
            {:ok, nil} -> false
            {:ok, val} when is_binary(val) -> String.trim(val) != ""
            {:ok, _val} -> true
            :error -> false
          end
        end)

      case missing do
        [] -> :ok
        _ -> {:error, %{code: :missing_claim, detail: missing}}
      end
    end

    defp check_issuer(payload, config) do
      case Keyword.get(config, :issuer) do
        nil ->
          :ok

        expected ->
          if payload["iss"] == expected do
            :ok
          else
            {:error, %{code: :invalid_issuer, detail: %{expected: expected, got: payload["iss"]}}}
          end
      end
    end

    defp check_audience(payload, config) do
      case Keyword.get(config, :audience) do
        nil ->
          :ok

        expected ->
          aud = payload["aud"]

          cond do
            aud == expected -> :ok
            is_list(aud) and expected in aud -> :ok
            true -> {:error, %{code: :invalid_audience, detail: %{expected: expected, got: aud}}}
          end
      end
    end

    defp require_exp?(config), do: Keyword.get(config, :require_exp, true) != false

    defp check_expiration(payload, config) do
      skew = Keyword.get(config, :clock_skew, 60)

      case Map.get(payload, "exp") do
        nil ->
          if require_exp?(config) do
            {:error, %{code: :missing_claim, detail: ["exp"]}}
          else
            :ok
          end

        exp ->
          if is_number(exp) and exp + skew >= now_seconds() do
            :ok
          else
            if is_number(exp) do
              {:error, %{code: :token_expired, detail: "token expired"}}
            else
              {:error, %{code: :invalid_claim, detail: "exp must be a number"}}
            end
          end
      end
    end

    defp check_not_before(payload, config) do
      skew = Keyword.get(config, :clock_skew, 60)

      case Map.get(payload, "nbf") do
        nil ->
          :ok

        nbf ->
          if is_number(nbf) and nbf - skew <= now_seconds() do
            :ok
          else
            if is_number(nbf) do
              {:error, %{code: :token_not_yet_valid, detail: "token not yet valid"}}
            else
              {:error, %{code: :invalid_claim, detail: "nbf must be a number"}}
            end
          end
      end
    end

    @doc """
    Checks that every scope in `config[:required_scopes]` is present in the
    token's `scope` or `scp` claim (string, space-separated, or list).
    """
    @spec check_scopes(map(), keyword()) :: :ok | {:error, map()}
    def check_scopes(claims, config) do
      required = Keyword.get(config, :required_scopes, [])

      granted =
        case claims["scope"] || claims["scp"] do
          scope when is_binary(scope) -> MapSet.new(String.split(scope))
          scopes when is_list(scopes) -> MapSet.new(scopes)
          _ -> MapSet.new()
        end

      case Enum.reject(required, &MapSet.member?(granted, &1)) do
        [] -> :ok
        missing -> {:error, %{code: :insufficient_scope, detail: missing}}
      end
    end

    defp now_seconds, do: System.system_time(:second)
    defp monotonic_seconds, do: System.monotonic_time(:second)

    # S42 self-classification for the drift court
    # (test/ash_a2a/semantic_refusal_test.exs): every emitted code gets an
    # explicit class. Config/source-availability failures block rather than
    # refuse; token/claim/key validation failures are identity refusals;
    # scope shortfalls are bounds refusals.
    def __sa2a_refusal_codes__ do
      %{
        unconfigured_scheme: :blocked_resource,
        validator_crashed: :blocked_resource,
        missing_secret: :blocked_resource,
        missing_jwks: :blocked_resource,
        jwks_error: :blocked_resource,
        discovery_error: :blocked_resource,
        introspection_error: :blocked_resource,
        invalid_api_key: :refused_identity,
        invalid_token: :refused_identity,
        malformed_token: :refused_identity,
        algorithm_mismatch: :refused_identity,
        unsupported_algorithm: :refused_identity,
        bad_signature: :refused_identity,
        invalid_jwk: :refused_identity,
        unsupported_jwk_type: :refused_identity,
        unknown_kid: :refused_identity,
        missing_claim: :refused_identity,
        invalid_claim: :refused_identity,
        invalid_issuer: :refused_identity,
        invalid_audience: :refused_identity,
        token_expired: :refused_identity,
        token_not_yet_valid: :refused_identity,
        token_inactive: :refused_identity,
        insufficient_scope: :refused_bounds,
        invalid_client_cert: :refused_identity
      }
    end
  end

  defmodule AshA2A.Protocol.Plug.SecurityValidators.JwksCacheOwner do
    @moduledoc """
    Long-lived owner of the `:a2a_jwks_cache` ETS table.

    Add `AshA2A.Protocol.Plug.SecurityValidators.JwksCacheOwner` to a supervision
    tree to have the table supervised; without that, `ensure_started/0` starts
    one unlinked instance on first use. Either way the table is never owned by a
    request process.
    """
    use GenServer

    @table :a2a_jwks_cache

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

    @doc "Starts the owner unlinked if it is not already running."
    @spec ensure_started() :: :ok | {:error, term()}
    def ensure_started do
      case GenServer.start(__MODULE__, :ok, name: __MODULE__) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end

    @impl GenServer
    def init(:ok) do
      :ets.new(@table, [:named_table, :public, read_concurrency: true])
      {:ok, :ok}
    end
  end
end
