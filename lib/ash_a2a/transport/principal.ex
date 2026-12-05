# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Transport.Principal do
  @moduledoc """
  Stable, non-leaking owner key for a transport-verified caller identity.

  Task ownership (SEC-01) compares the principal that created a task with the
  principal asking to read, continue, cancel or list it. The key must be:

    * derived only from the verified identity `AshA2A.Protocol.Plug.Auth` produced
      (`metadata["a2a.auth"][:identity]`, atom-keyed; see
      `AshA2A.Agent`'s `verified_auth_identity/1` for why the string-keyed
      shape a remote caller can forge is never accepted);
    * stable across token refresh, so it is built from explicit subject
      claims, never from the whole identity map;
    * free of credential material: it never `inspect/1`s the identity, so a
      raw token or volatile claim inside the map cannot reach a task, a log
      or a telemetry event through this key (SEC-06, transport side).

  Claims are configurable with `config :ash_a2a, :principal_claims, [:iss,
  :sub]`: every listed claim must be present, and the key is their values
  joined with `"|"`. The default (no config) is the first present of
  `:sub`, `:id` (atom or string key), scoped by `:iss` when present (the
  same subject from two issuers is two principals). An identity map carrying none of the
  claims is keyed by a SHA-256 digest of its canonical term encoding -- still
  deterministic and non-leaking, but not refresh-stable, so ownership fails
  closed on refresh for such identities rather than open.
  """

  @default_claims [:sub, :id]

  @typedoc "`:anonymous` when no verified identity is present."
  @type key :: String.t() | :anonymous

  @doc """
  Owner key for the verified identity carried in a call/task `metadata` map.

      iex> AshA2A.Transport.Principal.from_metadata(%{"a2a.auth" => %{identity: %{sub: "u1", token: "t"}}})
      "sub:u1"

      iex> AshA2A.Transport.Principal.from_metadata(%{"a2a.auth" => %{"identity" => %{"sub" => "u1"}}})
      "sub:u1"

      iex> AshA2A.Transport.Principal.from_metadata(%{"a2a.auth" => "not-a-map"})
      :anonymous

  The string-keyed `"identity"` shape is the wire round trip of the verified
  atom-keyed one (lane V8-Q6-f). It is accepted here because every transport
  entry point (`AshA2A.Transport.Plug`, `AshA2A.Transport.HTTPJson`,
  `AshA2A.A2ATransport.Plug`) drops any client-supplied `"a2a.auth"` and
  rebinds the verified one before this module sees the metadata; callers that
  read metadata straight from an untrusted body must not use this function.
  """
  @spec from_metadata(term()) :: key()
  def from_metadata(%{} = metadata) do
    case Map.get(metadata, "a2a.auth") do
      # In-process calls pass atom-keyed maps; the wire JSON-RPC round trip
      # (lane V8-Q6-f) stringifies every key, so the wire shape must resolve
      # to the SAME principal or every wire caller lands :anonymous.
      %{identity: identity} -> key(identity)
      %{"identity" => identity} -> key(identity)
      _other -> :anonymous
    end
  end

  def from_metadata(_metadata), do: :anonymous

  @doc """
  Whether anonymous callers are admitted. A boolean `:allow_anonymous` in
  `opts` (map or keyword) wins; absent/nil falls back to
  `config :ash_a2a, :allow_anonymous` (default `false`; non-`true` junk is
  `false`). Resolved at call time.
  """
  @spec allow_anonymous?(map() | keyword() | term()) :: boolean()
  def allow_anonymous?(opts) do
    case opt(opts, :allow_anonymous) do
      value when is_boolean(value) -> value
      _absent -> Application.get_env(:ash_a2a, :allow_anonymous, false) == true
    end
  end

  defp opt(%{} = opts, key), do: Map.get(opts, key)

  defp opt(opts, key) when is_list(opts),
    do: if(Keyword.keyword?(opts), do: Keyword.get(opts, key))

  defp opt(_opts, _key), do: nil

  @doc """
  Fail-closed caller gate: returns `conn` unchanged when anonymous callers are
  allowed (`allow_anonymous?/1`) or a verified identity is bound at
  `conn.private[:a2a][:auth]`; otherwise halts with a 401 carrying
  `www-authenticate: Bearer realm="a2a"` and the unauthenticated body in
  `format`.
  """
  @spec require_caller(Plug.Conn.t(), map() | keyword(), :jsonrpc | :http_json) :: Plug.Conn.t()
  def require_caller(conn, opts, format \\ :jsonrpc) do
    if allow_anonymous?(opts) or identified?(conn) do
      conn
    else
      conn
      |> Plug.Conn.put_resp_header("www-authenticate", ~s(Bearer realm="a2a"))
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(401, AshA2A.Protocol.Plug.Auth.unauthenticated_body(format))
      |> Plug.Conn.halt()
    end
  end

  defp identified?(conn) do
    case conn.private |> Map.get(:a2a, %{}) |> Map.get(:auth) do
      %{identity: id} when not is_nil(id) -> true
      _ -> false
    end
  end

  @tenant_keys ["ash_a2a.tenant", "a2a.tenant"]

  @doc """
  Tenant carried in a call/task `metadata` map (`"ash_a2a.tenant"`, then
  `"a2a.tenant"`), or `nil` when absent/empty. Transports (HTTP+JSON path
  tenant, gRPC request `tenant`, JSON-RPC `params.tenant`) bind it AFTER
  dropping any client-supplied value in the same position as `"a2a.auth"`.

      iex> AshA2A.Transport.Principal.tenant(%{"ash_a2a.tenant" => "acme"})
      "acme"

      iex> AshA2A.Transport.Principal.tenant(%{"ash_a2a.tenant" => ""})
      nil

      iex> AshA2A.Transport.Principal.tenant(%{})
      nil
  """
  @spec tenant(term()) :: String.t() | nil
  def tenant(%{} = metadata) do
    Enum.find_value(@tenant_keys, fn k ->
      case Map.get(metadata, k) do
        t when is_binary(t) and t != "" -> t
        _ -> nil
      end
    end)
  end

  def tenant({_key, tenant}) when is_binary(tenant) and tenant != "", do: tenant
  def tenant(_other), do: nil

  @doc """
  Tenant-aware principal: `key` unchanged when `tenant` is `nil` (default
  behaviour), `{key, tenant}` otherwise. Accepted by the owner-scoped reads in
  `AshA2A.Transport.Runtime`.

      iex> AshA2A.Transport.Principal.scope("sub:u1", nil)
      "sub:u1"

      iex> AshA2A.Transport.Principal.scope("sub:u1", "acme")
      {"sub:u1", "acme"}
  """
  @spec scope(key(), String.t() | nil) :: key() | {key(), String.t()}
  def scope(key, nil), do: key
  def scope(key, tenant) when is_binary(tenant), do: {key, tenant}

  @doc """
  Owner key for a verified identity value (the `:identity` field itself).

      iex> AshA2A.Transport.Principal.key(nil)
      :anonymous

      iex> "id:" <> digest = AshA2A.Transport.Principal.key("alice")
      iex> byte_size(digest)
      16

      iex> AshA2A.Transport.Principal.key(%{sub: "u|iss:evil"})
      "sub:u%7Ciss:evil"

      iex> AshA2A.Transport.Principal.key(%{"id" => "u2", "exp" => 1})
      "id:u2"

      iex> AshA2A.Transport.Principal.key(%{sub: "u1", iss: "https://idp-a"})
      "sub:u1|iss:https://idp-a"
  """
  @spec key(term()) :: key()
  def key(nil), do: :anonymous
  def key({key, _tenant}) when is_binary(key) or key == :anonymous, do: key
  # A bare binary identity is typically the raw bearer credential: never embed
  # it, key by a SHA-256 prefix instead.
  def key(identity) when is_binary(identity) do
    "id:" <> hmac_hex("bearer", identity, 16)
  end

  def key(identity) when is_map(identity) do
    scope = scheme_scope(identity)
    identity = unwrap(identity)

    if unidentified_key?(identity) do
      unidentified_key(identity, scope)
    else
      case Application.get_env(:ash_a2a, :principal_claims) do
        claims when is_list(claims) and claims != [] ->
          all_claims(identity, claims, scope)

        _default ->
          identity |> first_claim(@default_claims, scope) |> scope_issuer(identity)
      end
    end
  end

  def key(identity), do: digest(identity, "term")

  # Scheme/issuer scope folded into keyed digests (never into readable
  # `sub:`/`id:` keys, whose format is pinned): an API-key digest and a JWT
  # digest over equal bytes can never collide.
  defp scheme_scope(identity) do
    kind = AshA2A.MetadataKey.get(identity, :scheme_kind)
    scheme = AshA2A.MetadataKey.get(identity, :scheme)
    iss = AshA2A.MetadataKey.get(identity, :iss)
    inspect({kind, scheme, iss})
  end

  # Keyed HMAC-SHA256, domain-separated by `domain`. Same secret precedence as
  # the API-key identity path in `AshA2A.Protocol.Plug.SecurityValidators`
  # (`:api_key_identity_secret`, then `:standing_ledger_key`, then per-VM
  # random); that accessor is private, so the precedence is mirrored here.
  defp hmac_hex(domain, data, len) do
    :crypto.mac(:hmac, :sha256, identity_secret(), [domain, 0, data])
    |> Base.encode16(case: :lower)
    |> binary_part(0, len)
  end

  defp identity_secret do
    case Application.get_env(:ash_a2a, :api_key_identity_secret) do
      secret when is_binary(secret) and byte_size(secret) >= 16 ->
        secret

      _ ->
        case Application.get_env(:ash_a2a, :standing_ledger_key) do
          ledger when is_binary(ledger) and byte_size(ledger) >= 16 ->
            :crypto.mac(:hmac, :sha256, ledger, "ash_a2a/principal_identity/v1")

          _ ->
            vm_random_secret()
        end
    end
  end

  defp vm_random_secret do
    flag = {__MODULE__, :principal_identity_secret}

    case :persistent_term.get(flag, nil) do
      nil ->
        :global.trans(
          {:ash_a2a_principal_secret, self()},
          fn ->
            case :persistent_term.get(flag, nil) do
              nil ->
                secret = :crypto.strong_rand_bytes(32)
                :persistent_term.put(flag, secret)
                secret

              secret ->
                secret
            end
          end,
          [node()]
        )
        |> case do
          secret when is_binary(secret) -> secret
          _ -> :persistent_term.get(flag, nil) || vm_random_secret()
        end

      secret ->
        secret
    end
  end

  # `Auth.build_identity/2` wraps the verifier result as
  # `%{scheme: name, identity: inner}`; the subject claims live in `inner`.
  # Descend while the outer map carries no subject claim of its own.
  defp unwrap(identity) do
    if claim(identity, :sub) == nil and claim(identity, :id) == nil do
      case AshA2A.MetadataKey.get(identity, :identity) do
        inner when is_map(inner) -> unwrap(inner)
        _other -> identity
      end
    else
      identity
    end
  end

  # An API-key result (`scheme_kind: :key`) with no `sub`/`id` cannot be told
  # apart from any other configured key.
  defp unidentified_key?(identity) do
    AshA2A.MetadataKey.get(identity, :scheme_kind) in [:key, "key"] and
      claim(identity, :sub) == nil and claim(identity, :id) == nil
  end

  # Documented owner `"key_unidentified:<digest>"`: deterministic, never equal
  # to an identified owner (`sub:`/`id:`/`h:` prefixes), shared only among
  # unidentified key callers. The verifier must supply an `id` (HMAC-keyed
  # digest of the matched key) to get a distinct owner per key.
  defp unidentified_key(identity, scope) do
    warn_unidentified_once()

    "key_unidentified:" <>
      hmac_hex(
        "unidentified_key",
        [scope, 0, :erlang.term_to_binary(identity, [:deterministic])],
        16
      )
  end

  defp warn_unidentified_once do
    flag = {__MODULE__, :warned_unidentified_key}

    if :persistent_term.get(flag, false) == false do
      :persistent_term.put(flag, true)

      require Logger

      Logger.warning(
        "ash_a2a: API-key caller has no identity (`id`/`sub`); all such callers share one " <>
          "owner. Have the verifier return an `id` derived from the matched key."
      )
    end

    :ok
  end

  defp all_claims(identity, claims, scope) do
    values = Enum.map(claims, &claim(identity, &1))

    if Enum.all?(values, &(&1 != nil)) do
      Enum.map_join(Enum.zip(claims, values), "|", fn {c, v} -> "#{c}:#{escape(v)}" end)
    else
      digest(identity, scope)
    end
  end

  defp first_claim(identity, claims, scope) do
    Enum.find_value(claims, digest(identity, scope), fn c ->
      case claim(identity, c) do
        nil -> nil
        value -> "#{c}:#{escape(value)}"
      end
    end)
  end

  # The same `sub` from two issuers is two principals: when the identity
  # carries `:iss`, the default key is scoped by it.
  defp scope_issuer("h:" <> _ = digest, _identity), do: digest

  defp scope_issuer(key, identity) do
    case claim(identity, :iss) do
      nil -> key
      iss -> key <> "|iss:" <> escape(iss)
    end
  end

  defp claim(identity, claim) when is_atom(claim) do
    case AshA2A.MetadataKey.get(identity, claim) do
      value when is_binary(value) and value != "" -> value
      value when is_integer(value) -> Integer.to_string(value)
      value when is_atom(value) and value not in [nil, true, false] -> Atom.to_string(value)
      _other -> nil
    end
  end

  # `|` delimits claims and `%` is the escape char, so a claim value can never
  # forge a second claim ("u|iss:evil" cannot collide with sub=u, iss=evil).
  defp escape(value) do
    value |> String.replace("%", "%25") |> String.replace("|", "%7C")
  end

  defp digest(identity, scope) do
    "h:" <>
      hmac_hex("digest", [scope, 0, :erlang.term_to_binary(identity, [:deterministic])], 64)
  end
end
