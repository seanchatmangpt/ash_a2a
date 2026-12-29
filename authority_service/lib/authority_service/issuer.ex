defmodule AuthorityService.Issuer do
  @moduledoc """
  Issue-only core. Serialized through one process so journal order equals issuance order.

  `issue/3` takes a decoded wire request (string keys):

      %{"effect" => b64url canonical bytes, "effect_digest" => "sha512:..", "audience" =>
        actuator id, "generation" => n, "approvals" => [%{"envelope" => map, "message" => b64url}]}

  and returns `{:ok, %{"envelope", "message"}}` (an ActuationCertificate in the SA2A signed
  message form, audience = actuator id) or `{:refused, code, detail}`. The service never
  executes effects and holds no actuator credentials. Crypto standing (Sa2aCrypto) is
  certified evidence; this module decides issuance from standing + policy.

  Refusal codes: `:malformed_request`, `:digest_mismatch`, `:malformed_effect`,
  `:non_canonical_effect`, `:unknown_effect_class`, `:already_issued`,
  `:window_invalid` (a requested `"window"` outside the policy bounds, see below),
  `:audience_not_registered` (request named an audience other than the server-side registered
  actuator identity), `:audience_unconfigured`, `:approver_revoked_during_issuance`,
  `:insufficient_approvals` (detail = per-approval refusal codes), `:journal_failed`,
  `:sign_failed`.
  """
  use GenServer
  alias AuthorityService.{Config, Journal, Policy}
  alias Sa2aCrypto.{Envelope, SignedMessage}

  @max_effect_bytes 16_384

  @channel_error_codes %{
    no_response: :channel_no_response,
    timeout: :channel_timeout,
    unavailable: :channel_unavailable,
    rejected: :channel_rejected,
    declined: :channel_declined,
    denied: :channel_denied,
    error: :channel_error
  }

  @approval_standing_errors %{
    malformed_envelope: :approval_malformed_envelope,
    unsupported_algorithm: :approval_unsupported_algorithm,
    unsupported_suite: :approval_unsupported_suite,
    profile_mismatch: :approval_profile_mismatch,
    profile_downgrade: :approval_profile_downgrade,
    unknown_kid: :approval_unknown_kid,
    key_pre_activation: :approval_key_pre_activation,
    key_suspended: :approval_key_suspended,
    key_deactivated: :approval_key_deactivated,
    key_compromised: :approval_key_compromised,
    key_destroyed: :approval_key_destroyed,
    key_expired: :approval_key_expired,
    alg_mismatch: :approval_alg_mismatch,
    kid_key_mismatch: :approval_kid_key_mismatch,
    bad_key: :approval_bad_key,
    audience_required: :approval_audience_required,
    wrong_audience: :approval_wrong_audience,
    not_yet_valid: :approval_not_yet_valid,
    expired: :approval_expired,
    bad_domain: :approval_bad_domain,
    malformed_message: :approval_malformed_message,
    message_envelope_mismatch: :approval_message_envelope_mismatch,
    digest_mismatch: :approval_digest_mismatch,
    bad_signature: :approval_bad_signature
  }

  def start_link(opts) do
    config = Keyword.fetch!(opts, :config)

    gen_opts =
      case Keyword.get(opts, :name) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(__MODULE__, config, gen_opts)
  end

  @spec issue(GenServer.server(), map(), keyword()) ::
          {:ok, map()} | {:refused, atom(), list()}
  def issue(server, request, opts \\ []) do
    GenServer.call(server, {:issue, request, Keyword.get(opts, :now)}, 15_000)
  end

  @doc """
  Maps an issued `%{"envelope", "message"}` certificate to the actuator's certificate map
  (`Actuator.Certificate` key set: `v effect_digest principal policy_epoch revocation_epoch
  generation not_before expires audience signatures`), with one signature entry
  `%{"kid", "alg", "nonce", "signature"}` (`signature` base64url). Pure and explicit: the
  fields are read from the signed message and cross-checked against the envelope, and the
  actuator's key set is not widened. Returns `{:error, :malformed_certificate}` or
  `{:error, :envelope_message_mismatch}` on any inconsistency.
  """
  @spec to_actuator_certificate(map()) ::
          {:ok, map()}
          | {:error, atom() | {:malformed_certificate_exception, module(), String.t()}}
  def to_actuator_certificate(%{"envelope" => env, "message" => msg})
      when is_map(env) and is_binary(msg) do
    with {:ok, envelope} <- Envelope.decode(Jcs.encode(env)) |> tag(:malformed_certificate),
         {:ok, bytes} <- Envelope.b64(msg) |> tag(:malformed_certificate),
         {:ok, m} <- SignedMessage.parse(bytes) |> tag(:malformed_certificate),
         true <-
           (SignedMessage.digest(bytes) == envelope.signed_bytes_digest and
              m["kid"] == envelope.kid and m["alg"] == envelope.alg and
              m["nonce"] == envelope.nonce) or {:error, :envelope_message_mismatch} do
      {:ok,
       %{
         "v" => m["v"],
         "effect_digest" => m["effect_digest"],
         "principal" => m["principal"],
         "policy_epoch" => m["policy_epoch"],
         "revocation_epoch" => m["revocation_epoch"],
         "generation" => m["generation"],
         "not_before" => m["not_before"],
         "expires" => m["expires"],
         "audience" => m["audience"],
         "signatures" => [
           %{
             "kid" => envelope.kid,
             "alg" => envelope.alg,
             "nonce" => envelope.nonce,
             "signature" => Base.url_encode64(envelope.signature, padding: false)
           }
         ]
       }}
    end
  rescue
    _e in [ArgumentError, UnicodeConversionError] ->
      {:error, :malformed_certificate}

    e ->
      {:error, {:malformed_certificate_exception, e.__struct__, Exception.message(e)}}
  end

  def to_actuator_certificate(_), do: {:error, :malformed_certificate}

  @doc """
  Combines certificates that independent authorities issued for the SAME effect into one
  actuator certificate whose `signatures` list carries every authority's signature (the
  collection path an actuator quorum greater than one needs: each authority signs the same
  certificate fields with its own key and nonce).

  Each input is an issued `%{"envelope", "message"}` and is converted with
  `to_actuator_certificate/1`. Nothing is re-signed or defaulted. Refused:
  `{:error, :certificate_fields_differ}` unless every certificate-level field (all but
  `signatures`) is identical, `{:error, :duplicate_signer}` if one key signed more than once,
  and the conversion errors of `to_actuator_certificate/1`. Whether the signatures are valid
  and from distinct custodians is for the actuator to decide, not this function.
  """
  @spec combine_actuator_certificates([map()]) :: {:ok, map()} | {:error, atom()}
  def combine_actuator_certificates([_ | _] = issued) do
    with {:ok, converted} <- convert_all(issued),
         [first | rest] = converted,
         true <-
           Enum.all?(rest, &(Map.delete(&1, "signatures") == Map.delete(first, "signatures"))) or
             {:error, :certificate_fields_differ},
         sigs = Enum.flat_map(converted, & &1["signatures"]),
         true <-
           length(Enum.uniq_by(sigs, & &1["kid"])) == length(sigs) or {:error, :duplicate_signer} do
      {:ok, Map.put(first, "signatures", sigs)}
    end
  end

  def combine_actuator_certificates(_), do: {:error, :malformed_certificate}

  defp convert_all(issued) do
    Enum.reduce_while(issued, {:ok, []}, fn cert, {:ok, acc} ->
      case to_actuator_certificate(cert) do
        {:ok, ac} -> {:cont, {:ok, acc ++ [ac]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  @impl true
  def init(%Config{} = config) do
    case Journal.open(config.journal_path, config.anchor_path) do
      {:ok, journal} -> {:ok, %{config: config, journal: journal}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:issue, request, now}, _from, %{config: c, journal: j} = st) do
    now = now || now(c)

    # The registry/revocation view is resolved HERE, inside the serialized step (the GenServer
    # mailbox is the store's dequeue), and re-checked immediately before the journal append.
    c = %{c | approver_registry: resolve_registry(c.approver_registry)}

    case do_issue(request, now, c, j) do
      {:ok, cert, j2} -> {:reply, {:ok, cert}, %{st | journal: j2}}
      # the journal file may be ahead of our state: fail closed, restart re-validates the chain
      {:refused, :journal_failed, _} = r -> {:stop, :journal_failed, r, st}
      {:refused, _, _} = r -> {:reply, r, st}
    end
  end

  defp resolve_registry(f) when is_function(f, 0), do: f.()
  defp resolve_registry(view), do: view

  defp now(%Config{clock: f}) when is_function(f, 0), do: f.()
  defp now(_), do: System.os_time(:second)

  @impl true
  def terminate(_, %{journal: j}), do: Journal.close(j)

  defp do_issue(request, now, c, j) do
    with {:ok, req} <- parse_request(request, c),
         :ok <- digest_ok(req),
         {:ok, effect} <- parse_effect(req.effect),
         {:ok, k} <- required(c.policy, effect),
         :ok <- not_issued(j, req),
         {:ok, counted} <- gather_approvals(req, effect, k, now, c, j) do
      mint(req, effect, k, counted, now, c, j)
    else
      {:error, code} -> {:refused, code, []}
      {:error, code, detail} -> {:refused, code, detail}
    end
  end

  # ---- request ----------------------------------------------------------

  # The certificate audience is the server-side registered actuator identity. A request MAY
  # echo an audience, but only that exact registered one; anything else is refused (B1).
  defp parse_request(
         %{"effect" => eff, "effect_digest" => dig, "generation" => gen} = r,
         %{actuator_audience: aud, policy: policy}
       )
       when is_binary(eff) and is_binary(dig) and is_integer(gen) and gen >= 0 do
    approvals = Map.get(r, "approvals", [])

    with :ok <- audience_ok(Map.get(r, "audience"), aud),
         {:ok, window} <- parse_window(Map.get(r, "window")),
         {:ok, bytes} <- Envelope.b64(eff) |> tag(:malformed_request),
         true <- byte_size(bytes) <= @max_effect_bytes or {:error, :malformed_request},
         true <-
           (is_list(approvals) and length(approvals) <= policy.max_approvals) or
             {:error, :malformed_request} do
      {:ok,
       %{
         effect: bytes,
         digest: dig,
         audience: aud,
         generation: gen,
         approvals: approvals,
         window: window
       }}
    end
  end

  defp parse_request(_, _), do: {:error, :malformed_request}

  defp parse_window(nil), do: {:ok, nil}

  defp parse_window(%{"not_before" => nb, "expires" => e} = w)
       when is_integer(nb) and is_integer(e) and nb >= 0 and map_size(w) == 2,
       do: {:ok, %{not_before: nb, expires: e}}

  defp parse_window(_), do: {:error, :malformed_request}

  defp audience_ok(_, aud) when not is_binary(aud) or aud == "",
    do: {:error, :audience_unconfigured}

  defp audience_ok(nil, _), do: :ok
  defp audience_ok(aud, aud), do: :ok
  defp audience_ok(_, _), do: {:error, :audience_not_registered}

  defp tag({:ok, _} = ok, _), do: ok
  defp tag(_, code), do: {:error, code}

  defp digest_ok(%{effect: bytes, digest: presented}) do
    if SignedMessage.digest(bytes) == presented, do: :ok, else: {:error, :digest_mismatch}
  end

  # The digest is recomputed from the presented bytes; class/amount/principal are read from
  # those bytes, never from side fields of the request.
  defp parse_effect(bytes) do
    with {:ok, term} <-
           Sa2aCrypto.StrictJson.decode(bytes, canonical: false) |> tag(:malformed_effect),
         {:ok, map} <- SignedMessage.normalize(term) |> tag(:malformed_effect),
         true <- Jcs.encode(map) == bytes or {:error, :non_canonical_effect},
         {:ok, _class, _amount} <- class_and_amount(map),
         true <-
           (is_binary(map["principal"]) and map["principal"] != "") or {:error, :malformed_effect} do
      {:ok, map}
    else
      {:error, code} -> {:error, code}
    end
  rescue
    _ -> {:error, :malformed_effect}
  end

  # Tier from the policy class ONLY; the effect's amount is validated for shape but never
  # consulted for the tier (B3).
  defp required(policy, effect) do
    with {:ok, cls, _amount_ignored} <- class_and_amount(effect) do
      Policy.required(policy, cls)
    else
      {:error, code} -> {:error, code}
    end
  end

  # Two effect shapes carry their policy class in the signed bytes themselves:
  #   * authority shape: top-level `effect_class` + integer `amount` (shape-checked, never used for the tier);
  #   * actuator shape (`Actuator.Effect`: `effect_type`, `consequence_class`, `params`, no
  #     amount): the class is the effect's `consequence_class` and the tier is the policy
  #     class's own tier (see `Policy`); an actuator effect declares no amount.
  #     An unknown class still refuses (`:unknown_effect_class`), so nothing is issued for a
  #     class the operator's policy does not name. This is what lets ONE canonical byte string
  #     be both what the authority certifies and what the actuator executes.
  defp class_and_amount(%{"effect_class" => cls, "amount" => amt})
       when is_binary(cls) and is_integer(amt) and amt >= 0,
       do: {:ok, cls, amt}

  defp class_and_amount(%{"effect_type" => t, "consequence_class" => cls, "params" => p})
       when is_binary(t) and is_binary(cls) and is_map(p),
       do: {:ok, cls, 0}

  defp class_and_amount(_), do: {:error, :malformed_effect}

  defp not_issued(j, %{digest: d, generation: g}) do
    if Journal.issued?(j, d, g), do: {:error, :already_issued}, else: :ok
  end

  # ---- approvals --------------------------------------------------------

  defp gather_approvals(_req, _effect, 0, _now, _c, _j), do: {:ok, []}

  defp gather_approvals(req, effect, k, now, c, j) do
    ctx = %{req: req, effect: effect, now: now, c: c, j: j}
    acc0 = %{counted: %{}, seen: MapSet.new(), detail: []}

    acc = Enum.reduce(req.approvals, acc0, &take(parse_approval(&1), &2, ctx))
    acc = if map_size(acc.counted) < k, do: solicit(acc, k, ctx), else: acc

    if map_size(acc.counted) >= k do
      {:ok, Map.values(acc.counted)}
    else
      {:error, :insufficient_approvals, Enum.reverse(acc.detail)}
    end
  end

  defp parse_approval(%{"envelope" => env, "message" => msg})
       when is_map(env) and is_binary(msg) do
    with {:ok, json} <- jcs(env),
         {:ok, e} <- Envelope.decode(json) |> tag(:malformed_approval),
         {:ok, bytes} <- Envelope.b64(msg) |> tag(:malformed_approval) do
      {:ok, %{envelope: e, message: bytes}}
    end
  rescue
    _ -> {:error, :malformed_approval}
  end

  defp parse_approval(_), do: {:error, :malformed_approval}

  defp jcs(env) do
    {:ok, Jcs.encode(env)}
  rescue
    _ -> {:error, :malformed_approval}
  end

  defp take({:error, code}, acc, _ctx), do: %{acc | detail: [code | acc.detail]}

  defp take({:ok, a}, acc, ctx) do
    case check(a, acc.seen, ctx) do
      {:ok, standing, msg} ->
        key = {a.envelope.kid, a.envelope.nonce}
        seen = MapSet.put(acc.seen, key)

        if Map.has_key?(acc.counted, standing.custodian_id) do
          %{acc | seen: seen, detail: [:duplicate_custodian | acc.detail]}
        else
          rec = %{
            custodian: standing.custodian_id,
            kid: standing.kid,
            epoch: standing.epoch,
            nonce: a.envelope.nonce,
            expires: msg["expires"]
          }

          %{acc | seen: seen, counted: Map.put(acc.counted, standing.custodian_id, rec)}
        end

      {:error, code} ->
        %{acc | detail: [code | acc.detail]}
    end
  end

  defp solicit(acc, _k, %{c: %{channel: nil}}), do: acc

  defp solicit(acc, k, %{c: %{channel: {mod, state}} = c, req: req, effect: effect} = ctx) do
    request = %{
      effect: req.effect,
      effect_digest: req.digest,
      principal: effect["principal"],
      policy_epoch: c.policy.epoch,
      generation: req.generation,
      audience: c.authority_audience
    }

    c.policy.approvers
    |> Enum.reject(&Map.has_key?(acc.counted, &1))
    |> Enum.reduce_while(acc, fn approver, acc ->
      if map_size(acc.counted) >= k do
        {:halt, acc}
      else
        case mod.solicit(state, approver, request) do
          {:ok, %{envelope: env, message: bytes}} ->
            {:cont, take({:ok, %{envelope: env, message: bytes}}, acc, ctx)}

          {:error, code} ->
            {:cont,
             %{acc | detail: [Map.get(@channel_error_codes, code, :channel_error) | acc.detail]}}
        end
      end
    end)
  end

  defp check(%{envelope: env, message: bytes}, seen, %{
         req: req,
         effect: effect,
         now: now,
         c: c,
         j: j
       }) do
    policy = c.policy

    with {:ok, standing} <- standing(env, bytes, now, c),
         {:ok, msg} <- SignedMessage.parse(bytes) |> tag(:approval_malformed_message),
         :ok <- eq(msg["effect_digest"], req.digest, :approval_effect_mismatch),
         :ok <- epoch(msg["policy_epoch"], policy.epoch),
         :ok <- eq(msg["principal"], effect["principal"], :approval_principal_mismatch),
         :ok <- eq(msg["generation"], req.generation, :approval_generation_mismatch),
         :ok <- eq(msg["revocation_epoch"], standing.epoch, :approval_revocation_epoch_mismatch),
         :ok <- ttl(msg, policy),
         :ok <- tier(standing, policy),
         :ok <- registered(standing, policy),
         :ok <- replay(env, seen, j) do
      {:ok, standing, msg}
    end
  end

  defp standing(env, bytes, now, c) do
    verify = fn at ->
      Sa2aCrypto.verify_envelope(env, bytes, c.approver_registry,
        now: at,
        audience: c.authority_audience,
        required_profile: :classical
      )
    end

    # clock skew: an approval signed up to `skew` seconds in our future is accepted
    result =
      case verify.(now) do
        {:invalid, :not_yet_valid} -> verify.(now + c.policy.skew)
        other -> other
      end

    case result do
      {:valid, s} -> {:ok, s}
      {:invalid, code} -> {:error, Map.get(@approval_standing_errors, code, :approval_invalid)}
    end
  end

  defp eq(a, a, _), do: :ok
  defp eq(_, _, code), do: {:error, code}

  defp epoch(e, e), do: :ok
  defp epoch(e, cur) when is_integer(e) and e < cur, do: {:error, :stale_policy_epoch}
  defp epoch(_, _), do: {:error, :policy_epoch_mismatch}

  defp ttl(%{"expires" => e, "not_before" => nb}, policy)
       when is_integer(e) and is_integer(nb) do
    if e - nb <= policy.human_ttl, do: :ok, else: {:error, :approval_ttl_exceeded}
  end

  defp ttl(_, _), do: {:error, :approval_malformed_message}

  defp tier(%{tier: t}, policy) do
    if Policy.tier_rank(t) >= Policy.tier_rank(policy.min_approver_tier),
      do: :ok,
      else: {:error, :approver_tier_too_low}
  end

  defp registered(%{custodian_id: id}, policy) do
    if id in policy.approvers, do: :ok, else: {:error, :approver_not_registered}
  end

  defp replay(env, seen, j) do
    key = {env.kid, env.nonce}

    if MapSet.member?(seen, key) or Journal.approval_seen?(j, env.kid, env.nonce),
      do: {:error, :approval_replayed},
      else: :ok
  end

  # ---- minting ----------------------------------------------------------

  defp mint(req, effect, k, counted, now, c, j) do
    policy = c.policy
    ttl = if k == 0, do: policy.automated_ttl, else: policy.human_ttl
    natural = Enum.reduce(counted, now + ttl, fn %{expires: e}, acc -> min(e, acc) end)

    case window(req.window, now, natural, policy) do
      {:ok, nb, expires} -> sign_cert(req, effect, counted, nb, expires, c, j)
      :error -> {:refused, :window_invalid, []}
    end
  end

  # A requested window may only narrow the natural one (see the moduledoc).
  defp window(nil, now, natural, _), do: {:ok, now, natural}

  defp window(%{not_before: nb, expires: e}, now, natural, policy) do
    if abs(nb - now) <= policy.skew and e > nb and e <= natural,
      do: {:ok, nb, e},
      else: :error
  end

  defp sign_cert(req, effect, counted, not_before, expires, c, j) do
    policy = c.policy
    key = c.service_key
    nonce = fresh_nonce(j)

    fields = %{
      "v" => 1,
      "alg" => key.alg,
      "kid" => key.kid,
      "effect_digest" => req.digest,
      "principal" => effect["principal"],
      "policy_epoch" => policy.epoch,
      "revocation_epoch" => key.revocation_epoch,
      "generation" => req.generation,
      "nonce" => nonce,
      "not_before" => not_before,
      "expires" => expires,
      "audience" => c.actuator_audience
    }

    entry = %{
      "cert_kid" => key.kid,
      "nonce" => nonce,
      "effect_digest" => req.digest,
      "generation" => req.generation,
      "audience" => c.actuator_audience,
      "expires" => expires,
      "approvals" => Enum.map(counted, &[&1.kid, &1.nonce])
    }

    # reserve durably (fsync) BEFORE signing: a crash after this point burns the nonce
    with {:ok, bytes} <- SignedMessage.build(fields) |> tag(:sign_failed),
         :ok <- still_standing(counted, c),
         {:ok, j2} <- Journal.append(j, entry) |> tag(:journal_failed),
         {:ok, sig} <-
           Sa2aCrypto.Native.sign(key.alg, bytes, key.private_key) |> tag(:sign_failed) do
      env = %Envelope{
        v: 1,
        alg: key.alg,
        kid: key.kid,
        profile: :classical,
        signed_bytes_digest: SignedMessage.digest(bytes),
        signature: sig,
        nonce: nonce,
        not_before: not_before,
        expires: expires,
        audience: c.actuator_audience
      }

      {:ok, json} = Envelope.encode(env)

      {:ok,
       %{
         "envelope" => Jason.decode!(json),
         "message" => Base.url_encode64(bytes, padding: false)
       }, j2}
    else
      {:error, code} -> {:refused, code, []}
    end
  end

  # T4: last check under the same serialized step, immediately before the journal append.
  # Every counted approver must STILL be active at the epoch it was verified at.
  defp still_standing(counted, c) do
    view = resolve_registry(c.approver_registry)
    live = Enum.all?(counted, &live?(view, &1))
    if live, do: :ok, else: {:error, :approver_revoked_during_issuance}
  end

  defp live?(view, %{kid: kid, epoch: epoch}) do
    case Sa2aCrypto.Registry.lookup(view, kid) do
      {:ok, %{state: :active, revocation_epoch: ^epoch}} -> true
      _ -> false
    end
  end

  defp fresh_nonce(j) do
    n = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    if Journal.nonce_seen?(j, n), do: fresh_nonce(j), else: n
  end
end
