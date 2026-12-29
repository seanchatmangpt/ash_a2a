# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.EffectClaimStore.File do
  use GenServer
  @behaviour AshA2A.ConsequenceKernel.EffectClaimStore
  require Logger
  alias AshA2A.ConsequenceKernel.Claims.Transition, as: ClaimTransition
  alias AshA2A.ConsequenceKernel.Claims.EffectClaim

  @doc "Starts the store. Requires `:path`; other options go to `GenServer.start_link/3`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    path = Keyword.fetch!(opts, :path)
    GenServer.start_link(__MODULE__, path, Keyword.drop(opts, [:path]))
  end

  @impl GenServer
  @spec init(Path.t()) :: {:ok, map()}
  def init(path) do
    base =
      case load(path) do
        {:ok, loaded} -> loaded |> hydrate() |> Map.put(:corrupt, false)
        {:error, :claims_corrupt} -> empty() |> hydrate() |> Map.put(:corrupt, true)
      end

    sweep_orphan_tmp(path)
    {:ok, base |> Map.put(:path, path) |> Map.put(:locks, %{})}
  end

  @default_lease_ms 30_000
  @max_receipts 10_000
  @max_claims 100_000

  # Remove `<path>.<digits>` temp files left by a crash between write and rename
  # (or a rename whose fsync_dir was durable-uncertain). Best effort.
  defp sweep_orphan_tmp(path) do
    prefix = Path.basename(path) <> "."
    dir = Path.dirname(path)

    case File.ls(dir) do
      {:ok, names} ->
        for name <- names,
            String.starts_with?(name, prefix),
            suffix = binary_part(name, byte_size(prefix), byte_size(name) - byte_size(prefix)),
            suffix != "" and String.match?(suffix, ~r/\A[0-9]+\z/) do
          _ = File.rm(Path.join(dir, name))
        end

        :ok

      _ ->
        :ok
    end
  end

  # On disk receipts are chronological (unchanged format). In memory they are
  # newest-first so append is O(1); `:counts` tracks per-claim length for the cap.
  defp hydrate(%{receipts: receipts} = m) do
    m
    |> Map.put(:counts, Map.new(receipts, fn {id, l} -> {id, length(l)} end))
    |> Map.put(:receipts, Map.new(receipts, fn {id, l} -> {id, Enum.reverse(l)} end))
  end

  @doc false
  @spec __sa2a_refusal_codes__() :: %{atom() => atom()}
  def __sa2a_refusal_codes__ do
    %{
      lock_held: :refused_receipt,
      lock_not_holder: :refused_authority,
      lock_not_found: :refused_receipt,
      claims_full: :refused_receipt,
      invalid_request: :refused_receipt,
      effect_claim_state_mismatch: :refused_receipt
    }
  end

  @doc """
  Acquire the holder-aware lock for `ref`. The holder is the calling pid.

  Returns `:ok` (also when the caller already holds it, which renews the
  lease), `{:error, :lock_held}` when another live holder with an unexpired
  lease owns it. A holder whose process is dead or whose lease expired is
  stale and the lock is reclaimed by the new caller.
  """
  @spec acquire_lock(GenServer.server(), term(), pos_integer()) :: :ok | {:error, :lock_held}
  def acquire_lock(s, ref, lease_ms \\ @default_lease_ms)
      when is_integer(lease_ms) and lease_ms > 0,
      do: GenServer.call(s, {:acquire_lock, ref, lease_ms})

  @doc """
  Release `ref`. Only the holder pid may release; a foreign caller gets
  `{:error, :lock_not_holder}`, an unheld ref `{:error, :lock_not_found}`.
  """
  @spec release_lock(GenServer.server(), term()) ::
          :ok | {:error, :lock_not_holder | :lock_not_found}
  def release_lock(s, ref), do: GenServer.call(s, {:release_lock, ref})

  @doc """
  Extend the lease of `ref` by `lease_ms` from now. Holder only; same typed
  errors as `release_lock/2`. An expired lease cannot be renewed by its former
  holder once reclaimed; if still unreclaimed it is renewed.
  """
  @spec renew_lock(GenServer.server(), term(), pos_integer()) ::
          :ok | {:error, :lock_not_holder | :lock_not_found}
  def renew_lock(s, ref, lease_ms \\ @default_lease_ms)
      when is_integer(lease_ms) and lease_ms > 0,
      do: GenServer.call(s, {:renew_lock, ref, lease_ms})

  @doc "Current holder of `ref`: `{:ok, pid}` or `:not_found` (stale holders read as not found)."
  @spec lock_holder(GenServer.server(), term()) :: {:ok, pid()} | :not_found
  def lock_holder(s, ref), do: GenServer.call(s, {:lock_holder, ref})

  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec put(GenServer.server(), struct()) :: :ok | {:error, term()}
  def put(s, c), do: GenServer.call(s, {:put, c})
  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec fetch(GenServer.server(), binary()) :: {:ok, struct()} | :not_found
  def fetch(s, id), do: GenServer.call(s, {:fetch, id})
  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec fetch_effect(GenServer.server(), binary()) :: {:ok, struct()} | :not_found
  def fetch_effect(s, id), do: GenServer.call(s, {:fetch_effect, id})
  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec transition(GenServer.server(), binary(), atom(), atom()) :: :ok | {:error, term()}
  def transition(s, id, f, t), do: GenServer.call(s, {:transition, id, f, t})
  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec append_receipt(GenServer.server(), binary(), map()) :: :ok | {:error, term()}
  def append_receipt(s, id, r), do: GenServer.call(s, {:append_receipt, id, r})
  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec receipts(GenServer.server(), binary()) :: {:ok, [map()]} | :not_found
  def receipts(s, id), do: GenServer.call(s, {:receipts, id})

  @impl GenServer
  def handle_call({:acquire_lock, ref, lease_ms}, {pid, _}, s) do
    s = reap_stale(s, ref)

    case Map.fetch(s.locks, ref) do
      {:ok, %{holder: ^pid} = l} ->
        {:reply, :ok, put_in(s, [:locks, ref], %{l | deadline: deadline(lease_ms)})}

      {:ok, _other} ->
        {:reply, {:error, :lock_held}, s}

      :error ->
        mon = Process.monitor(pid)
        l = %{holder: pid, mon: mon, deadline: deadline(lease_ms)}
        {:reply, :ok, put_in(s, [:locks, ref], l)}
    end
  end

  def handle_call({:release_lock, ref}, {pid, _}, s) do
    s = reap_stale(s, ref)

    case Map.fetch(s.locks, ref) do
      {:ok, %{holder: ^pid, mon: mon}} ->
        Process.demonitor(mon, [:flush])
        {:reply, :ok, update_in(s, [:locks], &Map.delete(&1, ref))}

      {:ok, _other} ->
        {:reply, {:error, :lock_not_holder}, s}

      :error ->
        {:reply, {:error, :lock_not_found}, s}
    end
  end

  def handle_call({:renew_lock, ref, lease_ms}, {pid, _}, s) do
    s = reap_dead(s, ref)

    case Map.fetch(s.locks, ref) do
      {:ok, %{holder: ^pid} = l} ->
        {:reply, :ok, put_in(s, [:locks, ref], %{l | deadline: deadline(lease_ms)})}

      {:ok, _other} ->
        {:reply, {:error, :lock_not_holder}, s}

      :error ->
        {:reply, {:error, :lock_not_found}, s}
    end
  end

  def handle_call({:lock_holder, ref}, _, s) do
    s = reap_stale(s, ref)

    case Map.fetch(s.locks, ref) do
      {:ok, %{holder: pid}} -> {:reply, {:ok, pid}, s}
      :error -> {:reply, :not_found, s}
    end
  end

  # A store whose file failed to load refuses every claim operation and never
  # touches the file: an empty view would be fail-open for idempotency.
  def handle_call({tag, _}, _, %{corrupt: true} = s)
      when tag in [:put, :fetch, :fetch_effect, :receipts],
      do: {:reply, {:error, :claims_corrupt}, s}

  def handle_call({tag, _, _}, _, %{corrupt: true} = s) when tag in [:append_receipt],
    do: {:reply, {:error, :claims_corrupt}, s}

  def handle_call({:transition, _, _, _}, _, %{corrupt: true} = s),
    do: {:reply, {:error, :claims_corrupt}, s}

  def handle_call({:put, %EffectClaim{} = c}, _, s) do
    cond do
      Map.has_key?(s.claims, c.claim_id) ->
        {:reply, {:error, :effect_claim_duplicate}, s}

      Map.has_key?(s.effects, c.effect_id) ->
        {:reply, {:error, :effect_already_claimed}, s}

      map_size(s.claims) >= @max_claims ->
        {:reply, {:error, :claims_full}, s}

      true ->
        n =
          s
          |> put_in([:claims, c.claim_id], c)
          |> put_in([:effects, c.effect_id], c.claim_id)
          |> put_in([:receipts, c.claim_id], [])
          |> put_in([:counts, c.claim_id], 0)

        commit(s, n)
    end
  end

  def handle_call({:fetch, id}, _, s),
    do:
      {:reply,
       case Map.fetch(s.claims, id) do
         {:ok, c} -> {:ok, c}
         :error -> :not_found
       end, s}

  def handle_call({:fetch_effect, id}, _, s) do
    r =
      case Map.fetch(s.effects, id) do
        {:ok, cid} ->
          case Map.fetch(s.claims, cid) do
            {:ok, c} -> {:ok, c}
            :error -> :not_found
          end

        :error ->
          :not_found
      end

    {:reply, r, s}
  end

  def handle_call({:transition, id, f, t}, _, s) do
    case Map.fetch(s.claims, id) do
      :error ->
        {:reply, {:error, :effect_claim_not_found}, s}

      {:ok, %{state: state}} when state != f ->
        {:reply, {:error, :effect_claim_state_mismatch}, s}

      {:ok, c} ->
        case ClaimTransition.admit(f, t) do
          :ok -> commit(s, put_in(s, [:claims, id], %{c | state: t}))
          _ -> {:reply, {:error, :effect_claim_transition_refused}, s}
        end
    end
  end

  def handle_call({:append_receipt, id, r}, _, s) do
    cond do
      not (Map.has_key?(s.claims, id) and is_map(r)) ->
        {:reply, {:error, :effect_claim_not_found}, s}

      Map.get(s.counts, id, 0) >= @max_receipts ->
        {:reply, {:error, :receipts_full}, s}

      true ->
        n =
          s
          |> put_in([:receipts, id], [r | Map.get(s.receipts, id, [])])
          |> put_in([:counts, id], Map.get(s.counts, id, 0) + 1)

        commit(s, n)
    end
  end

  def handle_call({:receipts, id}, _, s),
    do:
      {:reply,
       if(Map.has_key?(s.claims, id),
         do: {:ok, s.receipts |> Map.get(id, []) |> Enum.reverse()},
         else: :not_found
       ), s}

  def handle_call(_unmatched, _from, s), do: {:reply, {:error, :invalid_request}, s}

  @impl GenServer
  def handle_info({:DOWN, mon, :process, pid, _}, s) do
    locks =
      s.locks
      |> Enum.reject(fn {_ref, l} -> l.mon == mon and l.holder == pid end)
      |> Map.new()

    {:noreply, %{s | locks: locks}}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp deadline(lease_ms), do: System.monotonic_time(:millisecond) + lease_ms

  # Drop the lock on `ref` when its holder is dead or its lease expired.
  defp reap_stale(s, ref) do
    case Map.fetch(s.locks, ref) do
      {:ok, %{deadline: d} = l} ->
        if System.monotonic_time(:millisecond) >= d or not Process.alive?(l.holder),
          do: drop_lock(s, ref, l),
          else: s

      :error ->
        s
    end
  end

  # Drop only for a dead holder (renew by a foreign caller must not reclaim).
  defp reap_dead(s, ref) do
    case Map.fetch(s.locks, ref) do
      {:ok, l} -> if Process.alive?(l.holder), do: s, else: drop_lock(s, ref, l)
      :error -> s
    end
  end

  defp drop_lock(s, ref, %{mon: mon}) do
    Process.demonitor(mon, [:flush])
    update_in(s, [:locks], &Map.delete(&1, ref))
  end

  defp empty, do: %{claims: %{}, effects: %{}, receipts: %{}}

  # Trust boundary: the store file is written by this module's persist path
  # under the process-owned directory, `[:safe]`-decoded, and shape-validated
  # (%{claims: _, effects: _, receipts: _}) with a fail-closed `empty()`
  # fallback, so a corrupt or hostile file cannot mint atoms or deserialize
  # funs.
  # sobelow_skip ["Misc.BinToTerm"]
  defp load(path) do
    case File.read(path) do
      {:ok, b} ->
        try do
          case :erlang.binary_to_term(b, [:safe]) do
            %{claims: cl, effects: ef, receipts: rc} = x
            when is_map(cl) and is_map(ef) and is_map(rc) ->
              if Enum.all?(rc, fn {_id, l} -> is_list(l) end),
                do: {:ok, Map.take(x, [:claims, :effects, :receipts])},
                else: {:error, :claims_corrupt}

            _ ->
              {:error, :claims_corrupt}
          end
        rescue
          ArgumentError -> {:error, :claims_corrupt}
        end

      {:error, :enoent} ->
        {:ok, empty()}

      {:error, reason} ->
        # Unreadable (not absent) store: crash and let supervision retry rather
        # than silently dropping every persisted claim.
        raise File.Error, reason: reason, action: "read file", path: path
    end
  end

  # Persist `n`. Failure before the rename keeps the previous state `s` (the
  # file is unchanged). Once the rename succeeded the new file is visible, so
  # memory adopts `n` whatever the directory fsync reports (never leave disk
  # ahead of memory). A non-tolerated fsync_dir failure is durable-uncertain:
  # reply :ok and log a redacted warning (no claim data, only the reason).
  defp commit(s, n) do
    case persist(n) do
      :ok ->
        {:reply, :ok, n}

      {:durable_uncertain, reason} ->
        Logger.warning(
          "effect claim store: directory fsync failed after rename (durable-uncertain): " <>
            (if is_atom(reason), do: Atom.to_string(reason), else: "io_error")
        )

        {:reply, :ok, n}

      {:error, _} = e ->
        {:reply, e, s}
    end
  end

  @spec persist(map()) :: :ok | {:durable_uncertain, term()} | {:error, term()}
  defp persist(%{path: path} = s) do
    dir = Path.dirname(path)
    tmp = path <> "." <> Integer.to_string(System.unique_integer([:positive, :monotonic]))

    bin =
      s
      |> Map.drop([:path, :locks, :corrupt, :counts])
      |> Map.update!(:receipts, fn r -> Map.new(r, fn {id, l} -> {id, Enum.reverse(l)} end) end)
      |> :erlang.term_to_binary([:deterministic])

    # The rename is only crash-durable once the parent directory entry is fsynced.
    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, bin, [:binary, :sync]),
         :ok <- File.rename(tmp, path) do
      case fsync_dir(dir) do
        :ok -> :ok
        {:error, r} when r in [:einval, :enotsup, :eperm, :eisdir, :eacces] -> :ok
        {:error, r} -> {:durable_uncertain, r}
      end
    else
      {:error, _} = e ->
        _ = File.rm(tmp)
        e
    end
  end

  @doc false
  @spec fsync_dir(Path.t()) :: :ok | {:error, term()}
  def fsync_dir(dir) do
    case :file.open(String.to_charlist(dir), [:read, :raw, :directory]) do
      {:ok, io} ->
        result = :file.sync(io)
        _ = :file.close(io)
        result

      {:error, _} = e ->
        e
    end
  end
end
