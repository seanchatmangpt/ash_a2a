if Code.ensure_loaded?(Plug) and Code.ensure_loaded?(Joken) do
  defmodule AshA2A.Protocol.Plug.JWTVerifier do
    @moduledoc """
    JWT verification utilities for A2A principal authentication.

    Provides JWT verification for authenticating principals (users, agents, or
    services) accessing A2A endpoints. Signature verification is delegated to
    [Joken](https://hex.pm/packages/joken)/JOSE rather than hand-rolled crypto.

    ## Features

    - JWT signature verification via Joken (HS256)
    - Expiration (`exp`) and not-before (`nbf`) validation with clock-skew tolerance
    - Issuer and audience verification
    - Configurable required claims (default: `["sub"]`)

    ## Usage with HMAC (HS256)

        # Configure HMAC-based JWT verification
        verifier = AshA2A.Protocol.Plug.JWTVerifier.new(
          secret: "your-secret-key",
          algorithm: "HS256",
          issuer: "https://auth.example.com",
          audience: "a2a-api"
        )

        # Use with AshA2A.Protocol.Plug.Auth
        plug AshA2A.Protocol.Plug.Auth,
          schemes: %{
            "jwt_auth" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"}
          },
          verify: fn _name, token, _conn ->
            AshA2A.Protocol.Plug.JWTVerifier.verify(verifier, token)
          end

    ## Configuration Options

    - `:secret` — HMAC secret key (for HS256)
    - `:algorithm` — Signature algorithm: "HS256" (default: "HS256")
    - `:issuer` — Expected issuer claim (optional)
    - `:audience` — Expected audience claim (optional)
    - `:required_claims` — List of claim names that must be present (default: `["sub"]`)
    - `:clock_skew` — Allowed clock skew in seconds (default: 60)
    - `:require_exp` — Refuse tokens without an `exp` claim (default: `true`; pass
      `false` to opt out and accept non-expiring tokens)

    This module is only compiled when both `:plug` and `:joken` are available.
    """

    @type verifier :: %{
            secret: String.t() | nil,
            algorithm: String.t(),
            issuer: String.t() | nil,
            audience: String.t() | nil,
            required_claims: [String.t()],
            clock_skew: non_neg_integer(),
            require_exp: boolean(),
            jwks: map() | nil,
            oidc_issuer: String.t() | nil,
            jwks_ttl: non_neg_integer()
          }

    @type claim_map :: %{String.t() => any()}

    @doc """
    Creates a new JWT verifier configuration.

    Accepts a keyword list of options. See the module documentation for
    the full list of supported keys.

    ## Examples

        iex> v = AshA2A.Protocol.Plug.JWTVerifier.new(secret: "s3cret")
        iex> v.algorithm
        "HS256"
        iex> v.required_claims
        ["sub"]

        iex> v = AshA2A.Protocol.Plug.JWTVerifier.new(secret: "s", issuer: "iss", clock_skew: 120)
        iex> {v.issuer, v.clock_skew}
        {"iss", 120}
    """
    @spec new(keyword()) :: verifier()
    def new(opts) when is_list(opts) do
      %{
        secret: Keyword.get(opts, :secret),
        algorithm: Keyword.get(opts, :algorithm, "HS256"),
        issuer: Keyword.get(opts, :issuer),
        audience: Keyword.get(opts, :audience),
        required_claims: Keyword.get(opts, :required_claims, ["sub"]),
        clock_skew: Keyword.get(opts, :clock_skew, 60),
        require_exp: Keyword.get(opts, :require_exp) != false,
        jwks: Keyword.get(opts, :jwks),
        oidc_issuer: Keyword.get(opts, :oidc_issuer),
        jwks_ttl: Keyword.get(opts, :jwks_ttl, 300)
      }
    end

    @doc """
    Verifies a JWT token and returns the claims.

    Performs the following checks in order:

    1. Decodes and validates the JWT header (algorithm match)
    2. Verifies the cryptographic signature via Joken
    3. Validates required claims, issuer, audience, expiration, and not-before

    Returns `{:ok, claims}` on success or `{:error, reason}` with a
    human-readable description of what failed.

    ## Examples

        verifier = AshA2A.Protocol.Plug.JWTVerifier.new(secret: "my-secret")

        case AshA2A.Protocol.Plug.JWTVerifier.verify(verifier, token) do
          {:ok, claims} -> IO.inspect(claims["sub"])
          {:error, reason} -> IO.puts("Auth failed: \#{reason}")
        end
    """
    @spec verify(verifier(), String.t()) :: {:ok, claim_map()} | {:error, String.t()}
    def verify(%{algorithm: "RS256"} = config, token) when is_binary(token) do
      alias AshA2A.Protocol.Plug.{OIDCDiscovery, SecurityValidators}

      jwks_result =
        case {Map.get(config, :jwks), Map.get(config, :oidc_issuer)} do
          {%{} = jwks, _} ->
            {:ok, jwks}

          {_, issuer} when is_binary(issuer) ->
            OIDCDiscovery.jwks(issuer, ttl: Map.get(config, :jwks_ttl, 300))

          _ ->
            {:error, %{detail: "no JWKS or OIDC issuer configured for RS256"}}
        end

      with {:ok, jwks} <- jwks_result do
        cfg =
          [
            jwks: jwks,
            algorithms: "RS256",
            required_claims: Map.get(config, :required_claims, ["sub"]),
            clock_skew: Map.get(config, :clock_skew, 60),
            require_exp: Map.get(config, :require_exp) != false
          ]
          |> maybe_put(:issuer, Map.get(config, :issuer) || Map.get(config, :oidc_issuer))
          |> maybe_put(:audience, Map.get(config, :audience))

        case SecurityValidators.verify_jwt(token, cfg) do
          {:ok, claims} -> {:ok, claims}
          {:error, %{detail: _}} -> {:error, "RS256 verification failed"}
        end
      else
        {:error, %{detail: _}} -> {:error, "JWKS unavailable"}
      end
    end

    def verify(config, token) when is_binary(token) do
      with {:ok, header} <- peek_header(token),
           :ok <- verify_algorithm(header, config),
           {:ok, signer} <- build_signer(config),
           {:ok, claims} <- verify_signature(token, signer),
           :ok <- validate_claims(claims, config) do
        {:ok, claims}
      end
    end

    def verify(_config, _token), do: {:error, "invalid JWT format"}

    defp maybe_put(kw, _key, nil), do: kw
    defp maybe_put(kw, key, value), do: Keyword.put(kw, key, value)

    # -- Signature (delegated to Joken) -----------------------------------------

    defp peek_header(token) do
      case Joken.peek_header(token) do
        {:ok, header} -> {:ok, header}
        {:error, _} -> {:error, "invalid JWT format"}
      end
    rescue
      _ -> {:error, "invalid JWT format"}
    end

    defp verify_algorithm(header, config) do
      expected_alg = Map.get(config, :algorithm, "HS256")

      case Map.get(header, "alg") do
        alg when not is_binary(alg) ->
          {:error, "invalid JWT format"}

        ^expected_alg ->
          :ok

        alg ->
          {:error, "algorithm mismatch: expected #{expected_alg}, got #{alg}"}
      end
    end

    defp build_signer(config) do
      algorithm = Map.get(config, :algorithm, "HS256")
      secret = Map.get(config, :secret)

      case {algorithm, secret} do
        {_alg, s} when s in [nil, ""] ->
          {:error, "no secret key configured for HMAC verification"}

        {"HS256", s} when is_binary(s) ->
          {:ok, Joken.Signer.create("HS256", s)}

        {"HS256", _s} ->
          {:error, "no secret key configured for HMAC verification"}

        {alg, _s} ->
          {:error, "unsupported algorithm: #{alg}"}
      end
    end

    defp verify_signature(token, signer) do
      case Joken.verify(token, signer) do
        {:ok, claims} -> {:ok, claims}
        {:error, _reason} -> {:error, "signature verification failed"}
      end
    end

    # -- Claims (not security-sensitive crypto) ---------------------------------

    defp validate_claims(claims, config) do
      clock_skew = Map.get(config, :clock_skew, 60)

      with :ok <- validate_required_claims(claims, Map.get(config, :required_claims, ["sub"])),
           :ok <- validate_issuer(claims, Map.get(config, :issuer)),
           :ok <- validate_audience(claims, Map.get(config, :audience)),
           :ok <-
             validate_expiration(claims, clock_skew, Map.get(config, :require_exp) != false),
           :ok <- validate_not_before(claims, clock_skew) do
        :ok
      end
    end

    defp validate_required_claims(claims, required) do
      missing =
        Enum.reject(required, fn claim ->
          case Map.fetch(claims, claim) do
            {:ok, nil} -> false
            {:ok, val} when is_binary(val) -> String.trim(val) != ""
            {:ok, _val} -> true
            :error -> false
          end
        end)

      case missing do
        [] -> :ok
        missing -> {:error, "missing required claims: #{Enum.join(missing, ", ")}"}
      end
    end

    defp validate_issuer(_claims, nil), do: :ok

    defp validate_issuer(claims, expected_issuer) do
      case Map.get(claims, "iss") do
        ^expected_issuer -> :ok
        _ -> {:error, "issuer mismatch"}
      end
    end

    defp validate_audience(_claims, nil), do: :ok

    defp validate_audience(claims, expected_audience) do
      case Map.get(claims, "aud") do
        ^expected_audience ->
          :ok

        audiences when is_list(audiences) ->
          if expected_audience in audiences do
            :ok
          else
            {:error, "audience mismatch"}
          end

        _ ->
          {:error, "audience mismatch"}
      end
    end

    defp validate_expiration(claims, clock_skew, require_exp) do
      case Map.get(claims, "exp") do
        nil ->
          if require_exp != false, do: {:error, "missing required claims: exp"}, else: :ok

        exp when is_number(exp) ->
          now = System.system_time(:second)

          if exp + clock_skew >= now do
            :ok
          else
            {:error, "token expired"}
          end

        _ ->
          {:error, "invalid exp claim"}
      end
    end

    defp validate_not_before(claims, clock_skew) do
      case Map.get(claims, "nbf") do
        nil ->
          :ok

        nbf when is_number(nbf) ->
          now = System.system_time(:second)

          if nbf - clock_skew <= now do
            :ok
          else
            {:error, "token not yet valid"}
          end

        _ ->
          {:error, "invalid nbf claim"}
      end
    end
  end
end
