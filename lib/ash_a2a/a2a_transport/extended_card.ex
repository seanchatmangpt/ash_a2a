# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.A2ATransport.ExtendedCard do
  @moduledoc """
  `agent/getAuthenticatedExtendedCard` for authenticated callers.

  The caller identity is the one `AshA2A.Protocol.Plug.Auth` verified and stored in
  `conn.private[:a2a][:auth]`; this module never authenticates anything
  itself. Outcomes (fail closed):

    * no `:extended_card` provider configured on the plug -> JSON-RPC
      `-32007` (AuthenticatedExtendedCardNotConfigured);
    * provider configured but no verified identity on the conn -> HTTP 401
      with JSON-RPC `-32600` and `data: "authentication required"`;
    * provider returns `{:error, reason}` or anything other than
      `{:ok, map}` -> `-32007` with the reason as data (the public card is
      never substituted);
    * `{:ok, card}` -> JSON-RPC success whose result is `card`, with the same
      internal credential keys the task path strips
      (`AshA2A.A2ATransport.Ownership.strip_wire/1`:
      `"a2a.auth"`, `"ash_a2a.owner"`, `:stream`) removed from the card map
      recursively before it is encoded and served. A provider cannot stream
      credentials onto the wire by embedding them in the output card.

  A provider is `(identity :: map(), public_card :: map()) -> {:ok, map()} |
  {:error, term()}` or `{module, function, extra_args}` called as
  `module.function(identity, public_card, ...extra_args)` via
  `AshA2A.CallbackRegistry` (the `{module, function, arity}` must be a registry
  member, otherwise the provider yields `{:error, %{code: :callback_not_permitted}}`). It receives
  the encoded public card (the same map served on the well-known path) so it
  can add skills or fields for the identity rather than rebuilding the card.
  """

  import Plug.Conn

  alias AshA2A.Protocol.JSONRPC.{Error, Response}

  # The same internal key convention as `AshA2A.A2ATransport.Ownership`
  # (`@internal_keys`, kept in sync by court): the verified-caller identity,
  # the recorded owner key and the raw stream reference never reach the wire.
  @internal_keys [
    "a2a.auth",
    "ash_a2a.owner",
    "ash_a2a.tenant",
    "a2a.tenant",
    :"ash_a2a.tenant",
    :"a2a.tenant",
    :stream
  ]

  @doc "Answers `agent/getAuthenticatedExtendedCard`."
  @spec handle(Plug.Conn.t(), term(), map()) :: Plug.Conn.t()
  def handle(conn, id, %{extended_card: nil}),
    do:
      send_json(conn, 200, Response.error(id, Error.authenticated_extended_card_not_configured()))

  def handle(conn, id, opts) do
    case maybe_check_a2a_guard(conn, opts) do
      :ok ->
        case AshA2A.Protocol.Plug.Auth.get_identity(conn) do
          %{identity: principal} = identity when not is_nil(principal) ->
            case fetch_public_card(conn, opts) do
              {:ok, public} ->
                serve_extended_card(conn, id, opts, identity, public)

              {:error, {:agent_exit, _} = reason} ->
                send_json(
                  conn,
                  200,
                  Response.error(id, AshA2A.Transport.Plug.agent_unavailable_error(reason))
                )
            end

          _ ->
            conn
            |> put_resp_header("www-authenticate", "Bearer")
            |> send_json(
              401,
              Response.error(id, Error.invalid_request("authentication required"))
            )
        end

      {:error, :"0xE846"} = reason ->
        fail(conn, id, reason, "extended card a2a guard refused: 0xE846")
    end
  end

  defp serve_extended_card(conn, id, opts, identity, public) do
    with :ok <- maybe_check_quarantine_obs(conn, opts),
         {:ok, card} when is_map(card) <- call_provider(opts.extended_card, identity, public),
         {:ok, signed_card} <- try_resign(card |> strip_internal_keys(), opts) do
      # The public well-known card is served with
      # `Cache-Control: public, max-age=300`; the authenticated extended
      # card MUST NOT inherit it — its body varies per verified caller,
      # so a shared/intermediary cache hit would leak one principal's
      # card to another. Explicit here (rather than relying on Plug's
      # default) so a future handler change gets the safe default.
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> send_json(200, Response.success(id, signed_card))
    else
      {:error, :"0xE845"} = reason ->
        fail(conn, id, reason, "extended card quarantine observation refused: 0xE845")

      {:error, {:provider_raised, _redacted} = reason} ->
        fail(conn, id, reason, "extended card provider failed: provider_raised")

      {:error, {:resign_raised, _redacted} = reason} ->
        fail(conn, id, reason, "extended card signing failed")

      other ->
        fail(conn, id, other, "extended card provider failed")
    end
  end

  @doc false
  def public_card(conn, opts) do
    case fetch_public_card(conn, opts) do
      {:ok, card} -> card
      {:error, _} = err -> err
    end
  end

  defp fetch_public_card(conn, opts) do
    base_url = AshA2A.Protocol.Plug.get_base_url(conn) || opts.a2a.base_url

    card_result =
      try do
        {:ok, GenServer.call(opts.a2a.agent, :get_agent_card)}
      catch
        :exit, reason -> {:error, {:agent_exit, reason}}
      end

    case card_result do
      {:ok, card} -> {:ok, encode_public_card(card, base_url, opts)}
      {:error, _} = err -> err
    end
  end

  defp encode_public_card(card, base_url, opts) do
    # The extended card states the same served capabilities as the public
    # card (`:capability_overrides`, layered over the card's own): a card
    # answered by `GetExtendedAgentCard` cannot say `extendedAgentCard: false`.
    agent_card_opts =
      case Map.get(opts.a2a, :capability_overrides) do
        overrides when is_map(overrides) and map_size(overrides) > 0 ->
          base =
            Keyword.get(opts.a2a.agent_card_opts, :capabilities) ||
              Map.get(card, :capabilities, %{})

          Keyword.put(opts.a2a.agent_card_opts, :capabilities, Map.merge(base, overrides))

        _none ->
          opts.a2a.agent_card_opts
      end

    AshA2A.Protocol.JSON.encode_agent_card(card, [url: base_url] ++ agent_card_opts)
  end

  # The provider may have changed the card (added skills), so signatures
  # inherited from the public card are stale: always drop them, then re-sign
  # the card that is served. The key is the one the public card is signed
  # with: the plug's `:sign_with`, or `agent_card_opts[:sign_with]` (a keyword
  # with `:jwk`/`:kid` for the A2A v1.1 `AgentCardSignature` scheme or
  # `:key`/`:alg`/`:kid` for `AshA2A.Protocol.CardSigner`, or a `{key, opts}`
  # tuple). Both signing schemes fail closed (raise) when they cannot sign.
  @doc false
  def resign(card, opts) do
    card = AshA2A.Protocol.CardSigner.strip_signatures(card)
    a2a = opts.a2a
    agent_card_opts = Map.get(a2a, :agent_card_opts) || []

    sign_opts =
      signing_opts(Keyword.get(agent_card_opts, :sign_with)) ||
        signing_opts(Map.get(a2a, :sign_with))

    cond do
      is_nil(sign_opts) ->
        card

      Keyword.has_key?(sign_opts, :jwk) ->
        AshA2A.Protocol.Plug.CardServe.sign_card(card, sign_opts)

      true ->
        AshA2A.Protocol.CardSigner.sign(card, sign_opts)
    end
  end

  defp signing_opts(nil), do: nil
  defp signing_opts({key, o}) when is_list(o), do: Keyword.put(o, :key, key)

  defp signing_opts(o) when is_list(o),
    do: if(Keyword.has_key?(o, :key) or Keyword.has_key?(o, :jwk), do: o)

  defp signing_opts(_), do: nil

  # The provider's return is logged under an opaque ref via `SafeError.internal/2`
  # and never put on the wire: a fixed message is the only client-visible detail.
  defp fail(conn, id, detail, message) do
    _ = AshA2A.Transport.SafeError.internal(:extended_card_failed, detail)

    send_json(
      conn,
      200,
      Response.error(id, Error.authenticated_extended_card_not_configured(message))
    )
  end

  defp try_resign(card, opts) do
    {:ok, resign(card, opts)}
  rescue
    e -> {:error, {:resign_raised, AshA2A.Transport.SafeError.redact(e)}}
  catch
    kind, value ->
      {:error, {:resign_raised, AshA2A.Transport.SafeError.redact({kind, value})}}
  end

  defp maybe_check_a2a_guard(conn, opts) do
    a2a_private = Map.get(conn.private, :a2a)

    peer_attestation =
      if is_map(a2a_private), do: Map.get(a2a_private, :peer_attestation), else: nil

    if opts[:require_a2a_guard] || not is_nil(peer_attestation) do
      min_version =
        case opts[:min_protocol_version] || opts[:min_version] do
          v when is_binary(v) -> v
          _ -> "1.0.0"
        end

      guard_opts =
        case opts[:a2a_guard_opts] do
          list when is_list(list) -> list
          _ -> if(is_integer(opts[:now_ms]), do: [now_ms: opts[:now_ms]], else: [])
        end

      AshA2A.Genesis.Ingress.check_a2a_guard(peer_attestation, min_version, guard_opts)
    else
      :ok
    end
  end

  defp maybe_check_quarantine_obs(conn, opts) do
    a2a_private = Map.get(conn.private, :a2a)
    obs = if is_map(a2a_private), do: Map.get(a2a_private, :quarantine_obs), else: nil

    if opts[:require_quarantine_obs] == true or not is_nil(obs) do
      AshA2A.Genesis.Ingress.check_quarantine_obs(obs)
    else
      :ok
    end
  end

  defp call_provider(provider, identity, public) do
    invoke(provider, identity, public)
  rescue
    e -> {:error, {:provider_raised, AshA2A.Transport.SafeError.redact(e)}}
  catch
    kind, value ->
      {:error, {:provider_raised, AshA2A.Transport.SafeError.redact({kind, value})}}
  end

  defp invoke(fun, identity, public) when is_function(fun, 2), do: fun.(identity, public)

  defp invoke({m, f, a}, identity, public) when is_atom(m) and is_atom(f) and is_list(a),
    do: AshA2A.CallbackRegistry.invoke(m, f, [identity, public | a])

  # Deep drop of `@internal_keys` from every map in the card (the card is not a
  # task, so `Ownership.strip_wire/1`'s top-level `"metadata"`-only shape does
  # not apply -- a provider can embed credentials inside `skills`, nested
  # metadata or any other field, so the drop is recursive over maps and lists).
  defp strip_internal_keys(%{} = card),
    do: card |> Map.drop(@internal_keys) |> Map.new(fn {k, v} -> {k, strip_internal_keys(v)} end)

  defp strip_internal_keys(list) when is_list(list), do: Enum.map(list, &strip_internal_keys/1)
  defp strip_internal_keys(other), do: other

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(AshA2A.Protocol.DowngradeWire.body(conn, body)))
    |> halt()
  end
end
