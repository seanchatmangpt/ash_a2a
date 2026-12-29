# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.Broker.Ekv do
  @moduledoc """
  Durable, single-node-or-cluster reference implementation of
  `AshA2A.Authority.Broker`, backed by the same real, on-disk `EKV` instance
  (`:ekv`, hex `~> 0.4`) already integrated for
  `AshA2A.ReceiptStore.Ekv` (`lib/ash_a2a/receipt_store/ekv.ex`) -- not a new
  Postgres/Ecto dependency. This library is deliberately a "pure library"
  with no owned production database (see `swarm/Dockerfile`'s own comments
  and `test/support/repo.ex`, which is explicitly test-only); introducing
  Postgres/Ecto ownership here would be architecturally wrong. Reusing the
  already-integrated `:ekv` dependency, and its exact `EKV.get/EKV.put`
  `if_vsn:` CAS idiom from `AshA2A.ReceiptStore.Ekv`, is the real, consistent
  choice.

  Where `AshA2A.Authority.Broker.InMemory` keeps issued/revoked token ids in
  one `GenServer`'s process state -- gone the moment that process or its BEAM
  node dies -- this module keeps per-`token_id` revocation state in a real
  `EKV` entry on disk, keyed by `Identity.external(authority.token_id)`. That
  state survives both a process restart (a fresh `EKV.get`/`EKV.put` against
  the same `data_dir` sees the same entry) and a real node restart, which is
  the concrete advantage over `InMemory` this module exists to provide.

  Like `AshA2A.ReceiptStore.Ekv`, this module does not start or supervise
  `EKV` itself -- a real, already-running `EKV` instance under the configured
  `:name` must already exist (started via a supervision tree, or
  `start_supervised!/1` in tests) before `issue/3`, `revoke/2`, or `verify/2`
  are called. Every call accepts a `:name` option (default `__MODULE__`),
  matching the same named-process convention `InMemory` and
  `AshA2A.ReceiptStore.Ekv` both already use, so more than one independently
  configured `Ekv` broker can run against distinct `EKV` instances without
  colliding on revocation state.

  NOT Sybil-resistant. NOT distributed identity issuance. Exactly like
  `InMemory`, this module has no notion of a principal being who they claim
  to be beyond whatever the caller already decided before invoking `issue/3`,
  and it has no way to detect one real actor presenting as many distinct
  principals -- Sybil-resistant identity issuance across untrusted,
  decentralized participants is a genuinely unsolved, published-
  impossible-in-general problem (Douceur, "The Sybil Attack," IPTPS 2002).
  "Durable" here means exactly one thing: previously recorded issue/revoke
  state for a `token_id` survives a process or node restart. It does not mean
  this broker is a trustworthy identity source, and it must never be read
  that way -- the identity/principal question is entirely out of scope,
  exactly as `InMemory`'s own moduledoc says of itself.

  `issue/3`, `revoke/2`, and `verify/2` reuse `AshA2A.Authority.new/3` and
  `AshA2A.Authority.expired?/1` exactly as `InMemory` does -- this module
  reimplements neither authority construction nor expiry logic, only durable
  storage of issue/revoke state.
  """

  @behaviour AshA2A.Authority.Broker

  alias AshA2A.{Authority, Identity}
  alias AshA2A.Authority.Broker.IssuedBinding

  # Revocation's terminal state (`status: :revoked`) is the same regardless
  # of which racing attempt wins the CAS -- unlike
  # `AshA2A.ReceiptStore.Ekv.claim/2`, which has a definite alternative
  # terminal state (`:command_conflict`) for a losing racer to land on
  # instead. A revoke racer that loses a CAS round simply re-reads the
  # current entry and retries the exact same write it already intended,
  # bounded here so a pathological, unceasing write storm on one `token_id`
  # fails closed with a typed refusal instead of looping forever.
  @max_cas_attempts 10

  @impl AshA2A.Authority.Broker
  @spec issue(Identity.t(), String.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, AshA2A.Authority.Broker.refusal()}
  def issue(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    authority =
      Authority.new(subject, capability_id, Keyword.put_new(opts, :source, :authority_broker))

    if valid_expires_at?(authority.expires_at) do
      do_issue(subject, capability_id, authority, opts)
    else
      {:error, %{reason: :invalid_expires_at}}
    end
  rescue
    # A stopped EKV instance raises (reader connections live in
    # `:persistent_term`) rather than exiting.
    _exception -> {:error, %{reason: :broker_unavailable}}
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  defp valid_expires_at?(nil), do: true
  defp valid_expires_at?(%DateTime{}), do: true
  defp valid_expires_at?(_other), do: false

  defp do_issue(subject, capability_id, authority, opts) do
    name = ekv_name(opts)
    key = Identity.external(authority.token_id)
    # `expires_at` is stored, not discarded: without it the durable record
    # cannot represent a time-bounded grant at all, so `granted?/3` below
    # could never enforce one and an hour-expired grant still authorized a
    # real `:external_do` actuation.
    #
    # `subject` is stored too, added for `list_grants/2`: the key itself is
    # `Authority.grant_token_id/2`, a one-way SHA-512 hash of
    # `{subject.value, capability_id}` -- it cannot be reversed back into a
    # subject to answer "every grant this principal holds" by inspecting
    # keys alone. A durable entry written before this field existed simply
    # has no `:subject` key and is invisible to `list_grants/2` (though
    # `granted?/3`/`verify/2`, which key directly on `token_id`, are
    # unaffected) -- the same forward-compatible-only trade-off
    # `grant_expires_at/3`'s own `Map.get(entry, :expires_at)` already makes
    # for entries written before that field existed.
    entry = %{
      status: :issued,
      capability_id: capability_id,
      expires_at: authority.expires_at,
      subject: Identity.external(subject),
      # Issuance record `verify/2` authenticates a presented authority against.
      issued_at: authority.issued_at,
      issued_expires_at: authority.expires_at
    }

    # Insert-if-absent CAS (`if_vsn: nil`), the same idiom
    # `AshA2A.ReceiptStore.Ekv.attempt_fresh_claim/3` uses for a fresh
    # command id: only one `if_vsn: nil` put wins for a given key. A losing
    # `issue/3` here means the caller-supplied (or, vanishingly unlikely for
    # the default `Ash.UUIDv7.generate()` token_id, freshly generated)
    # `token_id` was already durably recorded by a prior real `issue/3` --
    # the same `:token_id_taken` refusal shape `InMemory` returns for its own
    # in-process equivalent.
    case EKV.put(name, key, entry, if_vsn: nil) do
      {:ok, _vsn} ->
        {:ok, authority}

      {:error, reason} when reason in [:conflict, :unconfirmed] ->
        reissue(name, key, entry, authority, 0)

      # Any other storage answer is an unanswerable issue: typed refusal.
      _other ->
        {:error, %{reason: :broker_unavailable}}
    end
  end

  # The token id is already recorded. It is taken while that grant STANDS,
  # and for good once it is bound to another principal or capability. A grant
  # that was revoked (or ran out) may be issued again to the same principal
  # for the same capability: the new entry keeps the instant of the
  # revocation as `:not_before`, the new authority is stamped strictly after
  # it, and `verify/2` keeps refusing every authority issued at or before it,
  # so the revoked credential itself is never resurrected.
  defp reissue(_name, _key, _entry, authority, attempt) when attempt >= @max_cas_attempts,
    do: {:error, %{reason: :token_id_taken, token_id: authority.token_id}}

  defp reissue(name, key, entry, authority, attempt) do
    taken = {:error, %{reason: :token_id_taken, token_id: authority.token_id}}

    case EKV.lookup(name, key) do
      nil ->
        put_reissue(name, key, entry, [if_vsn: nil], authority, attempt)

      {stored, vsn} ->
        if reissuable?(stored, entry) do
          floor = max_datetime(Map.get(stored, :revoked_at), Map.get(stored, :not_before))
          authority = after_revocation(authority, floor)

          entry =
            entry
            |> Map.put(:not_before, floor)
            |> Map.put(:issued_at, authority.issued_at)

          put_reissue(name, key, entry, [if_vsn: vsn], authority, attempt)
        else
          taken
        end
    end
  end

  defp put_reissue(name, key, entry, put_opts, authority, attempt) do
    case EKV.put(name, key, entry, put_opts) do
      {:ok, _vsn} ->
        {:ok, authority}

      {:error, reason} when reason in [:conflict, :unconfirmed] ->
        reissue(name, key, entry, authority, attempt + 1)

      _other ->
        {:error, %{reason: :broker_unavailable}}
    end
  end

  defp reissuable?(%{status: :issued, expires_at: expires_at} = stored, entry),
    do: past?(expires_at) and same_binding?(stored, entry)

  defp reissuable?(%{status: :revoked} = stored, entry), do: same_binding?(stored, entry)
  defp reissuable?(_stored, _entry), do: false

  # An entry revoked without ever having been issued here names no principal,
  # so both `:subject` and `:capability_id` must be present binaries on `stored`
  # (never defaulted to the caller's own `entry`).
  defp same_binding?(stored, entry) when is_map(stored) do
    is_binary(stored[:subject]) and is_binary(stored[:capability_id]) and
      stored[:capability_id] == entry.capability_id and
      stored[:subject] == entry.subject
  end

  defp same_binding?(_stored, _entry), do: false

  defp after_revocation(authority, %DateTime{} = floor) do
    if DateTime.compare(authority.issued_at, floor) == :gt,
      do: authority,
      else: %{authority | issued_at: DateTime.add(floor, 1, :microsecond)}
  end

  defp after_revocation(authority, _no_floor), do: authority

  # An authority issued at or before the last revocation of its token id is
  # the revoked credential (or a copy of it), whatever was issued since.
  defp superseded_entry?(%{not_before: %DateTime{} = floor}, authority),
    do: DateTime.compare(authority.issued_at, floor) != :gt

  defp superseded_entry?(_entry, _authority), do: false

  @impl AshA2A.Authority.Broker
  @spec revoke(Authority.t(), keyword()) :: :ok | {:error, AshA2A.Authority.Broker.refusal()}
  def revoke(%Authority{} = authority, opts \\ []) do
    name = ekv_name(opts)
    key = Identity.external(authority.token_id)
    mark_revoked(name, key, authority, 0)
  rescue
    _exception -> {:error, %{reason: :broker_unavailable}}
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  @impl AshA2A.Authority.Broker
  @spec verify(Authority.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, AshA2A.Authority.Broker.refusal()}
  def verify(%Authority{} = authority, opts \\ []) do
    # Reuses `AshA2A.Authority.expired?/1` -- never reimplemented here,
    # exactly as `AshA2A.Authority.Broker`'s own `@callback` doc requires.
    if Authority.expired?(authority) do
      {:error, %{reason: :expired, token_id: authority.token_id}}
    else
      # Single consistent EKV.get/3 read eliminates the 3-read TOCTOU across
      # revocation, superseded `:not_before`, and `:issued` binding checks.
      entry = EKV.get(ekv_name(opts), Identity.external(authority.token_id), consistent: true)
      authenticate(entry, authority)
    end
  rescue
    # Fail closed: an unreadable store never verifies an authority.
    _exception -> {:error, %{reason: :broker_unavailable, token_id: authority.token_id}}
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable, token_id: authority.token_id}}
  end

  # Expiry never deletes a durable entry: an expired `:issued` entry keeps
  # `:issued_at`/`:issued_expires_at` as its tombstone, `granted?/3` reads it as
  # `:expired`, and `authenticate/2` below still refuses a rewritten
  # `expires_at` against it.
  #
  # Authenticates the presented authority against the single-read durable record.
  # Explicit `:revoked` match ensures a revoked entry can never fall through to
  # `{:ok, authority}`.
  #
  # RFC-SA2A-001 S54 (confused deputy), as `InMemory.verify/2` enforces it:
  # a token id is the grant of ONE `(subject, capability)` pair, so an
  # authority presented with the same token id but another subject or
  # capability is not that grant. Absent or partial records without full
  # binding and issuance fields fail closed (`:token_not_issued`).
  defp authenticate(%{status: :revoked}, authority) do
    {:error, %{reason: :revoked, token_id: authority.token_id}}
  end

  defp authenticate(
         %{
           status: :issued,
           subject: subject,
           capability_id: capability_id,
           expires_at: current,
           issued_at: %DateTime{} = issued_at,
           issued_expires_at: issued_expires_at
         } = entry,
         authority
       )
       when is_binary(subject) and is_binary(capability_id) do
    if superseded_entry?(entry, authority) do
      {:error, %{reason: :revoked, token_id: authority.token_id}}
    else
      record = %{
        subject: subject,
        capability_id: capability_id,
        issued_at: issued_at,
        expires_at: issued_expires_at
      }

      case IssuedBinding.check(record, authority, current) do
        :ok ->
          if past?(current),
            do: {:error, %{reason: :expired, token_id: authority.token_id}},
            else: {:ok, authority}

        {:error, reason} ->
          {:error, %{reason: reason, token_id: authority.token_id}}
      end
    end
  end

  # Absent (`nil`) or partial durable record without complete issuance binding:
  # still enforce `:not_before` supersession, otherwise refuse fail-closed.
  defp authenticate(entry, authority) do
    if superseded_entry?(entry, authority) do
      {:error, %{reason: :revoked, token_id: authority.token_id}}
    else
      {:error, %{reason: :token_not_issued, token_id: authority.token_id}}
    end
  end

  @impl AshA2A.Authority.Broker
  @spec granted?(Identity.t(), String.t(), keyword()) :: boolean()
  def granted?(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    key = Identity.external(Identity.runtime(Authority.grant_token_id(subject, capability_id)))
    subject_external = Identity.external(subject)

    # A pure read of the exact durable entry `issue/3` writes
    # (`%{status: :issued, capability_id: capability_id}`) and `revoke/2`
    # rewrites (`status: :revoked`). `capability_id` and `subject` are
    # re-checked against the stored entry as well as being folded into the
    # key, so a grant durably recorded for a different subject or capability
    # can never satisfy this one even if the key derivation were ever weakened.
    # Expiry is enforced HERE, not only in `verify/2`: `granted?/3` is the
    # only callback the real dispatch path asks, so an expiry honoured
    # elsewhere is an expiry never enforced on a real request.
    #
    # Entries missing :expires_at fail closed (:absent -> false).
    status =
      case EKV.get(ekv_name(opts), key, consistent: true) do
        %{
          status: :issued,
          subject: ^subject_external,
          capability_id: ^capability_id,
          expires_at: expires_at
        } ->
          if past?(expires_at), do: :expired, else: :standing

        %{status: :revoked} ->
          :revoked

        _other ->
          :absent
      end

    AshA2A.Authority.Broker.emit_lookup(__MODULE__, subject, capability_id, status) == :standing
  rescue
    # A stopped EKV instance RAISES (its reader connections live in
    # `:persistent_term`, erased on shutdown -> `ArgumentError`) rather than
    # exiting. Uncaught, that crashed the calling `AshA2A.Protocol.Agent` process on the
    # dispatch path instead of refusing (RFC-SA2A-002 §67/§130, court
    # SA2A-AUTH-GRANT-008).
    _exception ->
      AshA2A.Authority.Broker.emit_lookup(__MODULE__, subject, capability_id, :unavailable)
      false
  catch
    # An EKV instance that is not running, or any other storage failure, is
    # an unanswerable grant question -- refuse, never admit.
    :exit, _reason ->
      AshA2A.Authority.Broker.emit_lookup(__MODULE__, subject, capability_id, :unavailable)
      false
  end

  @impl AshA2A.Authority.Broker
  @spec grant_expires_at(Identity.t(), String.t(), keyword()) ::
          {:ok, DateTime.t() | nil} | :error
  def grant_expires_at(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    key = Identity.external(Identity.runtime(Authority.grant_token_id(subject, capability_id)))
    subject_external = Identity.external(subject)

    case EKV.get(ekv_name(opts), key, consistent: true) do
      %{
        status: :issued,
        subject: ^subject_external,
        capability_id: ^capability_id,
        expires_at: expires_at
      } ->
        if past?(expires_at), do: :error, else: {:ok, expires_at}

      _other ->
        :error
    end
  rescue
    _exception -> :error
  catch
    :exit, _reason -> :error
  end

  @impl AshA2A.Authority.Broker
  @spec list_grants(Identity.t(), keyword()) ::
          {:ok, [AshA2A.Authority.Broker.grant_entry()]} | :error
  def list_grants(%Identity{kind: :principal} = subject, opts \\ []) do
    subject_external = Identity.external(subject)
    name = ekv_name(opts)

    # A real full scan of every durably-stored entry this broker itself
    # wrote, not a targeted lookup: the key is a one-way hash the subject
    # cannot be recovered from (see the comment on `issue/3`'s `entry`), so
    # there is no key-prefix DERIVED FROM THE SUBJECT that would let this
    # scan just the entries for one subject.
    #
    # `EKV.scan/2` genuinely cannot take an empty-string prefix -- verified
    # directly against this dependency, not assumed: `EKV.Store.
    # next_binary_prefix("")` pattern-matches `<<head::binary-size(-1),
    # last_byte>> = ""` to compute the scan's exclusive upper bound, which
    # raises a real `MatchError` for every caller, library-wide, not a
    # defect specific to this broker. The real, always-true invariant this
    # broker relies on instead: `AshA2A.Authority.new/3` wraps every
    # `token_id` via `Identity.runtime/1` (`Keyword.get(opts, :token_id,
    # Ash.UUIDv7.generate())` is the only source of the wrapped value, and
    # it is always wrapped), so `Identity.external/1` on any authority this
    # broker's own `issue/3` produced a key for is ALWAYS `"runtime:" <>
    # something` -- verified empirically against this real EKV instance
    # (fixed-random UUIDv7 token ids from a bare `issue/3` call and
    # deterministic SHA-512-hex token ids from `Authority.grant_token_id/2`
    # both landed under the literal `"runtime:"` prefix). Scanning that
    # fixed, non-empty prefix is therefore a real full scan of this
    # broker's own key space, not a heuristic guess at one.
    #
    # Filters to `status: :issued` entries whose stored `:subject` matches
    # AND have not expired -- the same fail-closed "standing" reading
    # `granted?/3` uses, so a revoked or expired entry (or one written
    # before `:subject` was recorded) is never reported.
    grants =
      name
      |> EKV.scan("runtime:")
      |> Enum.filter(fn {_key, entry, _vsn} ->
        match?(
          %{status: :issued, subject: ^subject_external, capability_id: _, expires_at: _},
          entry
        ) and
          not past?(entry.expires_at)
      end)
      |> Enum.map(fn {_key, entry, _vsn} ->
        %{capability_id: entry.capability_id, expires_at: entry.expires_at}
      end)

    {:ok, grants}
  rescue
    # Same rationale as `granted?/3`: a stopped EKV instance raises
    # (`ArgumentError`) rather than exiting.
    _exception -> :error
  catch
    :exit, _reason -> :error
  end

  @impl AshA2A.Authority.Broker
  @spec renew(Identity.t(), String.t(), DateTime.t() | nil, keyword()) ::
          :ok | {:error, AshA2A.Authority.Broker.refusal()}
  def renew(%Identity{kind: :principal} = subject, capability_id, new_expires_at, opts \\ [])
      when is_binary(capability_id) do
    key = Identity.external(Identity.runtime(Authority.grant_token_id(subject, capability_id)))
    subject_external = Identity.external(subject)

    mark_renewed(
      ekv_name(opts),
      key,
      subject_external,
      capability_id,
      new_expires_at,
      Keyword.take(opts, [:ceiling_ms]),
      0
    )
  rescue
    # Same "stopped EKV instance raises" hazard `granted?/3` above already
    # guards -- an unanswerable renewal is a refusal, never a silent no-op.
    _exception -> {:error, %{reason: :broker_unavailable}}
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  @doc """
  Consumes a lease's single-use nonce with an insert-if-absent CAS
  (`if_vsn: nil`) on the key `"lease_nonce:<lease_id>:<nonce>"`. `:ok` the
  first time; a second consume is `{:error, %{reason: :lease_replayed}}`.
  A lease without a nonce is `:lease_nonce_missing`; an unanswerable store is
  `:broker_unavailable` (fail closed).
  """
  @spec consume(AshA2A.Authority.Lease.t(), keyword()) :: :ok | {:error, map()}
  def consume(lease, opts \\ []) do
    with {:ok, key} <- AshA2A.Authority.Lease.consumption_key(lease) do
      case EKV.put(ekv_name(opts), key, %{consumed_at: DateTime.utc_now()}, if_vsn: nil) do
        {:ok, _vsn} -> :ok
        {:error, :conflict} -> {:error, %{reason: :lease_replayed, lease_id: lease.lease_id}}
        _other -> {:error, %{reason: :broker_unavailable}}
      end
    end
  rescue
    _exception -> {:error, %{reason: :broker_unavailable}}
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  @doc "True when the lease's nonce has been consumed (fails closed to true)."
  @spec consumed?(AshA2A.Authority.Lease.t(), keyword()) :: boolean()
  def consumed?(lease, opts \\ []) do
    case AshA2A.Authority.Lease.consumption_key(lease) do
      {:ok, key} -> EKV.get(ekv_name(opts), key, consistent: true) != nil
      {:error, _} -> true
    end
  rescue
    _exception -> true
  catch
    :exit, _reason -> true
  end

  defp past?(nil), do: false

  defp past?(%DateTime{} = expires_at),
    do: DateTime.compare(DateTime.utc_now(), expires_at) != :lt

  # An `expires_at` this module cannot interpret is an unanswerable grant
  # question -- refuse, never admit.
  defp past?(_other), do: true

  defp mark_revoked(_name, _key, %Authority{token_id: token_id}, attempt)
       when attempt >= @max_cas_attempts do
    {:error, %{reason: :revoke_conflict, token_id: token_id}}
  end

  defp mark_revoked(name, key, %Authority{} = authority, attempt) do
    case EKV.lookup(name, key) do
      nil ->
        # No prior durable entry for this token_id (an authority revoked
        # without ever having been `issue/3`-d through this same broker, for
        # example one minted via `Authority.new/3` directly, or issued by a
        # different broker instance) -- still recorded durably and fail
        # closed, matching `InMemory.revoke/2`'s own unconditional
        # `MapSet.put/2` regardless of prior `issued` membership.
        revoked = %{status: :revoked, revoked_at: clamped_revoked_at(authority, nil)}
        put_revoked(name, key, revoked, [if_vsn: nil], authority, attempt)

      {entry, vsn} ->
        revoked =
          entry
          |> Map.put(:status, :revoked)
          |> Map.put(:revoked_at, clamped_revoked_at(authority, entry))

        put_revoked(name, key, revoked, [if_vsn: vsn], authority, attempt)
    end
  end

  defp put_revoked(name, key, revoked, put_opts, authority, attempt) do
    case EKV.put(name, key, revoked, put_opts) do
      {:ok, _vsn} ->
        :ok

      {:error, reason} when reason in [:conflict, :unconfirmed] ->
        mark_revoked(name, key, authority, attempt + 1)

      _other ->
        {:error, %{reason: :broker_unavailable}}
    end
  end

  defp clamped_revoked_at(%Authority{} = authority, entry) when is_map(entry) do
    DateTime.utc_now()
    |> max_datetime(authority.issued_at)
    |> max_datetime(entry[:issued_at])
    |> max_datetime(entry[:not_before])
    |> max_datetime(entry[:revoked_at])
  end

  defp clamped_revoked_at(%Authority{} = authority, _entry),
    do: max_datetime(DateTime.utc_now(), authority.issued_at)

  defp max_datetime(%DateTime{} = acc, %DateTime{} = candidate) do
    if DateTime.compare(candidate, acc) == :gt, do: candidate, else: acc
  end

  defp max_datetime(%DateTime{} = acc, _other), do: acc
  defp max_datetime(_other, %DateTime{} = candidate), do: candidate
  defp max_datetime(_a, _b), do: nil

  defp ekv_name(opts), do: Keyword.get(opts, :name, __MODULE__)

  defp mark_renewed(
         _name,
         _key,
         _subject_external,
         _capability_id,
         _new_expires_at,
         _renew_opts,
         attempt
       )
       when attempt >= @max_cas_attempts do
    {:error, %{reason: :renew_conflict}}
  end

  # Reuses the exact CAS-update-with-retry idiom `mark_revoked/4` above
  # already uses for revocation: read the current versioned entry, rewrite
  # only the field this call owns (`expires_at`, not `status`), and retry on
  # a losing `if_vsn` race rather than clobbering a concurrent writer's
  # result. Unlike `mark_revoked/4`, a MISSING or REVOKED entry is not
  # written here at all -- `renew/4`'s own contract is that only a grant
  # STANDING right now may be renewed; an absent or already-revoked grant is
  # `issue/3`'s job to originate, never `renew/4`'s to paper over.
  defp mark_renewed(
         name,
         key,
         subject_external,
         capability_id,
         new_expires_at,
         renew_opts,
         attempt
       ) do
    case EKV.lookup(name, key) do
      {%{
         status: :issued,
         subject: ^subject_external,
         capability_id: ^capability_id,
         expires_at: expires_at
       } = entry, vsn} ->
        with false <- past?(expires_at),
             :ok <-
               AshA2A.Authority.Lease.validate_renewal(
                 new_expires_at,
                 expires_at,
                 renew_opts
               ) do
          case EKV.put(name, key, Map.put(entry, :expires_at, new_expires_at), if_vsn: vsn) do
            {:ok, _vsn} ->
              :ok

            {:error, reason} when reason in [:conflict, :unconfirmed] ->
              mark_renewed(
                name,
                key,
                subject_external,
                capability_id,
                new_expires_at,
                renew_opts,
                attempt + 1
              )

            _other ->
              {:error, %{reason: :broker_unavailable}}
          end
        else
          true -> {:error, %{reason: :grant_not_standing, status: :expired}}
          {:error, _refusal} = refusal -> refusal
        end

      {%{status: :revoked}, _vsn} ->
        {:error, %{reason: :grant_not_standing, status: :revoked}}

      {%{status: :issued}, _vsn} ->
        # Issued, but for a DIFFERENT subject or capability_id than this call
        # names -- same defence-in-depth re-check `granted?/3` already performs,
        # so a renewal can never silently extend the wrong grant even if key
        # derivation were ever weakened.
        {:error, %{reason: :grant_not_standing, status: :absent}}

      nil ->
        {:error, %{reason: :grant_not_standing, status: :absent}}
    end
  end
end
