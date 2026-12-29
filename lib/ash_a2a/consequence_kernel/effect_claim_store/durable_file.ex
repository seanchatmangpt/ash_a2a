# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile do
  @moduledoc """
  Durable, file-backed `AshA2A.C2.ClaimStore`: compare-and-set claims that
  survive a BEAM restart (the state is the filesystem, not a process).

  Configure with `config :ash_a2a, claim_store: #{inspect(__MODULE__)}` and
  `config :ash_a2a, claim_store_dir: "/durable/path/claims"`. A directory
  under a volatile tmp root is refused (`:claim_store_dir_not_durable`) using
  `AshA2A.ReceiptStore.durable_path?/1`.

  ## Guarantees

    * `claim/2`: compare-and-set. A second claim of the same digest returns
      `{:error, :already_claimed}`.
    * Fence atomic with the write: under one directory lock the store compares
      `generation` with the highest generation ever claimed (kept in the
      authenticated head, file `fence`). Lower is `{:error, :stale_generation}`
      and writes nothing. The head is written first (with a pending intent),
      then the record, then the head again without the intent, so a crash can
      only over-fence, never under-fence.
    * `complete/2` records the result once (`{:error, {:already_complete, r}}`
      thereafter) and refuses an unclaimed digest (`{:error, :not_claimed}`).
    * Every record and the head carry an HMAC-SHA512 under a mandatory key
      (`:claim_store_key`, else `:receipt_outbox_key`, else
      `:receipt_binding_key`; >= 32 bytes; absent is `:claim_key_missing`,
      short is `:claim_key_unavailable`). The record MAC binds the record's
      file name, so a record cannot be forged, edited or moved to another
      digest: `{:error, :claim_record_corrupt}`, never trusted.
    * Loss and rollback are detected. The head holds `acc`, the XOR of every
      record's MAC. Each operation audits the directory; a deleted, added or
      rolled-back record (or a deleted head while records exist) is
      `{:error, :claim_log_corrupt}`, so record loss cannot re-open a claim.
      Limit: restoring a whole older directory (head and records together)
      is not detectable without an external anchor.

  Cross-process exclusion is a `mkdir` lock (atomic on POSIX) that records its
  holder (OS pid, host, nonce, process start time). A lock older than the stale
  timeout is stolen only when the holder is verifiably dead (pid gone, or pid
  alive with a different start time, i.e. recycled). A verified-live holder is
  waited on up to the lock timeout, then `{:error, {:claim_store_lock_held,
  holder}}`. A holder whose identity cannot be verified (other host, v1 record
  with no start time, invalid pid, no `kill`/`ps`) is waited on until the lock
  is older than 10x the stale timeout, then reaped. Locks with no readable
  holder record are stolen by age alone (legacy compatibility).

  Holder file (`<lock>/holder`) v2, newline-terminated lines:
  `v2`, OS pid, host, nonce, process start time (`ps -o lstart=` with
  whitespace collapsed, or `unknown`). v1 (`v1`, pid, host, nonce) is still read.

  Tunables: `:claim_store_lock_stale_ms` (default 30000),
  `:claim_store_lock_timeout_ms` (default 10000).
  The store has no process and no in-memory state.
  """

  @behaviour AshA2A.C2.ClaimStore

  alias AshA2A.ReceiptStore

  @lock_wait_ms 10_000
  @lock_stale_ms 30_000

  @doc false
  def __sa2a_refusal_codes__ do
    %{
      claim_store_dir_not_durable: :refused_receipt,
      claim_record_corrupt: :refused_receipt,
      claim_log_corrupt: :refused_receipt,
      claim_key_missing: :refused_receipt,
      claim_key_unavailable: :refused_receipt,
      claim_store_lock_timeout: :refused_receipt,
      claim_store_lock_held: :refused_receipt,
      stale_generation: :refused_authority,
      not_claimed: :refused_receipt,
      claim_result_corrupt: :refused_receipt,
      invalid_digest: :refused_receipt,
      invalid_generation: :refused_receipt,
      invalid_result: :refused_receipt
    }
  end

  @doc "Proves durability to the conformance verifier (`c1.durable_claim_store`)."
  @spec durable?() :: true
  def durable?, do: true

  @impl true
  def claim(digest, generation), do: claim(digest, generation, configured_dir())

  @impl true
  def complete(digest, result), do: complete(digest, result, configured_dir())

  @typedoc "Open store: directory plus the HMAC key resolved once at `open/2`."
  @type handle :: %{dir: Path.t(), key: binary()}

  @doc """
  Opens the store in `dir`, resolving the HMAC key once.

  The key is `opts[:key]` when given, else the application env chain
  (`:claim_store_key`, `:receipt_outbox_key`, `:receipt_binding_key`) read at
  this call only. Operations through the returned handle never re-read the env;
  a key change requires reopening. Records written under another key are then
  refused (`:claim_record_corrupt`) on the first operation.
  """
  @spec open(Path.t() | nil, keyword()) :: {:ok, handle()} | {:error, atom()}
  def open(dir, opts \\ []) do
    if ReceiptStore.durable_path?(dir) do
      raw_key =
        case Keyword.fetch(opts, :key) do
          {:ok, k} -> k
          :error -> env_key()
        end

      with {:ok, key} <- validate_key(raw_key) do
        {:ok, %{dir: Path.expand(dir), key: key}}
      end
    else
      {:error, :claim_store_dir_not_durable}
    end
  end

  @doc "Claims `digest` at `generation` in `dir` (a path, or a handle from `open/2`)."
  @spec claim(binary(), non_neg_integer(), Path.t() | handle() | nil) :: :ok | {:error, term()}
  def claim(digest, generation, dir) when is_integer(generation) and generation >= 0 do
    with {:ok, name} <- digest_name(digest) do
      do_claim(name, generation, dir)
    end
  end

  def claim(_digest, _generation, _dir), do: {:error, :invalid_generation}

  defp do_claim(name, generation, dir) do
    with_store(dir, fn dir, key ->
      with {:ok, st} <- audit(dir, key),
           :ok <- check_fence(st, generation) do
        case Map.fetch(st.recs, name) do
          :error ->
            commit(
              dir,
              key,
              st,
              name,
              %{state: :claimed, generation: generation, result: nil},
              generation
            )

          {:ok, _} ->
            {:error, :already_claimed}
        end
      end
    end)
  end

  @doc "Completes a claimed `digest` with `result` in `dir`."
  @spec complete(binary(), term(), Path.t() | handle() | nil) :: :ok | {:error, term()}
  def complete(digest, result, dir) do
    with {:ok, name} <- digest_name(digest),
         {:ok, enc} <- encode_result(result) do
      with_store(dir, fn dir, key ->
        with {:ok, st} <- audit(dir, key) do
          case Map.fetch(st.recs, name) do
            :error ->
              {:error, :not_claimed}

            {:ok, {_tag, %{state: :complete} = rec}} ->
              with {:ok, r} <- decode_result(rec.result) do
                {:error, {:already_complete, r}}
              end

            {:ok, {_tag, %{state: :claimed} = rec}} ->
              with :ok <- check_fence(st, rec.generation) do
                commit(dir, key, st, name, %{rec | state: :complete, result: enc}, st.generation)
              end
          end
        end
      end)
    end
  end

  # Result is stored as a typed binary wrapper so the outer record always
  # decodes; a result that cannot be decoded fails only its own digest.
  defp encode_result(result) do
    bin = :erlang.term_to_binary(result, [:deterministic])

    # Must round-trip the same [:safe] decode the read path uses.
    # sobelow_skip ["Misc.BinToTerm"]
    _ = :erlang.binary_to_term(bin, [:safe])
    {:ok, {:enc, bin}}
  rescue
    _ -> {:error, :invalid_result}
  end

  # sobelow_skip ["Misc.BinToTerm"]
  defp decode_result({:enc, bin}) when is_binary(bin) do
    {:ok, :erlang.binary_to_term(bin, [:safe])}
  rescue
    _ -> {:error, :claim_result_corrupt}
  end

  # Legacy records stored the raw term.
  defp decode_result(raw), do: {:ok, raw}

  defp digest_name(digest) when is_binary(digest) and byte_size(digest) > 0 do
    {:ok, name(digest)}
  end

  defp digest_name(_), do: {:error, :invalid_digest}

  @doc "Reads the record for `digest`: `{:ok, %{state, generation, result}}`, `:not_found` or an error."
  @spec fetch(binary(), Path.t() | handle() | nil) :: {:ok, map()} | :not_found | {:error, term()}
  def fetch(digest, dir \\ nil) do
    with {:ok, name} <- digest_name(digest) do
      with_store(dir || configured_dir(), fn dir, key ->
        with {:ok, st} <- audit(dir, key) do
          case Map.fetch(st.recs, name) do
            {:ok, {_tag, rec}} ->
              with {:ok, r} <- decode_result(rec.result), do: {:ok, %{rec | result: r}}

            :error ->
              :not_found
          end
        end
      end)
    end
  end

  # -- internals --

  @zero <<0::512>>
  @rec_ctx "SA2A-CLAIM-REC-v1\0"
  @head_ctx "SA2A-CLAIM-HEAD-v1\0"

  defp configured_dir, do: Application.get_env(:ash_a2a, :claim_store_dir)

  defp env_key do
    Application.get_env(:ash_a2a, :claim_store_key) ||
      Application.get_env(:ash_a2a, :receipt_outbox_key) ||
      Application.get_env(:ash_a2a, :receipt_binding_key)
  end

  defp validate_key(k) do
    cond do
      is_nil(k) -> {:error, :claim_key_missing}
      is_binary(k) and byte_size(k) >= 32 -> {:ok, k}
      true -> {:error, :claim_key_unavailable}
    end
  end

  defp resolve_key, do: validate_key(env_key())

  @spec with_store(Path.t() | handle() | nil, (Path.t(), binary() -> term())) :: term()
  defp with_store(%{dir: dir, key: key}, fun) do
    with {:ok, h} <- open(dir, key: key) do
      run_locked(h.dir, h.key, fun)
    end
  end

  defp with_store(dir, fun) do
    if ReceiptStore.durable_path?(dir) do
      with {:ok, key} <- resolve_key() do
        run_locked(Path.expand(dir), key, fun)
      end
    else
      {:error, :claim_store_dir_not_durable}
    end
  end

  defp run_locked(dir, key, fun) do
    with :ok <- File.mkdir_p(Path.join(dir, "claims")),
         {:ok, lock, nonce} <- acquire(dir) do
      try do
        sweep_stale_tmp(dir)
        fun.(dir, key)
      after
        release(lock, nonce)
      end
    end
  end

  defp acquire(dir), do: acquire(Path.join(dir, "lock"), System.monotonic_time(:millisecond))

  defp acquire(lock, started) do
    case File.mkdir(lock) do
      :ok ->
        nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

        case File.write(holder_path(lock), holder_body(nonce)) do
          :ok ->
            {:ok, lock, nonce}

          {:error, reason} ->
            File.rm(holder_path(lock))
            File.rmdir(lock)
            {:error, {:claim_store_lock, {:holder_write, reason}}}
        end

      {:error, :eexist} ->
        timed_out? = System.monotonic_time(:millisecond) - started > lock_wait_ms()

        if stale?(lock) do
          case steal(lock) do
            :ok ->
              acquire(lock, started)

            {:wait, holder} ->
              if timed_out? do
                {:error, {:claim_store_lock_held, holder}}
              else
                # SLEEP-CLASS: POLL-STEP (bounded by lock_wait_ms deadline)
                Process.sleep(2)
                acquire(lock, started)
              end
          end
        else
          if timed_out? do
            {:error, :claim_store_lock_timeout}
          else
            # SLEEP-CLASS: POLL-STEP (bounded by lock_wait_ms deadline)
            Process.sleep(2)
            acquire(lock, started)
          end
        end

      {:error, reason} ->
        {:error, {:claim_store_lock, reason}}
    end
  end

  defp lock_wait_ms,
    do: Application.get_env(:ash_a2a, :claim_store_lock_timeout_ms, @lock_wait_ms)

  defp stale_ms, do: Application.get_env(:ash_a2a, :claim_store_lock_stale_ms, @lock_stale_ms)

  defp stale_s, do: max(div(stale_ms(), 1000), 1)

  defp lock_age_s(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: m}} -> System.os_time(:second) - m
      _ -> nil
    end
  end

  defp stale?(lock) do
    case lock_age_s(lock) do
      nil -> false
      age -> age > stale_s()
    end
  end

  # Fresh = not past the stale threshold (a live acquirer wrote into it recently).
  defp fresh?(path) do
    case lock_age_s(path) do
      nil -> false
      age -> age <= stale_s()
    end
  end

  # Holder record inside the lock dir (v2):
  # "v2\n<os pid>\n<host>\n<nonce>\n<process start time | unknown>\n".
  defp holder_path(lock), do: Path.join(lock, "holder")

  @doc false
  def holder_body(nonce) do
    "v2\n#{System.pid()}\n#{host()}\n#{nonce}\n#{own_process_start()}\n"
  end

  # Current OS process's start time is immutable for the VM's lifetime;
  # caching it avoids spawning `ps` inside every lock acquisition critical
  # section. `process_start/1` itself stays uncached for `holder_status/1`.
  defp own_process_start do
    pid = System.pid()
    key = {__MODULE__, :own_process_start, pid}

    case :persistent_term.get(key, nil) do
      nil ->
        start = process_start(pid) || "unknown"
        :persistent_term.put(key, start)
        start

      start ->
        start
    end
  end

  # Always a non-empty hostname, so every lock body records its owner host.
  defp host do
    case :inet.gethostname() do
      {:ok, h} when h != [] -> List.to_string(h)
      _ -> "unknown-host"
    end
  end

  @doc false
  def parse_holder(body) when is_binary(body) do
    case String.split(body, "\n", trim: true) do
      ["v2", pid, host, nonce, start] ->
        {:ok, %{pid: pid, host: host, nonce: nonce, start: start}}

      ["v1", pid, host, nonce] ->
        {:ok, %{pid: pid, host: host, nonce: nonce, start: nil}}

      _ ->
        :unknown
    end
  end

  defp read_holder(lock) do
    case File.read(holder_path(lock)) do
      {:ok, body} -> parse_holder(body)
      _ -> :unknown
    end
  end

  @doc false
  # Positive integer pid or :error (rejects -1, 0, junk, trailing garbage).
  def parse_pid(pid) when is_integer(pid) and pid > 0, do: {:ok, pid}

  def parse_pid(pid) when is_binary(pid) do
    case Integer.parse(pid) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  def parse_pid(_), do: :error

  @doc false
  # Normalized `ps -o lstart=` for the pid, or nil when unobtainable.
  def process_start(pid) do
    case parse_pid(pid) do
      {:ok, n} ->
        case System.find_executable("ps") do
          ps when is_binary(ps) ->
            case System.cmd(ps, ["-o", "lstart=", "-p", Integer.to_string(n)],
                   stderr_to_stdout: true
                 ) do
              {out, 0} ->
                s = out |> String.split() |> Enum.join(" ")
                if s != "", do: s, else: nil

              {_, _} ->
                nil
            end

          nil ->
            nil
        end

      :error ->
        nil
    end
  end

  @doc false
  # Only remove the lock if it is still ours (a stolen lock is not ours to free).
  def release(lock, nonce) do
    case read_holder(lock) do
      {:ok, %{nonce: ^nonce}} ->
        File.rm(holder_path(lock))
        File.rmdir(lock)

      _ ->
        :ok
    end
  end

  # Called only after the age threshold passed. Returns :ok (lock reaped or
  # gone, retry), {:wait, holder} (holder live/unverifiable, keep polling) or
  # {:error, _}. A lock with no readable holder record falls back to age-only
  # stealing (legacy compatibility). An unverifiable holder is reaped only
  # past the absolute ceiling of 10x the stale threshold.
  defp steal(lock) do
    case read_holder(lock) do
      :unknown ->
        reap(lock, nil)

      {:ok, holder} ->
        case holder_status(holder) do
          :dead ->
            reap(lock, holder)

          :alive_verified ->
            {:wait, holder}

          :unverified ->
            age = lock_age_s(lock)

            if is_integer(age) and age > 10 * stale_s() do
              reap(lock, holder)
            else
              {:wait, holder}
            end
        end
    end
  end

  @doc false
  # :dead | :alive_verified | :unverified
  def holder_status(%{host: h}) when not is_binary(h) or h == "", do: :unverified

  # A lock owned by a different hostname: local pid liveness says nothing about
  # a foreign pid namespace, so it is never judged dead here. It is reaped only
  # by the age ceiling (10x stale) applied in `steal/1`.
  def holder_status(%{host: h, pid: pid} = holder) when is_binary(h) do
    if h == host() do
      case parse_pid(pid) do
        {:ok, n} ->
          case pid_state(n) do
            :dead ->
              :dead

            :alive ->
              case Map.get(holder, :start) do
                s when s in [nil, "unknown"] ->
                  :unverified

                recorded ->
                  case process_start(n) do
                    nil -> :unverified
                    ^recorded -> :alive_verified
                    # same pid, different start time: the pid was recycled
                    _ -> :dead
                  end
              end

            {:error, _} ->
              :unverified
          end

        :error ->
          :unverified
      end
    else
      :unverified
    end
  end

  def holder_status(_), do: :unverified

  # Atomic rename elects one reaper; afterwards re-check that the reaped dir
  # still carries the holder judged dead and is not fresh, else put it back.
  # A reap guard (`<lock>.reap`, mkdir) serialises reapers so only one runs
  # judge + rename + restore at a time. A guard older than the stale threshold
  # belongs to a dead reaper and is removed.
  defp reap(lock, judged) do
    guard = lock <> ".reap"

    case File.mkdir(guard) do
      :ok ->
        try do
          if same_holder?(judged, read_holder(lock)) and stale?(lock) do
            do_reap(lock, judged)
          else
            {:wait, :changed_during_steal}
          end
        after
          File.rmdir(guard)
        end

      {:error, :eexist} ->
        guard_stale_s = stale_s()

        case lock_age_s(guard) do
          age when is_integer(age) and age > guard_stale_s -> File.rmdir(guard)
          _ -> :ok
        end

        {:wait, judged}

      {:error, _} ->
        {:wait, judged}
    end
  end

  defp same_holder?(nil, :unknown), do: true
  defp same_holder?(%{nonce: n}, {:ok, %{nonce: n}}), do: true
  defp same_holder?(_, _), do: false

  defp do_reap(lock, judged) do
    grave = lock <> ".stale." <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    case File.rename(lock, grave) do
      :ok ->
        case finish_reap(lock, grave, judged) do
          {:error, {:claim_store_lock_held, :changed_during_steal}} ->
            {:wait, :changed_during_steal}

          other ->
            other
        end

      {:error, :enoent} ->
        # someone else reaped or released it first; retry acquisition
        :ok

      {:error, _} ->
        # rename failed for another reason (eacces, eio, ...): the lock is
        # still there, so retrying immediately would spin. Poll under deadline.
        {:wait, judged}
    end
  end

  @doc false
  # Never rm_rf a grave whose holder differs from the one judged, or whose
  # mtime is fresh (a new acquirer wrote into it). Restore fails closed: if the
  # lock path is occupied or the rename fails, nothing is removed.
  def finish_reap(lock, grave, judged) do
    same? =
      case {judged, read_holder(grave)} do
        {nil, :unknown} -> true
        {%{nonce: n}, {:ok, %{nonce: n}}} -> true
        _ -> false
      end

    if same? and not fresh?(grave) do
      File.rm_rf(grave)
      :ok
    else
      # NOTE: rename(2) would silently replace an EMPTY dir at `lock`; the
      # exists? guard narrows (does not close) that window.
      # When the lock path is re-occupied the grave is KEPT: it may hold a live
      # holder's lock (pinned by ash_a2a_l10_durable_lock_test).
      _restored? = not match?({:ok, _}, File.lstat(lock)) and File.rename(grave, lock) == :ok

      {:error, {:claim_store_lock_held, :changed_during_steal}}
    end
  end

  @doc false
  # :alive | :dead | {:error, reason}. kill -0 exit 0 = alive; nonzero with
  # EPERM = alive (other user); otherwise dead. Invalid pids are rejected
  # before any process signalling (kill -0 -1 / 0 would address groups).
  def pid_state(pid) do
    with {:ok, n} <- parse_pid(pid),
         kill when is_binary(kill) <- System.find_executable("kill") || {:error, :no_kill_binary} do
      case System.cmd(kill, ["-0", Integer.to_string(n)], stderr_to_stdout: true) do
        {_, 0} ->
          :alive

        {out, _} ->
          if Regex.match?(~r/EPERM|permit/i, out), do: :alive, else: :dead
      end
    else
      :error -> {:error, :invalid_pid}
      {:error, _} = e -> e
    end
  end

  defp name(digest) when is_binary(digest) and byte_size(digest) > 0,
    do: Base.encode16(:crypto.hash(:sha512, digest), case: :lower)
  defp claim_path(dir, name), do: Path.join([dir, "claims", name])
  defp fence_path(dir), do: Path.join(dir, "fence")

  defp mac(key, ctx, bin), do: :crypto.mac(:hmac, :sha512, key, [ctx, bin])
  defp rec_mac(key, name, body), do: mac(key, @rec_ctx, [name, 0, body])

  # Authenticated audit of head + every record. Fail closed on any mismatch.
  defp audit(dir, key) do
    with {:ok, recs} <- read_records(dir, key),
         {:ok, head} <- read_head(dir, key, map_size(recs)) do
      acc = Enum.reduce(recs, @zero, fn {_n, {tag, _}}, a -> :crypto.exor(a, tag) end)

      cond do
        acc == head.acc ->
          {:ok, %{generation: head.generation, acc: acc, recs: recs}}

        # crash between the pending head write and the record write: the
        # operation never happened; the fence stays raised (over-fence only)
        match?(%{old_tag: _, new_tag: _}, head.pending) and
            acc ==
              :crypto.exor(head.acc, :crypto.exor(head.pending.old_tag, head.pending.new_tag)) ->
          {:ok, %{generation: head.generation, acc: acc, recs: recs}}

        true ->
          {:error, :claim_log_corrupt}
      end
    end
  end

  defp read_records(dir, key) do
    case File.ls(Path.join(dir, "claims")) do
      {:ok, names} ->
        names
        |> Enum.reject(&Regex.match?(~r/\A[0-9a-f]{128}\.tmp\.\d+\z/, &1))
        |> Enum.reduce_while({:ok, %{}}, fn n, {:ok, acc} ->
          case read_authenticated(claim_path(dir, n), fn body -> rec_mac(key, n, body) end) do
            {:ok, tag, rec} -> {:cont, {:ok, Map.put(acc, n, {tag, rec})}}
            {:error, _} = e -> {:halt, e}
          end
        end)

      {:error, reason} ->
        {:error, {:claim_store_io, reason}}
    end
  end

  defp read_head(dir, key, nrecs) do
    case read_authenticated(fence_path(dir), fn body -> mac(key, @head_ctx, body) end) do
      {:ok, _tag, %{generation: g, acc: a} = h} ->
        {:ok, %{generation: g, acc: a, pending: h[:pending]}}

      {:ok, _, _} ->
        {:error, :claim_record_corrupt}

      {:error, :enoent} when nrecs == 0 ->
        {:ok, %{generation: nil, acc: @zero, pending: nil}}

      {:error, :enoent} ->
        {:error, :claim_log_corrupt}

      {:error, _} = e ->
        e
    end
  end

  defp check_fence(%{generation: nil}, _), do: :ok
  defp check_fence(%{generation: fence}, g) when g >= fence, do: :ok
  defp check_fence(_, _), do: {:error, :stale_generation}

  defp commit(dir, key, st, name, rec, generation) do
    body = encode(rec)
    new_tag = rec_mac(key, name, body)

    old_tag =
      case Map.get(st.recs, name),
        do: (
          nil -> @zero
          {t, _} -> t
        )

    acc = :crypto.exor(st.acc, :crypto.exor(old_tag, new_tag))
    gen = max(generation, st.generation || 0)

    with :ok <-
           write_head(dir, key, %{
             generation: gen,
             acc: acc,
             pending: %{old_tag: old_tag, new_tag: new_tag}
           }),
         :ok <- write_bytes(claim_path(dir, name), [new_tag, body]) do
      write_head(dir, key, %{generation: gen, acc: acc, pending: nil})
    end
  end

  defp write_head(dir, key, head) do
    body = encode(head)
    write_bytes(fence_path(dir), [mac(key, @head_ctx, body), body])
  end

  defp encode(term), do: :erlang.term_to_binary(term, [:deterministic])

  # Trust boundary: bodies are HMAC-SHA512 authenticated against this store's
  # own key before decode (:crypto.hash_equals), and the decode is `[:safe]`,
  # so tampered bytes fail the MAC before `binary_to_term` ever runs and a
  # corrupted authenticated body cannot mint atoms or deserialize funs.
  # sobelow_skip ["Misc.BinToTerm"]
  defp read_authenticated(path, mac_fun) do
    case File.read(path) do
      {:ok, <<sum::binary-size(64), body::binary>>} ->
        expected = mac_fun.(body)

        if :crypto.hash_equals(sum, expected) do
          try do
            {:ok, expected, :erlang.binary_to_term(body, [:safe])}
          rescue
            _ -> {:error, :claim_record_corrupt}
          end
        else
          {:error, :claim_record_corrupt}
        end

      {:ok, _} ->
        {:error, :claim_record_corrupt}

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, {:claim_store_io, reason}}
    end
  end

  @tmp_stale_s 60

  @doc false
  # Removes `*.tmp.<n>` files left by crashed writes in the store root and its
  # `claims` dir when their mtime is older than `max_age_s` (default 60s).
  # Only names ending in `.tmp.<digits>` are candidates; the live `fence` file
  # and claim records never match. Returns the number of files removed.
  @spec sweep_stale_tmp(Path.t(), non_neg_integer()) :: non_neg_integer()
  def sweep_stale_tmp(dir, max_age_s \\ @tmp_stale_s) do
    [dir, Path.join(dir, "claims")]
    |> Enum.map(&sweep_dir(&1, nil, max_age_s))
    |> Enum.sum()
  end

  defp sweep_dir(dir, prefix, max_age_s) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&stale_tmp_name?(&1, prefix))
        |> Enum.count(fn n ->
          p = Path.join(dir, n)

          case lock_age_s(p) do
            age when is_integer(age) and age > max_age_s -> File.rm(p) == :ok
            _ -> false
          end
        end)

      _ ->
        0
    end
  end

  defp stale_tmp_name?(name, nil), do: Regex.match?(~r/\.tmp\.\d+\z/, name)

  defp stale_tmp_name?(name, prefix),
    do: String.starts_with?(name, prefix <> ".tmp.") and stale_tmp_name?(name, nil)

  defp write_bytes(path, iodata) do
    sweep_dir(Path.dirname(path), Path.basename(path), @tmp_stale_s)
    tmp = path <> ".tmp.#{System.unique_integer([:positive])}"

    with :ok <- File.write(tmp, iodata, [:binary, :sync]),
         :ok <- File.rename(tmp, path),
         :ok <- sync_dir(Path.dirname(path)) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, {:claim_store_io, reason}}
    end
  end

  # The rename is crash-durable only once the parent directory entry is
  # fsynced; otherwise an acknowledged claim can vanish on power loss.
  # Platforms that cannot sync a directory report a tolerated error.
  @spec sync_dir(Path.t()) :: :ok | {:error, term()}
  defp sync_dir(dir) do
    case AshA2A.ConsequenceKernel.EffectClaimStore.File.fsync_dir(dir) do
      :ok -> :ok
      {:error, r} when r in [:einval, :enotsup, :eperm, :eisdir, :eacces] -> :ok
      {:error, _} = e -> e
    end
  end
end
