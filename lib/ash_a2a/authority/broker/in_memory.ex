# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.Broker.InMemory do
  @moduledoc """
  Single-node, in-process reference implementation of
  `AshA2A.Authority.Broker`, backed by a real `GenServer` (real process
  state -- issued token bindings and revoked token ids live in that
  process's own state, not in a hidden global or an ETS table shared across
  callers).

  An issued token id is recorded together with the `(subject, capability_id)`
  pair it was issued for, so `verify/2` can refuse a token whose binding has
  since been rewritten (`reason: :token_binding_mismatch`) -- see the
  confused-deputy note on `rebound?/3` below for what that closes and what
  it deliberately does not.

  NOT Sybil-resistant. NOT distributed. This is a development/test
  fixture, not a production identity system: it has no notion of a
  principal being who they claim to be beyond whatever the caller already
  decided before invoking `issue/3`, and it has no way to detect one real
  actor presenting as many distinct principals. Sybil-resistant identity
  issuance across untrusted, decentralized participants is a genuinely
  unsolved, published-impossible-in-general problem (Douceur, "The Sybil
  Attack," IPTPS 2002) -- this module does not attempt it and would be
  wrong to claim it did. It exists to give `AshA2A.Authority.Broker` a
  real, runnable implementation to test the behaviour's contract against
  and to develop against locally, not to answer that open problem.

  A real production deployment implementing `AshA2A.Authority.Broker`
  against its own identity system (an existing auth service, a hardware
  root of trust, a federated principal store) replaces this module
  entirely; nothing in this codebase requires `InMemory` specifically --
  see `AshA2A.Authority.Broker`'s moduledoc for the behaviour contract.

  Accepts a `:name` option on every call (matching this codebase's
  existing named-process convention, e.g. `AshA2A.Semantic.PackageStore`
  and `AshA2A.ReceiptStore.Memory`) so more than one independently-started
  `InMemory` process can be used in the same test run without colliding on
  the default `__MODULE__` name or sharing revocation state.
  """
  use GenServer

  @behaviour AshA2A.Authority.Broker

  alias AshA2A.{Authority, Identity}
  alias AshA2A.Authority.Broker.IssuedBinding

  @doc false
  def start_link(opts \\ []) do
    # `issued` is a MAP (key -> `%{expires_at:, binding:}`), not a `MapSet`.
    # A set can only record THAT a grant was issued, never UNTIL WHEN or FOR
    # WHOM -- which is exactly how (a) an expired grant was still authorizing
    # a real `:external_do` actuation (`granted?/3` consulted only set
    # membership) and (b) a rebound authority (same token id, rewritten
    # `subject`) verified cleanly. Both pieces of state are needed by
    # different real callers below, so both are stored together per key.
    #
    # `not_before` (key -> the instant of the last revocation) is what lets a
    # revoked grant be issued again without resurrecting the credential that
    # was revoked: see the `{:issue, ...}` clause below.
    GenServer.start_link(
      __MODULE__,
      %{issued: %{}, revoked: MapSet.new(), not_before: %{}},
      name: Keyword.get(opts, :name, __MODULE__)
    )
  end

  @impl GenServer
  def init(state), do: {:ok, state}

  @impl AshA2A.Authority.Broker
  @spec issue(Identity.t(), String.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, AshA2A.Authority.Broker.refusal()}
  def issue(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    GenServer.call(server(opts), {:issue, subject, capability_id, opts})
  catch
    # A broker process that is not running is an unanswerable question:
    # typed refusal, never an exit into the caller.
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  @impl AshA2A.Authority.Broker
  @spec revoke(Authority.t(), keyword()) :: :ok | {:error, AshA2A.Authority.Broker.refusal()}
  def revoke(%Authority{} = authority, opts \\ []) do
    GenServer.call(server(opts), {:revoke, authority})
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  @impl AshA2A.Authority.Broker
  @spec verify(Authority.t(), keyword()) ::
          {:ok, Authority.t()} | {:error, AshA2A.Authority.Broker.refusal()}
  def verify(%Authority{} = authority, opts \\ []) do
    GenServer.call(server(opts), {:verify, authority})
  catch
    :exit, _reason ->
      {:error, %{reason: :broker_unavailable, token_id: authority.token_id}}
  end

  @impl AshA2A.Authority.Broker
  @spec granted?(Identity.t(), String.t(), keyword()) :: boolean()
  def granted?(%Identity{kind: :principal} = subject, capability_id, opts \\ [])
      when is_binary(capability_id) do
    key = Identity.external(Identity.runtime(Authority.grant_token_id(subject, capability_id)))

    # Fails closed on a broker process that is not running (or has died):
    # `GenServer.call/2` exits, and an unanswerable grant question is a
    # refusal, never an admission.
    status = GenServer.call(server(opts), {:grant_status, key})
    AshA2A.Authority.Broker.emit_lookup(__MODULE__, subject, capability_id, status) == :standing
  catch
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
    GenServer.call(server(opts), {:grant_expires_at, key})
  catch
    :exit, _reason -> :error
  end

  @impl AshA2A.Authority.Broker
  @spec list_grants(Identity.t(), keyword()) ::
          {:ok, [AshA2A.Authority.Broker.grant_entry()]} | :error
  def list_grants(%Identity{kind: :principal} = subject, opts \\ []) do
    GenServer.call(server(opts), {:list_grants, Identity.external(subject)})
  catch
    :exit, _reason -> :error
  end

  @impl AshA2A.Authority.Broker
  @spec renew(Identity.t(), String.t(), DateTime.t() | nil, keyword()) ::
          :ok | {:error, AshA2A.Authority.Broker.refusal()}
  def renew(%Identity{kind: :principal} = subject, capability_id, new_expires_at, opts \\ [])
      when is_binary(capability_id) do
    key = Identity.external(Identity.runtime(Authority.grant_token_id(subject, capability_id)))
    GenServer.call(server(opts), {:renew, key, new_expires_at, Keyword.take(opts, [:ceiling_ms])})
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  @doc """
  Consumes a lease's single-use nonce. `:ok` the first time; a second consume
  of the same `lease_id`/`nonce` is `{:error, %{reason: :lease_replayed}}`.
  A lease without a nonce is `:lease_nonce_missing`; a full ledger
  (`:max_consumed`, default 100_000) refuses with `:consumed_ledger_full`.
  """
  @spec consume(AshA2A.Authority.Lease.t(), keyword()) :: :ok | {:error, map()}
  def consume(lease, opts \\ []) do
    case AshA2A.Authority.Lease.consumption_key(lease) do
      {:ok, key} -> GenServer.call(server(opts), {:consume, key, lease.lease_id})
      {:error, _} = error -> error
    end
  catch
    :exit, _reason -> {:error, %{reason: :broker_unavailable}}
  end

  @doc "True when the lease's nonce has already been consumed (fails closed to true)."
  @spec consumed?(AshA2A.Authority.Lease.t(), keyword()) :: boolean()
  def consumed?(lease, opts \\ []) do
    case AshA2A.Authority.Lease.consumption_key(lease) do
      {:ok, key} -> GenServer.call(server(opts), {:consumed?, key})
      {:error, _} -> true
    end
  catch
    :exit, _reason -> true
  end

  @impl GenServer
  def handle_call({:issue, subject, capability_id, opts}, _from, state) do
    authority =
      Authority.new(subject, capability_id, Keyword.put_new(opts, :source, :authority_broker))

    key = Identity.external(authority.token_id)

    # A token id is taken while its grant STANDS, and for good once it has
    # been bound to another principal or capability. A grant that was revoked
    # (or ran out) may be issued again to the same principal for the same
    # capability: the new authority is stamped strictly after the revocation,
    # and `verify/2` keeps refusing every authority issued at or before it,
    # so the revoked credential itself is never resurrected.
    case reissuable(state, key, authority) do
      :taken ->
        {:reply, {:error, %{reason: :token_id_taken, token_id: authority.token_id}}, state}

      :free ->
        pruned = prune(state)

        if Map.has_key?(pruned.issued, key) or map_size(pruned.issued) < max_issued() do
          authority = after_revocation(authority, Map.get(pruned.not_before, key))

          entry = %{
            expires_at: authority.expires_at,
            binding: token_binding(authority),
            record: IssuedBinding.record(authority)
          }

          {:reply, {:ok, authority},
           %{
             pruned
             | issued: Map.put(pruned.issued, key, entry),
               revoked: MapSet.delete(pruned.revoked, key)
           }}
        else
          {:reply,
           {:error,
            %{
              reason: :issued_ledger_full,
              token_id: authority.token_id,
              max_issued: max_issued()
            }}, pruned}
        end
    end
  end

  def handle_call({:revoke, %Authority{} = authority}, _from, state) do
    key = Identity.external(authority.token_id)

    # The revoked set and `not_before` revocation floors are bounded by
    # `:max_revoked` (Application env, default 100_000). A revocation or floor
    # is never silently evicted: past the cap a NEW revocation is refused with a
    # typed `:revoked_set_full`. Re-revoking an already-revoked key with an
    # existing floor always succeeds (idempotent, no growth).
    can_revoke =
      (MapSet.member?(state.revoked, key) or MapSet.size(state.revoked) < max_revoked()) and
        (Map.has_key?(state.not_before, key) or map_size(state.not_before) < max_revoked())

    if can_revoke do
      floor = revocation_floor(state, key, authority)

      {:reply, :ok,
       prune(%{
         state
         | revoked: MapSet.put(state.revoked, key),
           not_before: Map.put(state.not_before, key, floor)
       })}
    else
      {:reply,
       {:error,
        %{reason: :revoked_set_full, token_id: authority.token_id, max_revoked: max_revoked()}},
       state}
    end
  end

  def handle_call({:grant_status, key}, _from, state) do
    # A pure read of the exact `issued`/`revoked` state `handle_call({:issue,
    # ...})` and `handle_call({:revoke, ...})` above already maintain -- this
    # clause records nothing.
    #
    # Expiry is checked HERE, not only in `verify/2`: `granted?/3` is the only
    # callback the real dispatch path asks
    # (`AshA2A.Authority.Grant.authorize/3`), so an expiry honoured only by
    # `verify/2` is an expiry never enforced on a real request. The behaviour's
    # own contract already said this clause answers whether a grant stands
    # "right now" and "must FAIL CLOSED" -- a grant whose `expires_at` has
    # passed does not stand right now.
    {:reply, grant_status(state, key), state}
  end

  def handle_call({:verify, %Authority{} = authority}, _from, state) do
    key = Identity.external(authority.token_id)

    cond do
      Authority.expired?(authority) ->
        {:reply, {:error, %{reason: :expired, token_id: authority.token_id}}, state}

      MapSet.member?(state.revoked, key) or superseded?(state, key, authority) ->
        {:reply, {:error, %{reason: :revoked, token_id: authority.token_id}}, state}

      true ->
        {:reply, authenticate(state, key, authority), state}
    end
  end

  def handle_call({:grant_expires_at, key}, _from, state) do
    reply =
      if standing?(state, key),
        do: {:ok, Map.fetch!(state.issued, key).expires_at},
        else: :error

    {:reply, reply, state}
  end

  def handle_call({:list_grants, subject_external}, _from, state) do
    # A pure read of the exact `issued`/`revoked` state `handle_call({:issue,
    # ...})` and `handle_call({:revoke, ...})` above already maintain -- this
    # clause records nothing, matching the `{:grant_status, ...}` and
    # `{:grant_expires_at, ...}` clauses above it. `entry.binding` already
    # carries `{subject_external, capability_id}` (see `token_binding/1`), so
    # no additional per-entry state is needed to answer "every capability
    # this subject holds a standing grant for".
    grants =
      state.issued
      |> Enum.filter(fn {key, %{binding: {bound_subject, _capability_id}}} ->
        bound_subject == subject_external and standing?(state, key)
      end)
      |> Enum.map(fn {_key, %{binding: {_subject, capability_id}, expires_at: expires_at}} ->
        %{capability_id: capability_id, expires_at: expires_at}
      end)

    {:reply, {:ok, grants}, state}
  end

  def handle_call({:consume, key, lease_id}, _from, state) do
    consumed = Map.get(state, :consumed, %{})

    cond do
      Map.has_key?(consumed, key) ->
        {:reply, {:error, %{reason: :lease_replayed, lease_id: lease_id}}, state}

      map_size(consumed) >= max_consumed() ->
        {:reply, {:error, %{reason: :consumed_ledger_full, lease_id: lease_id}}, state}

      true ->
        {:reply, :ok, Map.put(state, :consumed, Map.put(consumed, key, DateTime.utc_now()))}
    end
  end

  def handle_call({:consumed?, key}, _from, state) do
    {:reply, Map.has_key?(Map.get(state, :consumed, %{}), key), state}
  end

  def handle_call({:renew, key, new_expires_at, renew_opts}, _from, state) do
    # `renew/4`'s own contract: only a grant that is STANDING right now (not
    # absent, not revoked, not already expired) may have its `expires_at`
    # rewritten -- `grant_status/2` is the exact same read `granted?/3`
    # already uses, so "renewable" and "currently granted" never diverge.
    case grant_status(state, key) do
      :standing ->
        entry = Map.fetch!(state.issued, key)

        case AshA2A.Authority.Lease.validate_renewal(new_expires_at, entry.expires_at, renew_opts) do
          :ok ->
            updated = %{entry | expires_at: new_expires_at}
            {:reply, :ok, %{state | issued: Map.put(state.issued, key, updated)}}

          {:error, _refusal} = refusal ->
            {:reply, refusal, state}
        end

      other ->
        {:reply, {:error, %{reason: :grant_not_standing, status: other}}, state}
    end
  end

  @max_entries 100_000

  # Cap on the issued ledger: `config :ash_a2a, AshA2A.Authority.Broker.InMemory,
  # max_issued: n`. Falls back to `@max_entries`.
  defp max_issued do
    :ash_a2a
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:max_issued, @max_entries)
  end

  # Cap on the revoked set: `config :ash_a2a, AshA2A.Authority.Broker.InMemory,
  # max_revoked: n`. Falls back to `@max_entries`.
  defp max_revoked do
    :ash_a2a
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:max_revoked, @max_entries)
  end

  defp max_consumed do
    :ash_a2a
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:max_consumed, @max_entries)
  end

  # Seconds an expired grant's tombstone is retained past expiry:
  # `config :ash_a2a, AshA2A.Authority.Broker.InMemory, tombstone_retention: seconds`.
  # Default 172_800 (48h).
  defp tombstone_retention do
    :ash_a2a
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:tombstone_retention, 172_800)
  end

  # Prunes expired, non-revoked grants older than `tombstone_retention/0`
  # seconds from `issued`. Revoked keys, active tombstones within the
  # retention window, live grants, and `not_before` revocation floors are
  # never evicted; when `issued` is at capacity, new issuance fails closed
  # with `:issued_ledger_full`.
  defp prune(state) do
    # An expired grant is kept as a TOMBSTONE (its `record` + `expires_at`) for
    # `tombstone_retention/0` seconds past expiry, so `IssuedBinding.check/3`
    # still runs on it: a holder who rewrites `expires_at` to the future is
    # refused (`:authority_mismatch`) instead of falling back to `:token_not_issued`.
    # `grant_status/2` reports a tombstone as `:expired`, so it never authorizes
    # anything. Only tombstones older than the retention window are dropped.
    horizon = DateTime.add(DateTime.utc_now(), -tombstone_retention(), :second)

    expired =
      for {key, %{expires_at: %DateTime{} = exp}} <- state.issued,
          not MapSet.member?(state.revoked, key),
          DateTime.compare(exp, horizon) == :lt,
          do: key

    %{state | issued: Map.drop(state.issued, expired)}
  end

  # A grant stands only if it was issued, has not been revoked, AND has not
  # expired. `expires_at: nil` means "no time bound", which is what
  # `Authority.new/3` produces when no `:expires_at` is supplied.
  defp standing?(state, key), do: grant_status(state, key) == :standing

  defp grant_status(state, key) do
    case Map.fetch(state.issued, key) do
      :error -> :absent
      {:ok, entry} -> entry_status(MapSet.member?(state.revoked, key), entry.expires_at)
    end
  end

  defp entry_status(true = _revoked, _expires_at), do: :revoked
  defp entry_status(false, expires_at), do: if(past?(expires_at), do: :expired, else: :standing)

  defp past?(nil), do: false

  defp past?(%DateTime{} = expires_at),
    do: DateTime.compare(DateTime.utc_now(), expires_at) != :lt

  # An `expires_at` this module cannot interpret is an unanswerable grant
  # question, and an unanswerable grant question is a refusal, never an
  # admission -- so an unrecognized term is treated as already past.
  defp past?(_other), do: true

  # RFC-SA2A-001 S54 (confused deputy). A token id alone is not the grant:
  # what was issued is a (subject, capability) pair. If THIS broker issued
  # this token id, the presented authority must still carry the same subject
  # and capability -- otherwise a deputy could take a grant it legitimately
  # holds, rewrite `subject` to the peer that asked it for a favor, and have
  # the broker confirm the result. That was a real hole: before this clause
  # `verify/2` consulted only expiry and revocation, both keyed on
  # `token_id`, so `%{a_authority | subject: peer_b}` verified cleanly.
  #
  # The presented authority is authenticated against the issued record
  # (`IssuedBinding.check/3`): a token id this broker never issued is refused
  # (`:token_not_issued`), and an issued token whose `issued_at` or
  # `expires_at` was rewritten is refused (`:authority_mismatch`).
  defp authenticate(state, key, authority) do
    case Map.fetch(state.issued, key) do
      :error ->
        {:error, %{reason: :token_not_issued, token_id: authority.token_id}}

      {:ok, entry} ->
        case IssuedBinding.check(entry.record, authority, entry.expires_at) do
          :ok ->
            if past?(entry.expires_at),
              do: {:error, %{reason: :expired, token_id: authority.token_id}},
              else: {:ok, authority}

          {:error, :token_binding_mismatch} ->
            {:error,
             %{
               reason: :token_binding_mismatch,
               token_id: authority.token_id,
               issued_binding: entry.binding,
               presented_binding: token_binding(authority)
             }}

          {:error, reason} ->
            {:error, %{reason: reason, token_id: authority.token_id}}
        end
    end
  end

  defp reissuable(state, key, authority) do
    case {grant_status(state, key), Map.fetch(state.issued, key)} do
      {:standing, _entry} ->
        :taken

      {_status, {:ok, entry}} ->
        if entry.binding == token_binding(authority), do: :free, else: :taken

      {_status, :error} ->
        if MapSet.member?(state.revoked, key), do: :taken, else: :free
    end
  end

  # An authority issued at or before the last revocation of its token id is
  # the revoked credential (or a copy of it), whatever was issued since.
  defp superseded?(state, key, authority) do
    case Map.fetch(state.not_before, key) do
      {:ok, floor} -> DateTime.compare(authority.issued_at, floor) != :gt
      :error -> false
    end
  end

  defp after_revocation(authority, nil), do: authority

  defp after_revocation(authority, floor) do
    if DateTime.compare(authority.issued_at, floor) == :gt,
      do: authority,
      else: %{authority | issued_at: DateTime.add(floor, 1, :microsecond)}
  end

  # Clamp the revocation floor to at least any relevant `issued_at` (the
  # revoked authority itself, any active issued record, and any prior floor)
  # so a future `issued_at` or an NTP clock step-back cannot leave
  # `not_before < issued_at` and bypass `superseded?/3`.
  defp revocation_floor(state, key, %Authority{} = authority) do
    DateTime.utc_now()
    |> max_datetime(authority.issued_at)
    |> max_datetime(issued_record_issued_at(state.issued, key))
    |> max_datetime(Map.get(state.not_before, key))
  end

  defp max_datetime(%DateTime{} = acc, %DateTime{} = candidate) do
    if DateTime.compare(candidate, acc) == :gt, do: candidate, else: acc
  end

  defp max_datetime(%DateTime{} = acc, nil), do: acc

  defp issued_record_issued_at(issued, key) do
    case Map.fetch(issued, key) do
      {:ok, %{record: %{issued_at: %DateTime{} = issued_at}}} -> issued_at
      {:ok, _entry} -> nil
      :error -> nil
    end
  end

  defp token_binding(%Authority{} = authority),
    do: {Identity.external(authority.subject), authority.capability_id}

  defp server(opts), do: Keyword.get(opts, :name, __MODULE__)
end
