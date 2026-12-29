if Code.ensure_loaded?(Plug) do
  defmodule AshA2A.Protocol.Plug.OIDCDiscovery do
    @moduledoc """
    OIDC discovery with a TTL cache.

    Fetches `{issuer}/.well-known/openid-configuration`, checks the document's
    `issuer` equals the requested issuer (OIDC Discovery 1.0 section 4.3), resolves
    `jwks_uri`, and fetches the JWKS. Documents and JWKS are cached in a bounded
    ETS table (up to 128 entries) for `:ttl` seconds (default 300).

        {:ok, jwks} = OIDCDiscovery.jwks("https://idp.example.com")

        # feed the existing JWKS verification
        config = OIDCDiscovery.verifier_config("https://idp.example.com", audience: "a2a")
        SecurityValidators.verify_jwt(token, config)

    Options: `:ttl` (seconds), `:force` (bypass cache).

    ## Egress policy

    The discovery URL and the document-derived `jwks_uri` are admitted by
    `AshA2A.Protocol.FetchPolicy` (https required; private, loopback,
    link-local and metadata ranges refused) and redirects are never followed.
    Opt out with `config :ash_a2a, :fetch_policy, oidc_discovery:
    [require_https: false, block_private_ips: false]`.
    """

    alias AshA2A.Protocol.FetchPolicy

    @default_ttl 300
    @max_entries 128
    @cache_table __MODULE__

    @type error :: %{code: atom(), detail: term()}

    @doc "Discovery document for `issuer`."
    @spec discover(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
    def discover(issuer, opts \\ []) when is_binary(issuer) do
      cached({:doc, issuer}, opts, fn -> fetch_doc(issuer) end)
    end

    @doc "`jwks_uri` advertised by `issuer`."
    @spec jwks_uri(String.t(), keyword()) :: {:ok, String.t()} | {:error, error()}
    def jwks_uri(issuer, opts \\ []) do
      with {:ok, doc} <- discover(issuer, opts) do
        case doc["jwks_uri"] do
          uri when is_binary(uri) and uri != "" -> {:ok, uri}
          _ -> {:error, %{code: :discovery_error, detail: "document has no jwks_uri"}}
        end
      end
    end

    @doc "JWKS for `issuer` (discovery -> jwks_uri -> fetch), cached."
    @spec jwks(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
    def jwks(issuer, opts \\ []) do
      with {:ok, uri} <- jwks_uri(issuer, opts) do
        cached({:jwks, uri}, opts, fn -> fetch_jwks(uri) end)
      end
    end

    @doc """
    Keyword config for `AshA2A.Protocol.Plug.SecurityValidators.verify_jwt/2`:
    `jwks:` resolved via discovery, `issuer:` pinned, `algorithms: "RS256"`, plus `extra`.
    """
    @spec verifier_config(String.t(), keyword()) :: {:ok, keyword()} | {:error, error()}
    def verifier_config(issuer, extra \\ []) do
      {opts, extra} = Keyword.split(extra, [:ttl, :force])

      with {:ok, jwks} <- jwks(issuer, opts) do
        {:ok,
         Keyword.merge([algorithms: "RS256", issuer: issuer], extra) |> Keyword.put(:jwks, jwks)}
      end
    end

    @doc "Drops every cached discovery document and JWKS."
    @spec clear() :: :ok
    def clear do
      case :ets.whereis(@cache_table) do
        :undefined ->
          :ok

        table ->
          :ets.delete_all_objects(table)
          :ok
      end
    end

    # -- internals ---------------------------------------------------------------

    defp ensure_table do
      case :ets.whereis(@cache_table) do
        :undefined ->
          try do
            :ets.new(@cache_table, [:public, :named_table, :set, read_concurrency: true])
          rescue
            ArgumentError -> @cache_table
          end

        table ->
          table
      end
    end

    defp cached(key, opts, fun) do
      table = ensure_table()
      ttl = Keyword.get(opts, :ttl, @default_ttl)
      now = System.monotonic_time(:second)
      force? = Keyword.get(opts, :force, false)

      case not force? && :ets.lookup(table, key) do
        [{^key, value, at, expires_at, _seq}] when now - at < ttl and expires_at > now ->
          {:ok, value}

        _ ->
          with {:ok, value} <- fun.() do
            put_cached(table, key, value, now, ttl)
            {:ok, value}
          end
      end
    end

    defp put_cached(table, key, value, now, ttl) do
      if ttl > 0 do
        seq = System.unique_integer([:monotonic])
        :ets.insert(table, {key, value, now, now + ttl, seq})
        prune_expired(table, key, now)
        prune_to_cap(table, key)
      else
        :ets.delete(table, key)
      end

      :ok
    end

    defp prune_expired(table, keep_key, now) do
      :ets.select_delete(table, [
        {{:"$1", :_, :_, :"$2", :_}, [{:andalso, {:"=/=", :"$1", keep_key}, {:"=<", :"$2", now}}],
         [true]}
      ])
    end

    defp prune_to_cap(table, keep_key) do
      case :ets.info(table, :size) do
        size when is_integer(size) and size > @max_entries ->
          over = size - @max_entries

          table
          |> :ets.tab2list()
          |> Enum.reject(fn {k, _, _, _, _} -> k == keep_key end)
          |> Enum.sort_by(fn {_, _, at, _, seq} -> {at, seq} end)
          |> Enum.take(over)
          |> Enum.each(fn {k, _, _, _, _} -> :ets.delete(table, k) end)

        _ ->
          :ok
      end
    end

    defp fetch_doc(issuer) do
      url = String.trim_trailing(issuer, "/") <> "/.well-known/openid-configuration"

      with {:ok, pin} <- admit(url, :discovery_error) do
        do_fetch_doc(url, pin, issuer)
      end
    end

    # Discovery documents and JWKS are capped at 1 MB; the connect target is
    # the admitted IP (FetchPolicy.fetch/5).
    @max_doc_bytes 1_048_576

    defp admit(url, code) do
      case FetchPolicy.admit_pinned(url, :oidc_discovery) do
        {:ok, pin} -> {:ok, pin}
        err -> {:error, FetchPolicy.error_map(err, code)}
      end
    end

    defp too_large(code, max),
      do: {:error, %{code: code, detail: "response body exceeds #{max} bytes"}}

    defp do_fetch_doc(url, pin, issuer) do
      case FetchPolicy.fetch(:get, url, pin, @max_doc_bytes) do
        {:error, {:refused_fetch_too_large, max}} ->
          too_large(:discovery_error, max)

        {:ok, %Req.Response{status: 200, body: %{"issuer" => ^issuer} = doc}} ->
          {:ok, doc}

        {:ok, %Req.Response{status: 200, body: %{"issuer" => _other}}} ->
          {:error, %{code: :discovery_error, detail: "issuer mismatch"}}

        {:ok, %Req.Response{status: 200}} ->
          {:error, %{code: :discovery_error, detail: "invalid discovery document"}}

        {:ok, %Req.Response{status: status}} ->
          {:error, %{code: :discovery_error, detail: "discovery endpoint returned #{status}"}}

        {:error, _err} ->
          {:error, %{code: :discovery_error, detail: "discovery fetch failed"}}
      end
    end

    defp fetch_jwks(uri) do
      with {:ok, pin} <- admit(uri, :jwks_error) do
        do_fetch_jwks(uri, pin)
      end
    end

    defp do_fetch_jwks(uri, pin) do
      case FetchPolicy.fetch(:get, uri, pin, @max_doc_bytes) do
        {:error, {:refused_fetch_too_large, max}} ->
          too_large(:jwks_error, max)

        {:ok, %Req.Response{status: 200, body: %{"keys" => keys} = jwks}} when is_list(keys) ->
          {:ok, jwks}

        {:ok, %Req.Response{status: 200}} ->
          {:error, %{code: :jwks_error, detail: "invalid JWKS document"}}

        {:ok, %Req.Response{status: status}} ->
          {:error, %{code: :jwks_error, detail: "JWKS endpoint returned #{status}"}}

        {:error, _err} ->
          {:error, %{code: :jwks_error, detail: "jwks fetch failed"}}
      end
    end
  end
end
