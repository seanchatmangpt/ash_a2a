# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.Grant do
  @moduledoc """
  The capability-GRANT decision that sits between "this caller's identity was
  verified by the transport" and "this caller holds authority for this
  capability".

  ## The escalation this closes (RFC-SA2A-001 S29)

  `AshA2A.Agent.build_command` builds a real `AshA2A.Command` from an
  inbound `AshA2A.Protocol.Message`, taking `capability_id` straight from the message's
  own `skill` metadata -- a CALLER-SUPPLIED value. Before this module, it
  handed that value directly to
  `AshA2A.Authority.from_verified_identity/2`, which is a pure constructor:
  it mints a full `%AshA2A.Authority{}` for whatever capability id it is
  given, with `source: :transport_verified`. `AshA2A.CommandBus.admit`
  then checked `AshA2A.Authority.admits?/2`, which compares the authority's
  own `capability_id` against the command's -- and therefore passed by
  construction, always.

  Net effect on the real, default dispatch path: **any** transport-
  authenticated caller held authority for **every** skill on the agent card,
  including every `:change` and `:external_do` skill. RFC-SA2A-001 S29
  ("Authentication does NOT imply Authority") was false in production.
  Reproduced before this fix with a real agent call and a real actuation
  counter: an authenticated principal with no grant of any kind actuated
  both an `:external_do` and a `:change` skill (2 real actuations).

  `authorize/3` is the missing decision. It asks the configured
  `AshA2A.Authority.Broker` whether THIS principal holds a standing grant for
  THIS capability, and only then synthesizes the authority struct. With no
  grant it returns `nil`, and `AshA2A.CommandBus.admit`'s existing
  `:authority_required` refusal fails the dispatch closed before any
  actuation. `:observe` skills are untouched: `admit/2` returns `:ok` for
  them regardless of authority, by design.

  ## Policy modes

  Configured as `config :ash_a2a, :authority_policy, mode`:

    * `:broker` (**default**) -- fail-closed and RFC-conformant. Consults
      `AshA2A.Authority.Broker.granted?` on the broker configured as
      `config :ash_a2a, :authority_broker, MyBroker` (or
      `{MyBroker, opts}`). No broker configured means no grant can be
      proven, which means no authority: every consequential capability is
      refused, and a real `Logger.warning` (once per VM) names the missing
      config so the refusals are never silent.

    * `:transport_verified_grants_capability` -- the pre-fix behavior,
      preserved verbatim for compatibility. **This mode violates
      RFC-SA2A-001 S29**: it grants every authenticated caller authority for
      every capability they name. Selecting it emits a real
      `Logger.warning` (once per VM) naming the escalation. It exists so an
      existing deployment can upgrade without an outage while it wires a
      real broker, not as a supported steady state.

  ### Why `:broker` is the default

  Deliberate, and the more disruptive of the two choices. This repository's
  own doctrine is fail-closed (`UNKNOWN` is not `ADMITTED`), the defect is a
  confirmed privilege escalation rather than a hypothetical one, and the
  alternative default is a library that ships a known-false security
  property switched on. A caller who upgrades and does nothing gets loud,
  typed `:authority_required` refusals on consequential skills -- a visible,
  diagnosable failure -- rather than a silent, invisible escalation. The
  migration is one `Application.put_env` (or a config line) away in either
  direction, and both directions are named, documented, and warned about.
  See `CHANGELOG.md` and `docs/how-to/authenticate-agent-requests.md`.

  ## Replay is preserved

  `AshA2A.Command.fingerprint/1` hashes `authority.token_id`. A fresh random
  token id per dispatch would make every retry of an identical command
  fingerprint differently and break `AshA2A.CommandBus` replay detection for
  authenticated callers -- a real, previously reproduced regression
  (`AshA2A.Authority.from_verified_identity/2`'s own comment records it).
  `authorize/3` therefore never mints a fresh token id: it still builds the
  authority through `from_verified_identity/2`, whose token id is
  `AshA2A.Authority.grant_token_id/2` -- deterministic in
  `(subject, capability_id)`. The grant decision changes *whether* an
  authority is produced, never *which* one. Two dispatches of the same real
  command by the same granted principal fingerprint identically and replay,
  exactly as before.
  """

  require Logger

  alias AshA2A.{Authority, Identity}

  @default_policy :broker
  @policies [:broker, :transport_verified_grants_capability]

  @typedoc "The configured capability-grant policy."
  @type policy :: :broker | :transport_verified_grants_capability

  @doc """
  Decides whether `auth_identity` may hold `capability_id`, returning the
  real `AshA2A.Authority` it holds or `nil`.

  `nil` in, `nil` out: an unauthenticated caller was never a candidate for a
  grant, and `AshA2A.CommandBus.admit` already fails `:change`/
  `:external_do` closed on a `nil` authority.

  Options (all defaulting to the application environment, and all present so
  tests and multi-tenant hosts can decide per call rather than globally):

    * `:policy` - overrides `config :ash_a2a, :authority_policy`.
    * `:broker` - overrides `config :ash_a2a, :authority_broker`; a module
      or `{module, opts}`.
  """
  @spec authorize(term(), String.t(), keyword()) :: Authority.t() | nil
  def authorize(auth_identity, capability_id, opts \\ [])

  def authorize(nil, capability_id, opts) do
    emit_decision(nil, nil, capability_id, :unauthenticated, policy(opts), opts)
  end

  def authorize(auth_identity, capability_id, opts) when is_binary(capability_id) do
    if blank_identity?(auth_identity) do
      authorize(nil, capability_id, opts)
    else
      policy = policy(opts)
      {authority, reason} = decide(policy, auth_identity, capability_id, opts)
      emit_decision(auth_identity, authority, capability_id, reason, policy, opts)
    end
  end

  defp blank_identity?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_identity?(_value), do: false

  # RFC-SA2A-002 §64/§67 decision evidence: every grant decision -- granted or
  # refused, and why -- is emitted at this boundary as
  # `[:ash_a2a, :authority, :decision]`, so an independent observer can see
  # that a request reached the authority boundary (§12) rather than inferring
  # it from the absence of a consequence. Observation only: the returned
  # authority is exactly what the decision produced, and building/emitting the
  # evidence never raises into the caller.
  #
  # This is the ONE decision event (RFC-SA2A-002 §12/§18/§64/§67): `:reason`
  # says why for both outcomes; `:code` is the refusal code (`nil` when
  # granted) -- the field the SA2A-BENCH B5 timeline and court read.
  defp emit_decision(auth_identity, authority, capability_id, reason, policy, opts) do
    try do
      :telemetry.execute(
        [:ash_a2a, :authority, :decision],
        %{system_time: System.system_time()},
        %{
          outcome: if(authority, do: :granted, else: :refused),
          reason: reason,
          code: if(authority, do: nil, else: reason),
          policy: policy,
          broker: broker_label(opts),
          authenticated: not is_nil(auth_identity),
          principal_id: auth_identity && Identity.principal(auth_identity).value,
          capability_id: capability_id,
          token_id: authority && authority.token_id.value
        }
      )
    rescue
      ArgumentError -> :ok
      UndefinedFunctionError -> :ok
      FunctionClauseError -> :ok
      ErlangError -> :ok
    end

    authority
  end

  defp broker_label(opts) do
    case resolve_broker(opts) do
      {:ok, module, _broker_opts} -> inspect(module)
      :error -> nil
    end
  end

  defp decide(policy, auth_identity, capability_id, opts) do
    case policy do
      :transport_verified_grants_capability ->
        legacy_decide(auth_identity, capability_id)

      :broker ->
        broker_authorize(auth_identity, capability_id, opts)
    end
  end

  # SEC-07: in strict security mode (`AshA2A.Authority.SecurityPreflight
  # .strict?/0`, on by default in a :prod build) the legacy escalation policy
  # is REFUSED at request time unless explicitly acknowledged, even if the
  # host never called `SecurityPreflight.check!/0` at boot.
  defp legacy_decide(auth_identity, capability_id) do
    if AshA2A.Authority.SecurityPreflight.legacy_policy_allowed?() do
      legacy_grant(auth_identity, capability_id)
    else
      warn_once(
        :legacy_policy_refused,
        "ash_a2a: :authority_policy :transport_verified_grants_capability is REFUSED in " <>
          "strict security mode; every consequential dispatch fails closed. Configure " <>
          ":broker, or acknowledge with `config :ash_a2a, :allow_legacy_authority_policy, " <>
          ":i_accept_privilege_escalation`."
      )

      {nil, :legacy_authority_policy_refused}
    end
  end

  defp legacy_grant(auth_identity, capability_id) do
    warn_once(
      :legacy_policy,
      "ash_a2a: :authority_policy is set to :transport_verified_grants_capability. " <>
        "Every transport-authenticated caller therefore holds authority for EVERY " <>
        "capability on the agent card, including :change and :external_do skills. " <>
        "This violates RFC-SA2A-001 S29 (Authentication does NOT imply Authority) and " <>
        "is a privilege escalation, preserved only for compatibility during migration. " <>
        "Configure `config :ash_a2a, authority_policy: :broker` and an " <>
        ":authority_broker with real grants (see AshA2A.Authority.Grant)."
    )

    {Authority.from_verified_identity(auth_identity, capability_id), :legacy_transport_policy}
  end

  @doc """
  Issues a real, standing capability grant for `subject` through the
  configured broker.

  Keyed on `AshA2A.Authority.grant_token_id/2`, which is exactly the token id
  `authorize/3` will later look for -- so a grant issued here is the grant
  found there. A second `grant/3` for the same `(subject, capability_id)`
  legitimately refuses with the broker's own `:token_id_taken`, because the
  grant already stands; use `granted?/3` to ask rather than re-issuing, and
  `renew/3` to extend or shorten a standing grant's `expires_at` in place
  rather than a `revoke/3` + `grant/3` round trip.

  A grant that `revoke/3` tore down, or that ran out, can be issued again
  with `grant/3`: the grant stands again from that call on. The authority
  that was revoked stays revoked; the broker refuses every authority issued
  at or before the revocation.

      subject = AshA2A.Identity.principal("user-1")
      {:ok, _authority} = AshA2A.Authority.Grant.grant(subject, "create_item")
  """
  @spec grant(Identity.t(), String.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, AshA2A.Authority.Broker.refusal()}
  def grant(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    case resolve_broker(opts) do
      {:ok, module, broker_opts} ->
        # The CALLER's `opts` are merged over the configured broker opts, not
        # discarded: dropping them meant `grant(subject, cap, expires_at: t)`
        # silently produced a PERMANENT grant, so the only in-library
        # grant-issuing API could not express a time bound at all.
        # `:token_id` stays last and non-overridable -- `authorize/3` looks the
        # grant up by exactly `grant_token_id/2`, and a caller-chosen token id
        # would file the grant where nothing ever reads it.
        issue_opts =
          broker_opts
          |> Keyword.merge(Keyword.drop(opts, [:policy, :broker, :broker_opts]))
          |> Keyword.put(:token_id, Authority.grant_token_id(subject, capability_id))

        safe_broker_call(fn -> module.issue(subject, capability_id, issue_opts) end)
        |> emit_lifecycle(:issue, module, subject, capability_id)

      :error ->
        {:error, %{reason: :no_authority_broker_configured, capability_id: capability_id}}
        |> emit_lifecycle(:issue, nil, subject, capability_id)
    end
  end

  @doc """
  Revokes the standing grant of `capability_id` to `subject` through the
  configured broker -- the counterpart of `grant/3`, keyed on the same
  `AshA2A.Authority.grant_token_id/2`, so the grant `authorize/3` looks up is
  exactly the one torn down. Returns the broker's own `revoke/2` result.
  """
  @spec revoke(Identity.t(), String.t(), keyword()) ::
          :ok | {:error, AshA2A.Authority.Broker.refusal()}
  def revoke(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    case resolve_broker(opts) do
      {:ok, module, broker_opts} ->
        authority =
          Authority.new(subject, capability_id,
            token_id: Authority.grant_token_id(subject, capability_id)
          )

        safe_broker_call(fn -> module.revoke(authority, broker_opts) end)
        |> emit_lifecycle(:revoke, module, subject, capability_id)

      :error ->
        {:error, %{reason: :no_authority_broker_configured, capability_id: capability_id}}
        |> emit_lifecycle(:revoke, nil, subject, capability_id)
    end
  end

  # `[:ash_a2a, :authority, :grant, :issue | :revoke]` -- grant lifecycle
  # evidence (RFC-SA2A-002 §67), emitted where the broker's answer is known.
  defp emit_lifecycle(result, action, module, subject, capability_id) do
    {outcome, reason} =
      case {action, result} do
        {:issue, {:ok, _authority}} -> {:issued, nil}
        {:revoke, :ok} -> {:revoked, nil}
        {:renew, :ok} -> {:renewed, nil}
        {_action, {:error, refusal}} -> {:refused, refusal_reason(refusal)}
        # A broker answering outside its contract is a refusal, never a
        # CaseClauseError out of the evidence emitter.
        {_action, _other} -> {:refused, :broker_invalid_return}
      end

    :telemetry.execute(
      [:ash_a2a, :authority, :grant, action],
      %{system_time: System.system_time()},
      %{
        outcome: outcome,
        reason: reason,
        broker: module && inspect(module),
        principal_id: subject.value,
        capability_id: capability_id,
        token_id: Authority.grant_token_id(subject, capability_id)
      }
    )

    result
  end

  @doc """
  Renews the caller's own standing grant of `capability_id` to `subject` IN
  PLACE -- extends (or shortens) its `expires_at` through the configured
  broker's optional `AshA2A.Authority.Broker.renew` callback, without a
  revoke-then-reissue round trip.

  ## The window this closes

  Before this function, the only way to change a standing grant's expiry was
  `revoke/3` followed by a fresh `grant/3` -- two separate broker calls with
  a real gap between them. A long-lived, continuously-operating caller whose
  grant is merely being extended (not actually torn down) could be refused
  by `granted?/3` or `verify/2` during exactly that gap, for no reason but
  routine renewal timing. `renew/3` is one broker call: the grant is standing
  before, during, and after it, or the call refuses outright and the
  original grant is untouched.

  `opts[:expires_at]` is the new `expires_at` (`DateTime.t()`, required).
  Omitting `:expires_at` or passing `nil` refuses with
  `{:error, %{reason: :expires_at_required, capability_id: capability_id}}`;
  passing any other non-`DateTime` value refuses with
  `{:error, %{reason: :invalid_expires_at, capability_id: capability_id}}`.

  Refuses `{:error, %{reason: :renew_unsupported, capability_id: capability_id}}`
  when the configured broker does not implement the optional `renew/4`
  callback -- deliberately never falls back to a silent `revoke/3` +
  `grant/3` pair, since that pair is exactly the non-standing window this
  function exists to close. Otherwise returns the broker's own `renew/4`
  result verbatim (typically `:ok`, or `{:error, %{reason: :grant_not_standing, ...}}`
  for a grant that is absent, revoked, or already expired -- `renew/4` never
  originates a grant that was not already standing; that remains `grant/3`'s
  job alone).

      subject = AshA2A.Identity.principal("user-1")
      {:ok, _authority} = AshA2A.Authority.Grant.grant(subject, "create_item")
      later = DateTime.add(DateTime.utc_now(), 3600, :second)
      :ok = AshA2A.Authority.Grant.renew(subject, "create_item", expires_at: later)
  """
  @spec renew(Identity.t(), String.t(), keyword()) ::
          :ok | {:error, AshA2A.Authority.Broker.refusal()}
  def renew(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    case Keyword.fetch(opts, :expires_at) do
      {:ok, %DateTime{} = new_expires_at} ->
        renew_with_broker(subject, capability_id, new_expires_at, opts)

      {:ok, value} when not is_nil(value) ->
        {:error, %{reason: :invalid_expires_at, capability_id: capability_id}}
        |> emit_lifecycle(:renew, nil, subject, capability_id)

      _missing_or_nil ->
        {:error, %{reason: :expires_at_required, capability_id: capability_id}}
        |> emit_lifecycle(:renew, nil, subject, capability_id)
    end
  end

  defp renew_with_broker(subject, capability_id, new_expires_at, opts) do
    case resolve_broker(opts) do
      {:ok, module, broker_opts} ->
        if Code.ensure_loaded?(module) and function_exported?(module, :renew, 4) do
          safe_broker_call(fn ->
            module.renew(subject, capability_id, new_expires_at, broker_opts)
          end)
          |> emit_lifecycle(:renew, module, subject, capability_id)
        else
          {:error, %{reason: :renew_unsupported, capability_id: capability_id}}
          |> emit_lifecycle(:renew, module, subject, capability_id)
        end

      :error ->
        {:error, %{reason: :no_authority_broker_configured, capability_id: capability_id}}
        |> emit_lifecycle(:renew, nil, subject, capability_id)
    end
  end

  @doc """
  Whether the configured broker holds a standing grant of `capability_id` to
  `subject`. Fails closed (`false`) when no broker is configured.
  """
  @spec granted?(Identity.t(), String.t(), keyword()) :: boolean()
  def granted?(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    case resolve_broker(opts) do
      {:ok, module, broker_opts} ->
        safe_granted?(module, subject, capability_id, broker_opts) == true

      :error ->
        false
    end
  end

  @doc """
  Lists every standing grant the configured broker holds for `subject` --
  the enumeration surface `granted?/3` cannot provide (see
  `AshA2A.Authority.Broker.list_grants`), needed for admin tooling, audit
  review, and proactive expiry sweeps rather than only a per-capability
  `granted?/3` probe.

  Returns `:error` when no broker is configured, or when the configured
  broker does not implement the OPTIONAL `list_grants/2` callback -- the
  same `Code.ensure_loaded?/1` + `function_exported?/3` idiom
  `grant_expires_at/3` below already uses, so a third-party broker that
  predates this callback degrades to a named `:error` instead of crashing.
  """
  @spec list_grants(Identity.t(), keyword()) ::
          {:ok, [AshA2A.Authority.Broker.grant_entry()]} | :error
  def list_grants(%Identity{kind: :principal} = subject, opts \\ []) do
    case resolve_broker(opts) do
      {:ok, module, broker_opts} ->
        if Code.ensure_loaded?(module) and function_exported?(module, :list_grants, 2) do
          case safe_broker_call(fn -> module.list_grants(subject, broker_opts) end) do
            {:ok, grants} when is_list(grants) -> {:ok, grants}
            _ -> :error
          end
        else
          :error
        end

      :error ->
        :error
    end
  end

  @doc """
  Projects a verified `AshA2A.Authority` (or `nil`) into a map suitable for
  passing into Ash action `context` (for example, `context: %{ash_a2a_authority: ...}`),
  so Ash resource policies can inspect A2A grant evidence without coupling to
  internal struct fields.
  """
  @spec to_ash_context(Authority.t() | nil) :: map()
  def to_ash_context(nil) do
    %{granted?: false, principal_id: nil, capability_id: nil, token_id: nil, expires_at: nil}
  end

  def to_ash_context(%Authority{} = authority) do
    %{
      granted?: authority.source != :model and not Authority.expired?(authority),
      principal_id: authority.subject && authority.subject.value,
      capability_id: authority.capability_id,
      token_id: authority.token_id && authority.token_id.value,
      expires_at: authority.expires_at
    }
  end

  @doc """
  The currently configured policy. Falls back to `#{inspect(@default_policy)}`
  and refuses an unrecognized value by falling back to it too (with a real
  warning) rather than admitting under a policy nobody defined.
  """
  @spec policy(keyword()) :: policy()
  def policy(opts \\ []) do
    configured = fetch_opt_or_env(opts, :policy, :authority_policy, @default_policy)

    if configured in @policies do
      configured
    else
      warn_once(
        {:unknown_policy, configured},
        "ash_a2a: unknown :authority_policy #{inspect(configured)}; expected one of " <>
          "#{inspect(@policies)}. Falling back to the fail-closed default " <>
          "#{inspect(@default_policy)}."
      )

      @default_policy
    end
  end

  # `grant_expires_at/3` is an OPTIONAL broker callback outside strict mode.
  # In strict security mode (`AshA2A.Authority.SecurityPreflight.strict?/0`),
  # a broker that does not export it is refused fail-closed (`:error`) rather
  # than assumed unbounded. Outside strict mode it is read as "standing grant,
  # no time bound" (`{:ok, nil}`) so legacy/test brokers keep working. When
  # exported, `:error` or a raised/thrown/exited failure fails closed rather
  # than defaulting `expires_at` to `nil` (permanent).
  defp grant_expires_at(module, subject, capability_id, broker_opts) do
    cond do
      not Code.ensure_loaded?(module) ->
        {:unavailable, :broker_not_loaded}

      not function_exported?(module, :grant_expires_at, 3) ->
        if AshA2A.Authority.SecurityPreflight.strict?() do
          warn_once(
            {:missing_grant_expires_at, module},
            "ash_a2a: broker #{inspect(module)} does not export grant_expires_at/3; " <>
              "refusing in strict security mode instead of assuming an unbounded grant."
          )

          :error
        else
          {:ok, nil}
        end

      true ->
        safe_grant_expires_at(module, subject, capability_id, broker_opts)
    end
  end

  defp safe_grant_expires_at(module, subject, capability_id, broker_opts) do
    case module.grant_expires_at(subject, capability_id, broker_opts) do
      {:ok, nil} -> {:ok, nil}
      {:ok, %DateTime{} = expires_at} -> {:ok, expires_at}
      {:ok, _invalid} -> :error
      :error -> :error
      _other -> :error
    end
  rescue
    exception -> {:unavailable, exception}
  catch
    kind, reason -> {:unavailable, {kind, reason}}
  end

  defp broker_authorize(auth_identity, capability_id, opts) do
    subject = Identity.principal(auth_identity)

    case resolve_broker(opts) do
      {:ok, module, broker_opts} ->
        case safe_granted?(module, subject, capability_id, broker_opts) do
          :unavailable ->
            {nil, :authority_broker_unavailable}

          true ->
            case grant_expires_at(module, subject, capability_id, broker_opts) do
              {:ok, expires_at} ->
                # Deliberately the same constructor, and therefore the same
                # deterministic `grant_token_id/2` token id, as before this fix --
                # `AshA2A.Command.fingerprint/1` stability, and with it CommandBus
                # replay detection for authenticated callers, depends on it.
                #
                # The grant's real `expires_at` is carried onto the synthesized
                # authority. Without it the minted authority was always
                # `expires_at: nil`, which made `Authority.admits?/2`'s own
                # `not expired?(authority)` check structurally unreachable on the
                # dispatch path -- a time bound that could never fail. Expiry is
                # ENFORCED by `granted?/3` above; carrying it here is defence in
                # depth, and it keeps the token id untouched so replay is unaffected.
                authority =
                  Authority.from_verified_identity(
                    auth_identity,
                    capability_id,
                    expires_at
                  )

                if not Authority.expired?(authority) do
                  {%{authority | admitted_by: {module, broker_opts}}, :grant_standing}
                else
                  {nil, :no_standing_grant}
                end

              :error ->
                {nil, :no_standing_grant}

              {:unavailable, _reason} ->
                {nil, :authority_broker_unavailable}
            end

          _not_granted ->
            {nil, :no_standing_grant}
        end

      :error ->
        warn_once(
          :no_broker,
          "ash_a2a: :authority_policy is :broker (the fail-closed default) but no " <>
            ":authority_broker is configured, so no capability grant can be proven and " <>
            "every :change/:external_do dispatch will be refused with :authority_required. " <>
            "Configure `config :ash_a2a, authority_broker: AshA2A.Authority.Broker.InMemory` " <>
            "(or your own AshA2A.Authority.Broker implementation) and issue grants with " <>
            "AshA2A.Authority.Grant.grant/3."
        )

        {nil, :no_authority_broker_configured}
    end
  end

  # Fail closed: a broker that raises/exits/throws on the dispatch path is an
  # unanswerable grant question -- refused, never a crash of the caller and
  # never an admission. Only a literal `true` admits.
  defp safe_granted?(module, subject, capability_id, broker_opts) do
    module.granted?(subject, capability_id, broker_opts) == true
  rescue
    _ -> :unavailable
  catch
    _kind, _reason -> :unavailable
  end

  # Lifecycle broker calls (issue/revoke/renew): an unavailable broker is a
  # typed refusal, not an exit into the caller.
  defp safe_broker_call(fun) do
    fun.()
  rescue
    _ -> {:error, %{reason: :authority_broker_unavailable}}
  catch
    _kind, _reason -> {:error, %{reason: :authority_broker_unavailable}}
  end

  defp refusal_reason(refusal) when is_map(refusal), do: Map.get(refusal, :reason)

  defp refusal_reason(refusal) when is_list(refusal) do
    if Keyword.keyword?(refusal), do: Keyword.get(refusal, :reason), else: nil
  end

  defp refusal_reason(_other), do: nil

  defp resolve_broker(opts) do
    case fetch_opt_or_env(opts, :broker, :authority_broker) do
      nil ->
        :error

      {module, broker_opts}
      when is_atom(module) and not is_nil(module) and not is_boolean(module) and
             is_list(broker_opts) ->
        {:ok, module, broker_opts}

      module when is_atom(module) and not is_boolean(module) ->
        {:ok, module, []}

      _other ->
        :error
    end
  end

  defp fetch_opt_or_env(opts, opt_key, env_key, default \\ nil) do
    case Keyword.fetch(opts, opt_key) do
      {:ok, value} -> value
      :error -> Application.get_env(:ash_a2a, env_key, default)
    end
  end

  # A real, visible, once-per-VM warning. `:persistent_term` rather than a
  # process dictionary or an Agent: the dispatch path runs in whichever
  # `AshA2A.Protocol.Agent` process handled the message, so per-process state would warn
  # once per agent process instead of once per node, and a supervised
  # counter process would be one more thing to start before the library
  # could safely log.
  defp warn_once(key, message) do
    term_key = {__MODULE__, :warned, key}

    if :persistent_term.get(term_key, false) do
      :ok
    else
      :persistent_term.put(term_key, true)
      Logger.warning(message)
      :ok
    end
  end
end
