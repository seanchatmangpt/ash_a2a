# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ReceiptStore.Memory do
  @moduledoc """
  In-memory reference receipt store for local/runtime composition.

  Also implements the optional RFC-SA2A-001 S55 actuation-claim callbacks
  (`claim_actuation/3`, `commit_actuation/3`, `release_actuation/2`). The
  actuation index lives in the same `GenServer` state under `{:actuation, id}`
  keys, so it inherits the same free serialization the command claim already
  gets from the process mailbox -- two concurrent claimants on one effect are
  ordered by the mailbox, not by a racy read-then-write.

  A claimed-but-not-yet-committed command is `:in_flight` unless
  `AshA2A.ReceiptStore.ClaimLease` judges it abandoned (its configured lease
  has elapsed AND no `AshA2A.ReceiptOutbox` anchor exists for it), in which
  case it is reclaimed as a fresh claim -- see that module for why this can
  never reclaim a claim that reached receipt preparation.

  An in-flight actuation (effect) claim is reclaimed the same way: see
  `AshA2A.ReceiptStore.ActuationClaimLease` for why deferring to the
  claimant's own primary command claim's `ClaimLease.abandoned?/2` verdict is
  a sound liveness guarantee one layer down from the primary claim.

  ## Fencing (finding R4)

  `commit/2` accepts a receipt only when its `execution_id` equals the
  execution id of the claim currently recorded for that command id. A stale
  executor whose claim was reclaimed gets `{:error, :stale_execution}` and
  can never overwrite the new executor's receipt. `confirm_claim/3` lets
  `AshA2A.CommandBus` re-check ownership after preparing its receipt anchor
  and before DO.

  ## Bounded state and call timeouts (findings R12, PERF-09)

  This store is volatile by construction: a restart of this process or node
  drops every claim, so it is refused as a production store by
  `AshA2A.ReceiptStore.boot_check/1`. For long-running non-production hosts:

    * `:receipt_ttl_ms` (opt or `config :ash_a2a, :receipt_ttl_ms`; default
      `nil` = keep forever) -- a periodic sweep deletes entries whose receipt
      is committed and older than the TTL. In-flight entries (`receipt: nil`)
      are never swept, and a committed primary claim still referenced by an
      in-flight actuation entry is kept.
    * `:max_entries` (opt or `config :ash_a2a,
      :receipt_store_memory_max_entries`; default `nil` = unbounded) --
      when exceeded, the oldest committed entries are evicted first; in-flight
      entries are never evicted, so the bound is soft under an all-in-flight
      load.
    * `:call_timeout` (per-call opt or `config :ash_a2a,
      :receipt_store_call_timeout_ms`; default 5_000) -- bounds every
      `GenServer.call/3`; a timeout exits and `AshA2A.CommandBus` maps it to
      `:receipt_store_unavailable`.

  Evicting a committed receipt forgets its idempotency key: a resubmission of
  the same command id after the TTL executes again. Size the TTL above every
  client's retry horizon.
  """
  use GenServer

  @behaviour AshA2A.ReceiptStore

  alias AshA2A.{Actuation, Command, Identity, Receipt}
  alias AshA2A.ReceiptStore.{ActuationClaimLease, ClaimLease}

  @default_call_timeout 5_000
  @default_sweep_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) when is_list(opts) do
    ttl_ms = Keyword.get(opts, :receipt_ttl_ms, Application.get_env(:ash_a2a, :receipt_ttl_ms))

    max_entries =
      Keyword.get(
        opts,
        :max_entries,
        Application.get_env(:ash_a2a, :receipt_store_memory_max_entries)
      )

    sweep_interval_ms =
      Keyword.get(
        opts,
        :sweep_interval_ms,
        if(is_integer(ttl_ms), do: min(ttl_ms, @default_sweep_interval_ms))
      )

    state = %{
      entries: %{},
      commit_queue: :queue.new(),
      ttl_ms: ttl_ms,
      max_entries: max_entries,
      sweep_interval_ms: sweep_interval_ms
    }

    {:ok, schedule_sweep(state)}
  end

  # Backwards-compatible: the pre-R12 store was started with a bare map state.
  def init(%{} = _legacy_state), do: init([])

  @impl true
  def claim(%Command{} = command, opts \\ []) do
    claim_opts = Keyword.take(opts, [:claim_lease_ms, :execution_id])

    case call(opts, {:claim, command, claim_opts}) do
      {:check_abandoned, claimed_at, stale_execution_id} ->
        if ClaimLease.abandoned?(claimed_at, command.command_id, claim_opts) do
          call(opts, {:reclaim, command, stale_execution_id, claim_opts})
        else
          {:error, :in_flight}
        end

      other ->
        other
    end
  end

  @impl true
  def commit(%Receipt{} = receipt, opts \\ []) do
    call(opts, {:commit, receipt})
  end

  @impl true
  def fetch(%Identity{kind: :command} = command_id, opts \\ []) do
    call(opts, {:fetch, Identity.external(command_id)})
  end

  @doc """
  Confirms `execution_id` still owns the claim for `command_id` (finding R4).
  `:ok` when it does, `{:error, :stale_execution}` when the claim was
  reclaimed by (or never belonged to) another execution.
  """
  @impl true
  @spec confirm_claim(Identity.t(), Identity.t(), keyword()) :: :ok | {:error, :stale_execution}
  def confirm_claim(
        %Identity{kind: :command} = command_id,
        %Identity{} = execution_id,
        opts \\ []
      ) do
    call(opts, {:confirm_claim, Identity.external(command_id), execution_id})
  end

  @impl true
  def claim_actuation(%Actuation{} = actuation, %Command{} = command, opts \\ []) do
    lease = lease_opts(opts)

    case call(opts, {:claim_actuation, actuation, command.command_id}) do
      {:check_actuation_lease, primary_claim, claimant_command_id} ->
        case ActuationClaimLease.decide(primary_claim, claimant_command_id, lease) do
          :reclaim ->
            call(opts, {:reclaim_actuation, actuation, command.command_id, claimant_command_id})

          {:duplicate, %Receipt{} = receipt} ->
            call(opts, {:heal_actuation, actuation, receipt})

          :in_flight ->
            {:error, :actuation_in_flight}
        end

      other ->
        other
    end
  end

  @impl true
  def commit_actuation(%Actuation{} = actuation, %Receipt{} = receipt, opts \\ []) do
    call(opts, {:commit_actuation, actuation, receipt})
  end

  @impl true
  def release_actuation(%Actuation{} = actuation, opts \\ []) do
    call(opts, {:release_actuation, actuation, Keyword.get(opts, :command_id)})
  end

  # `nil` owner = legacy caller that does not identify itself (kept for
  # callers that predate ownership checks); any identified owner must match.
  defp owner_matches?(nil, _claimant), do: true

  defp owner_matches?(%Identity{} = owner, %Identity{} = claimant),
    do: Identity.external(owner) == Identity.external(claimant)

  defp owner_matches?(_owner, _claimant), do: false

  @doc "Number of entries currently held (primary claims plus actuation entries)."
  @spec size(keyword()) :: non_neg_integer()
  def size(opts \\ []), do: call(opts, :size)

  @doc "Runs one retention sweep synchronously (see moduledoc). Returns the evicted count."
  @spec sweep(keyword()) :: non_neg_integer()
  def sweep(opts \\ []), do: call(opts, :sweep)

  @impl true
  def handle_call({:claim, command, claim_opts}, _from, state) do
    key = Identity.external(command.command_id)

    case Map.get(state.entries, key) do
      nil ->
        {execution_id, entry} = fresh_claim_entry(command, claim_opts)
        {:reply, {:execute, execution_id}, put_entry(state, key, entry)}

      %{fingerprint: fingerprint, receipt: %Receipt{} = receipt}
      when fingerprint == command.fingerprint ->
        {:reply, {:replay, Receipt.replay(receipt)}, state}

      %{fingerprint: fingerprint} = entry when fingerprint == command.fingerprint ->
        # Offload ClaimLease.abandoned?/3 (which may check ReceiptOutbox on
        # disk) to the caller process so this GenServer never blocks on I/O.
        {:reply, {:check_abandoned, Map.get(entry, :claimed_at), Map.get(entry, :execution_id)},
         state}

      _ ->
        {:reply, {:error, :command_conflict}, state}
    end
  end

  def handle_call({:reclaim, command, expected_execution_id, claim_opts}, _from, state) do
    key = Identity.external(command.command_id)

    case Map.get(state.entries, key) do
      nil ->
        {execution_id, entry} = fresh_claim_entry(command, claim_opts)
        {:reply, {:execute, execution_id}, put_entry(state, key, entry)}

      %{fingerprint: fingerprint, receipt: %Receipt{} = receipt}
      when fingerprint == command.fingerprint ->
        {:reply, {:replay, Receipt.replay(receipt)}, state}

      %{fingerprint: fingerprint, receipt: nil, execution_id: ^expected_execution_id}
      when fingerprint == command.fingerprint ->
        {execution_id, fresh} = fresh_claim_entry(command, claim_opts)
        {:reply, {:execute, execution_id}, put_entry(state, key, fresh)}

      %{fingerprint: fingerprint} when fingerprint == command.fingerprint ->
        {:reply, {:error, :in_flight}, state}

      _ ->
        {:reply, {:error, :command_conflict}, state}
    end
  end

  def handle_call({:commit, %Receipt{} = receipt}, _from, state) do
    key = Identity.external(receipt.command_id)

    case Map.get(state.entries, key) do
      %{fingerprint: fingerprint} = entry when fingerprint == receipt.fingerprint ->
        # Execution-id fencing (finding R4): only the execution that holds
        # the claim may commit. A stale executor whose claim was reclaimed
        # must never overwrite the new executor's receipt.
        cond do
          Map.get(entry, :execution_id) != receipt.execution_id ->
            {:reply, {:error, :stale_execution}, state}

          # A committed receipt is never overwritten: byte-equal is an
          # idempotent no-op, anything else is a typed conflict.
          # The one lawful replacement: a finalized/reconciled receipt with the
          # same receipt id supersedes its own pending anchor (RFC-SA2A-002 §70).
          match?(%Receipt{}, entry.receipt) and not supersedes_pending?(receipt, entry.receipt) ->
            if entry.receipt == receipt,
              do: {:reply, :ok, state},
              else: {:reply, {:error, :receipt_conflict}, state}

          true ->
            at = now_ms()
            committed = %{entry | receipt: receipt} |> Map.put(:committed_at, at)

            {:reply, :ok,
             state |> put_committed_entry(key, committed, at) |> enforce_max_entries()}
        end

      _ ->
        {:reply, {:error, :unclaimed_command}, state}
    end
  end

  def handle_call({:fetch, key}, _from, state) do
    case Map.get(state.entries, key) do
      %{receipt: %Receipt{} = receipt} -> {:reply, {:ok, receipt}, state}
      _ -> {:reply, :error, state}
    end
  end

  def handle_call({:confirm_claim, key, execution_id}, _from, state) do
    case Map.get(state.entries, key) do
      %{execution_id: ^execution_id} -> {:reply, :ok, state}
      _ -> {:reply, {:error, :stale_execution}, state}
    end
  end

  def handle_call(
        {:claim_actuation, %Actuation{} = actuation, command_id},
        _from,
        state
      ) do
    key = actuation_key(actuation)
    idempotency = Identity.external(actuation.idempotency_key)

    case Map.get(state.entries, key) do
      nil ->
        entry = %{
          idempotency_key: idempotency,
          command_id: command_id,
          receipt: nil,
          claimed_ms: now_ms()
        }

        {:reply, :proceed, put_entry(state, key, entry)}

      %{idempotency_key: ^idempotency, receipt: %Receipt{} = receipt} ->
        {:reply, {:duplicate, Receipt.replay(receipt)}, state}

      %{idempotency_key: ^idempotency, command_id: claimant_command_id} ->
        # Offload ActuationClaimLease.decide/3 (which may check ReceiptOutbox
        # on disk) to the caller process so this GenServer never blocks on I/O.
        primary_claim = Map.get(state.entries, Identity.external(claimant_command_id))
        {:reply, {:check_actuation_lease, primary_claim, claimant_command_id}, state}

      _ ->
        {:reply, {:error, :actuation_conflict}, state}
    end
  end

  def handle_call(
        {:reclaim_actuation, %Actuation{} = actuation, command_id, expected_claimant_id},
        _from,
        state
      ) do
    key = actuation_key(actuation)
    idempotency = Identity.external(actuation.idempotency_key)

    case Map.get(state.entries, key) do
      nil ->
        entry = %{
          idempotency_key: idempotency,
          command_id: command_id,
          receipt: nil,
          claimed_ms: now_ms()
        }

        {:reply, :proceed, put_entry(state, key, entry)}

      %{idempotency_key: ^idempotency, receipt: %Receipt{} = receipt} ->
        {:reply, {:duplicate, Receipt.replay(receipt)}, state}

      %{idempotency_key: ^idempotency, receipt: nil, command_id: ^expected_claimant_id} = entry ->
        fresh = %{entry | command_id: command_id, receipt: nil} |> Map.put(:claimed_ms, now_ms())
        {:reply, :proceed, put_entry(state, key, fresh)}

      %{idempotency_key: ^idempotency} ->
        {:reply, {:error, :actuation_in_flight}, state}

      _ ->
        {:reply, {:error, :actuation_conflict}, state}
    end
  end

  def handle_call({:heal_actuation, %Actuation{} = actuation, %Receipt{} = receipt}, _from, state) do
    key = actuation_key(actuation)

    next_state =
      case Map.get(state.entries, key) do
        %{receipt: nil} = entry ->
          at = now_ms()
          healed = %{entry | receipt: receipt} |> Map.put(:committed_at, at)
          state |> put_committed_entry(key, healed, at) |> enforce_max_entries()

        _ ->
          state
      end

    {:reply, {:duplicate, Receipt.replay(receipt)}, next_state}
  end

  def handle_call(
        {:commit_actuation, %Actuation{} = actuation, %Receipt{} = receipt},
        _from,
        state
      ) do
    key = actuation_key(actuation)

    case Map.get(state.entries, key) do
      nil ->
        {:reply, {:error, :unclaimed_actuation}, state}

      %{receipt: %Receipt{} = existing} ->
        # Already committed: idempotent when byte-equal, typed conflict otherwise.
        if existing == receipt,
          do: {:reply, :ok, state},
          else: {:reply, {:error, :actuation_already_committed}, state}

      %{command_id: %Identity{} = claimant} = entry ->
        # Fenced by the claimant command id, like `commit/2` is by execution id.
        if Identity.external(claimant) == Identity.external(receipt.command_id) do
          at = now_ms()
          committed = %{entry | receipt: receipt} |> Map.put(:committed_at, at)

          {:reply, :ok, state |> put_committed_entry(key, committed, at) |> enforce_max_entries()}
        else
          {:reply, {:error, :stale_claimant}, state}
        end

      _ ->
        {:reply, {:error, :stale_claimant}, state}
    end
  end

  def handle_call({:release_actuation, %Actuation{} = actuation, owner}, _from, state) do
    key = actuation_key(actuation)

    case Map.get(state.entries, key) do
      # Only an unexecuted claim is releasable. Dropping a claim that already
      # carries a receipt would re-open a completed effect for re-actuation,
      # which is the exact thing S55 exists to prevent.
      %{receipt: nil, command_id: claimant} ->
        if owner_matches?(owner, claimant),
          do: {:reply, :ok, %{state | entries: Map.delete(state.entries, key)}},
          else: {:reply, {:error, :not_claim_owner}, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call(:size, _from, state), do: {:reply, map_size(state.entries), state}

  def handle_call(:sweep, _from, state) do
    {evicted, state} = sweep_expired(state)
    {:reply, evicted, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    {_evicted, state} = sweep_expired(state)
    {:noreply, schedule_sweep(state)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # --- retention (R12 / PERF-09) --------------------------------------------

  defp schedule_sweep(%{ttl_ms: ttl_ms, sweep_interval_ms: interval} = state)
       when is_integer(ttl_ms) and is_integer(interval) and interval > 0 do
    Process.send_after(self(), :sweep, interval)
    state
  end

  defp schedule_sweep(state), do: state

  defp sweep_expired(%{ttl_ms: ttl_ms} = state) when is_integer(ttl_ms) do
    cutoff = now_ms() - ttl_ms
    pinned = pinned_primary_keys(state.entries)

    expired =
      for {key, %{receipt: %Receipt{}, committed_at: at}} <- state.entries,
          is_integer(at) and at <= cutoff,
          not MapSet.member?(pinned, key),
          do: key

    # Abandoned actuation claims (receipt nil) past the TTL are evictable;
    # committed actuation entries are only ever swept via the committed path.
    # An actuation claim whose command's committed primary is still held is
    # the pair `ActuationClaimLease.decide/3` needs to answer `{:duplicate, _}`:
    # neither half is swept.
    abandoned =
      for {{:actuation, _} = key, %{receipt: nil, claimed_ms: at} = entry} <- state.entries,
          is_integer(at) and at <= cutoff,
          not primary_committed?(state.entries, entry),
          do: key

    expired = expired ++ abandoned
    entries = Map.drop(state.entries, expired)

    {length(expired),
     %{state | entries: entries, commit_queue: prune_commit_queue(entries, state.commit_queue)}}
  end

  defp sweep_expired(state), do: {0, state}

  defp enforce_max_entries(%{max_entries: max} = state)
       when is_integer(max) and max > 0 and map_size(state.entries) > max do
    pinned = pinned_primary_keys(state.entries)

    {entries, queue} = evict_oldest(state.entries, state.commit_queue, max, pinned, [])

    %{state | entries: evict_abandoned_actuations(entries, max), commit_queue: queue}
  end

  defp enforce_max_entries(state), do: state

  defp evict_oldest(entries, queue, max, _pinned, skipped) when map_size(entries) <= max do
    {entries, prepend_skipped(skipped, queue)}
  end

  defp evict_oldest(entries, queue, max, pinned, skipped) do
    case :queue.out(queue) do
      {:empty, queue} ->
        {entries, prepend_skipped(skipped, queue)}

      {{:value, {key, at} = item}, rest} ->
        case Map.get(entries, key) do
          %{receipt: %Receipt{}, committed_at: ^at} ->
            if MapSet.member?(pinned, key) do
              evict_oldest(entries, rest, max, pinned, [item | skipped])
            else
              evict_oldest(Map.delete(entries, key), rest, max, pinned, skipped)
            end

          _stale_or_uncommitted ->
            evict_oldest(entries, rest, max, pinned, skipped)
        end
    end
  end

  # Still over the bound after committed eviction: drop the oldest abandoned
  # (receipt nil) actuation claims. Committed actuation entries are never
  # touched here, so no completed effect is reopened.
  defp evict_abandoned_actuations(entries, max) when map_size(entries) <= max, do: entries

  defp evict_abandoned_actuations(entries, max) do
    excess = map_size(entries) - max

    victims =
      for({{:actuation, _} = key, %{receipt: nil, claimed_ms: at}} <- entries, do: {at, key})
      |> Enum.sort()
      |> Enum.take(excess)
      |> Enum.map(&elem(&1, 1))

    Map.drop(entries, victims)
  end

  defp prepend_skipped([], queue), do: queue
  defp prepend_skipped([item | rest], queue), do: prepend_skipped(rest, :queue.in_r(item, queue))

  # A committed primary claim still referenced by an in-flight actuation
  # entry is the evidence `ActuationClaimLease.decide/3` needs to answer
  # `{:duplicate, _}` instead of refusing forever -- never evict it.
  defp pinned_primary_keys(entries) do
    for {{:actuation, _}, %{receipt: nil, command_id: %Identity{} = command_id}} <- entries,
        into: MapSet.new(),
        do: Identity.external(command_id)
  end

  defp primary_committed?(entries, %{command_id: %Identity{} = command_id}) do
    match?(%{receipt: %Receipt{}}, Map.get(entries, Identity.external(command_id)))
  end

  defp primary_committed?(_entries, _entry), do: false

  defp put_entry(state, key, entry), do: %{state | entries: Map.put(state.entries, key, entry)}

  # The eviction queue is only consumed by `enforce_max_entries/1`; without a
  # `:max_entries` bound nothing would ever dequeue it, so it must not grow.
  defp put_committed_entry(%{max_entries: max} = state, key, entry, at)
       when is_integer(max) and max > 0 do
    %{
      state
      | entries: Map.put(state.entries, key, entry),
        commit_queue: :queue.in({key, at}, state.commit_queue)
    }
  end

  defp put_committed_entry(state, key, entry, _at),
    do: %{state | entries: Map.put(state.entries, key, entry)}

  # Drops queue items whose entry was swept/released or re-committed since.
  defp prune_commit_queue(entries, queue) do
    :queue.filter(
      fn {key, at} ->
        match?(%{receipt: %Receipt{}, committed_at: ^at}, Map.get(entries, key))
      end,
      queue
    )
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp supersedes_pending?(%Receipt{receipt_id: id, status: status}, %Receipt{
         receipt_id: id,
         status: :pending
       })
       when status != :pending,
       do: true

  defp supersedes_pending?(_receipt, _stored), do: false

  defp actuation_key(%Actuation{actuation_id: actuation_id}),
    do: {:actuation, Identity.external(actuation_id)}

  defp call(opts, message) do
    timeout =
      Keyword.get(opts, :call_timeout) ||
        Application.get_env(:ash_a2a, :receipt_store_call_timeout_ms, @default_call_timeout)

    GenServer.call(server(opts), message, timeout)
  end

  defp server(opts), do: Keyword.get(opts, :name, __MODULE__)

  defp lease_opts(opts), do: Keyword.take(opts, [:claim_lease_ms])

  # `opts[:execution_id]` lets `AshA2A.ReceiptOutbox` re-create a lost claim
  # under an outboxed receipt's own execution id (so the fenced commit and the
  # receipt's binding both hold); every other caller gets a fresh id.
  defp fresh_claim_entry(%Command{} = command, opts) do
    execution_id =
      case Keyword.get(opts, :execution_id) do
        %Identity{kind: :execution} = given -> given
        _ -> Identity.execution(Ash.UUIDv7.generate())
      end

    entry = %{
      fingerprint: command.fingerprint,
      execution_id: execution_id,
      receipt: nil,
      claimed_at: ClaimLease.now()
    }

    {execution_id, entry}
  end
end
