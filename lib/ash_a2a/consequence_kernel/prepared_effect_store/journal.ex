# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.PreparedEffectStore.Journal do
  @moduledoc """
  Durable, keyed, sequence-numbered `AshA2A.ConsequenceKernel.PreparedEffectStore`.

  State is an append-only log (`journal.log`) replayed on every operation, so a
  BEAM restart loses nothing. Use it as `{#{inspect(__MODULE__)}, handle}` where
  `handle` comes from `open/2` or `from_config/0`.

  ## Integrity

    * Entry `n` is `{n, prev_tag, event}`; its tag is the HMAC (via the
      configured `ConsequenceKernel.KeyCustody` provider) of those
      bytes, and entry `n+1` embeds entry `n`'s tag. Sequence numbers must be
      exactly `1..n`; an edit, swap, duplicate or gap is refused
      (`:prepared_authentication_failed`, `:journal_corrupt`,
      `:journal_sequence_gap`).
    * A MAC'd `head` file records the last sequence and tag; a log shorter than
      the head is `:journal_truncated`.
    * The key is mandatory: `open/2` without a provider is
      `:journal_key_missing`; a provider whose key is unusable (HMAC needs
      >= 32 bytes) is `:prepared_key_unavailable`. A tmp or unset directory is
      `:journal_dir_not_durable`.

  Writers are serialised across OS processes by a `mkdir` lock. Appends are
  `fsync`ed before the head is advanced.
  """

  @behaviour AshA2A.ConsequenceKernel.PreparedEffectStore

  alias AshA2A.ConsequenceKernel.KeyCustody
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Transition
  alias AshA2A.ReceiptStore

  @lock_wait_ms 10_000
  @lock_stale_s 30

  @type handle :: %{dir: Path.t(), key_provider: {module(), keyword()}}

  @doc false
  def __sa2a_refusal_codes__ do
    %{
      journal_key_missing: :refused_receipt,
      journal_dir_not_durable: :refused_receipt,
      journal_truncated: :refused_receipt,
      journal_corrupt: :refused_receipt,
      journal_sequence_gap: :refused_receipt,
      journal_lock_timeout: :refused_receipt,
      journal_lock_held: :refused_receipt,
      journal_lock_restore_failed: :refused_receipt,
      journal_poisoned: :refused_receipt,
      journal_rollback_failed: :refused_receipt,
      journal_head_mismatch: :refused_receipt,
      prepared_record_unreplayable: :refused_receipt
    }
  end

  @doc "Proves durability to callers that check it."
  @spec durable?() :: true
  def durable?, do: true

  @doc "Opens the journal in `dir` with `key_provider` (`{module, opts}`), refusing weak config."
  @spec open(Path.t() | nil, {module(), keyword()} | nil) :: {:ok, handle()} | {:error, atom()}
  def open(dir, key_provider) do
    cond do
      not ReceiptStore.durable_path?(dir) ->
        {:error, :journal_dir_not_durable}

      is_nil(key_provider) ->
        {:error, :journal_key_missing}

      true ->
        {provider, opts} = key_provider

        case KeyCustody.mac(provider, "sa2a-journal-open-probe", opts) do
          {:ok, _} ->
            expanded = Path.expand(dir)
            # Reopening clears a rollback-failure poison for this directory.
            _ = :persistent_term.erase({__MODULE__, :poisoned, expanded})
            {:ok, %{dir: expanded, key_provider: key_provider}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Handle from application env: dir `:prepared_journal_dir` (default
  `<receipt_outbox_dir>/prepared_journal`), key `:receipt_outbox_key` or
  `:receipt_binding_key` under `KeyCustody.HmacSha512`.
  """
  @spec from_config() :: {:ok, handle()} | {:error, atom()}
  def from_config do
    dir =
      Application.get_env(:ash_a2a, :prepared_journal_dir) ||
        case Application.get_env(:ash_a2a, :receipt_outbox_dir) do
          d when is_binary(d) and d != "" -> Path.join(d, "prepared_journal")
          _ -> nil
        end

    key =
      Application.get_env(:ash_a2a, :receipt_outbox_key) ||
        Application.get_env(:ash_a2a, :receipt_binding_key)

    provider = if is_binary(key), do: {KeyCustody.HmacSha512, [key: key]}, else: nil

    if is_nil(Application.get_env(:ash_a2a, :prepared_journal_dir)) and is_nil(dir) and
         not (Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0) and
                Mix.env() in [:dev, :test]) do
      require Logger

      Logger.warning(
        "AshA2A prepared journal: no :prepared_journal_dir or :receipt_outbox_dir configured; " <>
          "the journal will refuse to open"
      )
    end

    open(dir, provider)
  end

  @doc "Sequence numbers present in the verified log."
  @spec sequence(handle()) :: {:ok, [pos_integer()]} | {:error, term()}
  def sequence(h), do: with({:ok, st} <- read_load(h), do: {:ok, Enum.to_list(1..st.seq//1)})

  @doc """
  Verified head sequence number. The key is fixed in the handle at `open/2`
  or `from_config/0`; later `Application.put_env` changes never affect an
  open handle (reopen to rotate).
  """
  @spec head(handle()) :: {:ok, non_neg_integer()} | {:error, term()}
  def head(h), do: with({:ok, st} <- read_load(h), do: {:ok, st.seq})

  # -- PreparedEffectStore callbacks --

  @impl true
  def put(h, %{digest: digest} = record) do
    event = {:put, Map.put(record, :outcome, nil)}

    if replayable?(event) do
      mutate(h, fn st ->
        if Map.has_key?(st.records, digest),
          do: {:error, :prepared_duplicate},
          else: {:ok, :ok, [event]}
      end)
    else
      {:error, :prepared_record_unreplayable}
    end
  end

  # A record must survive the exact decode replay applies, else one bad put
  # would poison every later load.
  defp replayable?(event) do
    body = :erlang.term_to_binary({1, "", event}, [:deterministic])
    match?({:ok, {1, "", ^event}}, decode(body))
  rescue
    ArgumentError -> false
  end

  @impl true
  def fetch(h, digest) do
    with {:ok, st} <- read_load(h) do
      case Map.fetch(st.records, digest) do
        {:ok, r} -> {:ok, r}
        :error -> :not_found
      end
    end
  end

  @impl true
  def transition(h, digest, from, to) do
    mutate(h, fn st ->
      case Map.fetch(st.records, digest) do
        {:ok, r} ->
          if r.state == from do
            case Transition.admit(from, to) do
              :ok -> {:ok, :ok, [{:transition, digest, from, to}]}
              {:error, :prepared_transition_refused} = err -> err
            end
          else
            {:error, :prepared_transition_refused}
          end

        :error ->
          {:error, :prepared_transition_refused}
      end
    end)
  end

  @impl true
  def claim_request(h, id, owner), do: claim(h, :requests, id, owner)
  @impl true
  def claim_effect(h, id, owner), do: claim(h, :effects, id, owner)

  @impl true
  def complete(h, digest, outcome) do
    event = {:complete, digest, outcome}

    if replayable?(event) do
      mutate(h, fn st ->
        case Map.fetch(st.records, digest) do
          {:ok, %{state: :completed}} ->
            if Map.has_key?(st.completed, digest),
              do: {:error, :already_completed},
              else: {:ok, :ok, [event]}

          {:ok, _} ->
            {:error, :prepared_not_completed}

          :error ->
            {:error, :prepared_record_missing}
        end
      end)
    else
      {:error, :prepared_record_unreplayable}
    end
  end

  defp claim(h, key, id, owner)
       when is_binary(id) and byte_size(id) > 0 and not is_nil(owner) do
    event = {:claim, key, id, owner}

    if replayable?(event) do
      mutate(h, fn st ->
        case Map.fetch(st[key], id) do
          :error -> {:ok, :ok, [event]}
          {:ok, ^owner} -> {:ok, :ok, []}
          {:ok, _} -> {:error, :claim_conflict}
        end
      end)
    else
      {:error, :prepared_record_unreplayable}
    end
  end

  defp claim(_h, _key, _id, _owner), do: {:error, :invalid_claim_identity}

  # -- log machinery --

  defp log_path(h), do: Path.join(h.dir, "journal.log")
  defp head_path(h), do: Path.join(h.dir, "head")

  defp empty, do: %{seq: 0, tag: "", records: %{}, completed: %{}, requests: %{}, effects: %{}}

  defp apply_event(st, {:put, %{digest: d} = r}), do: put_in(st, [:records, d], r)
  defp apply_event(st, {:transition, d, _from, to}), do: put_in(st, [:records, d, :state], to)

  defp apply_event(st, {:complete, d, out}) do
    st
    |> put_in([:records, d, :outcome], out)
    |> put_in([:completed, d], true)
  end

  defp apply_event(st, {:claim, key, id, owner}), do: put_in(st, [key, id], owner)

  # Lock-free reads race the writer (a half-written frame or a head ahead of
  # the log reads as corrupt/truncated). On those verdicts, re-read once under
  # the writer lock, where the log is quiescent.
  defp read_load(h) do
    if poisoned?(h) do
      {:error, :journal_poisoned}
    else
      case load(h) do
        {:error, reason} when reason in [:journal_corrupt, :journal_truncated] ->
          with_lock(h, fn ->
            if poisoned?(h), do: {:error, :journal_poisoned}, else: load(h, true)
          end)

        other ->
          other
      end
    end
  end

  defp mutate(h, fun) do
    with_lock(h, fn ->
      with :ok <- if(poisoned?(h), do: {:error, :journal_poisoned}, else: :ok),
           {:ok, st} <- load(h, true) do
        case fun.(st) do
          {:ok, reply, events} ->
            case append(h, st, events) do
              :ok -> reply
              {:error, _} = e -> e
            end

          {:error, _} = e ->
            e
        end
      end
    end)
  end

  defp append(_h, _st, []), do: :ok

  defp append(h, st, events) do
    # MAC every frame before touching the log: a key failure must refuse the
    # whole append, never crash mid-batch or leave a partial write.
    framed =
      Enum.reduce_while(events, {:ok, [], {st.seq, st.tag}}, fn ev, {:ok, acc, {seq, prev}} ->
        body = :erlang.term_to_binary({seq + 1, prev, ev}, [:deterministic])

        case mac(h, body) do
          {:ok, tag} ->
            frame = <<byte_size(body)::32, body::binary, byte_size(tag)::16, tag::binary>>
            {:cont, {:ok, [frame | acc], {seq + 1, tag}}}

          {:error, _} = e ->
            {:halt, e}
        end
      end)

    with {:ok, rev_frames, {seq, tag}} <- framed,
         offset = log_size(h),
         {:ok, io} <- File.open(log_path(h), [:append, :binary, :raw]) do
      result =
        with :ok <- :file.write(io, Enum.reverse(rev_frames)),
             do: :file.sync(io)

      closed = File.close(io)

      with :ok <- result,
           :ok <- closed,
           :ok <- write_head(h, seq, tag) do
        :ok
      else
        {:error, reason} ->
          # A failed append (frames or head) may leave durable frames the
          # caller was told failed: cut back to the pre-append offset and
          # restore the prior head so the log stays a valid prefix.
          rolled_back(h, st, offset, reason)
      end
    else
      {:error, {:journal_io, _}} = e -> e
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, reason} -> {:error, {:journal_io, reason}}
    end
  end

  defp log_size(h) do
    case File.stat(log_path(h)) do
      {:ok, %{size: n}} -> n
      _ -> 0
    end
  end

  defp rolled_back(h, st, offset, reason) do
    with :ok <- rollback(h, offset),
         :ok <- restore_head(h, st) do
      {:error, journal_reason(reason)}
    else
      {:error, rollback_reason} ->
        poison(h)
        {:error, {:journal_rollback_failed, rollback_reason}}
    end
  end

  defp journal_reason({:journal_io, _} = e), do: e
  defp journal_reason(r) when is_atom(r), do: r
  defp journal_reason(r), do: {:journal_io, r}

  # write_head may have renamed the new head into place before failing (e.g.
  # directory fsync): put the pre-append head back so head <= log.
  defp restore_head(h, %{seq: 0}) do
    case File.rm(head_path(h)) do
      r when r in [:ok, {:error, :enoent}] -> sync_dir(h)
      {:error, _} = e -> e
    end
  end

  defp restore_head(h, %{seq: seq, tag: tag}), do: write_head(h, seq, tag)

  defp poison_key(h), do: {__MODULE__, :poisoned, h.dir}
  defp poison(h), do: :persistent_term.put(poison_key(h), true)
  defp poisoned?(h), do: :persistent_term.get(poison_key(h), false)

  defp rollback(h, offset) do
    with {:ok, io} <- :file.open(log_path(h), [:read, :write, :raw, :binary]) do
      result =
        with {:ok, _} <- :file.position(io, offset),
             :ok <- :file.truncate(io),
             do: :file.sync(io)

      _ = :file.close(io)
      result
    end
  end

  # Persist the rename itself. Platforms that cannot open a directory for
  # sync report one of the tolerated errors; any other error is surfaced.
  defp sync_dir(h) do
    case :file.open(String.to_charlist(h.dir), [:read, :raw, :directory]) do
      {:ok, io} ->
        result = :file.sync(io)
        _ = :file.close(io)

        case result do
          :ok -> :ok
          {:error, r} when r in [:einval, :enotsup, :eperm, :eisdir] -> :ok
          {:error, _} = e -> e
        end

      {:error, r} when r in [:eisdir, :einval, :enotsup, :eperm, :eacces] ->
        :ok

      {:error, _} = e ->
        e
    end
  end

  defp write_head(h, seq, tag) do
    body = :erlang.term_to_binary({seq, tag}, [:deterministic])
    tmp = head_path(h) <> ".tmp.#{System.unique_integer([:positive])}"

    with {:ok, htag} <- mac(h, body),
         :ok <- File.write(tmp, [<<byte_size(body)::32>>, body, htag], [:binary, :sync]),
         :ok <- File.rename(tmp, head_path(h)),
         :ok <- sync_dir(h) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        if is_atom(reason), do: {:error, reason}, else: {:error, {:journal_io, reason}}
    end
  end

  # `repair?` is true only under the writer lock: a torn final frame is then
  # provably a crash remnant (no concurrent writer) and is cut back to the last
  # valid frame. Lock-free it reads as :journal_corrupt and read_load retries.
  defp load(h, repair? \\ false) do
    with :ok <- ensure_dir(h),
         {:ok, log} <- read_log(h),
         head = read_head(h),
         head_seq = head_seq(head),
         {:ok, st, tail} <- replay(h, log, empty(), 0, head_seq),
         {:ok, st} <- check_head(head, st, h, repair?),
         :ok <- repair_tail(h, tail, repair?) do
      {:ok, Map.delete(st, :at_head)}
    end
  end

  defp repair_tail(_h, :clean, _repair?), do: :ok
  defp repair_tail(_h, {:torn, _valid}, false), do: {:error, :journal_corrupt}

  defp repair_tail(h, {:torn, valid}, true) do
    case rollback(h, valid) do
      :ok -> :ok
      {:error, r} -> {:error, {:journal_io, r}}
    end
  end

  defp head_seq({:ok, {seq, _tag}}), do: seq
  defp head_seq(_), do: nil

  defp ensure_dir(h) do
    case File.mkdir_p(h.dir) do
      :ok -> :ok
      {:error, r} -> {:error, {:journal_io, r}}
    end
  end

  defp read_log(h) do
    case File.read(log_path(h)) do
      {:ok, bin} -> {:ok, bin}
      {:error, :enoent} -> {:ok, <<>>}
      {:error, r} -> {:error, {:journal_io, r}}
    end
  end

  # Returns {:ok, st, :clean | {:torn, valid_bytes}}. A torn tail is an
  # incomplete final frame (crash mid-append); a complete frame that fails
  # verification is corruption, never torn.
  defp replay(_h, <<>>, st, _off, _hs), do: {:ok, st, :clean}

  defp replay(
         h,
         <<blen::32, body::binary-size(blen), tlen::16, tag::binary-size(tlen), rest::binary>> =
           frame,
         st,
         off,
         hs
       ) do
    # The rescue lives in replay_frame/4 so this recursion stays a tail call
    # (a function-level rescue would grow the stack once per log entry).
    case replay_frame(h, body, tag, st) do
      {:ok, st2} ->
        st3 = if st2.seq == hs, do: Map.put(st2, :at_head, tag), else: st2
        replay(h, rest, st3, off + byte_size(frame) - byte_size(rest), hs)

      {:error, _} = e ->
        e
    end
  end

  defp replay(_h, tail, st, off, _hs) do
    if incomplete_frame?(tail), do: {:ok, st, {:torn, off}}, else: {:error, :journal_corrupt}
  end

  defp incomplete_frame?(tail) when byte_size(tail) < 4, do: true

  defp incomplete_frame?(<<blen::32, rest::binary>>) when byte_size(rest) < blen, do: true

  defp incomplete_frame?(<<blen::32, _body::binary-size(blen), rest::binary>>),
    do: byte_size(rest) < 2 or incomplete_tag?(rest)

  defp incomplete_tag?(<<tlen::16, rest::binary>>), do: byte_size(rest) < tlen

  defp replay_frame(h, body, tag, st) do
    with :ok <- verify(h, body, tag),
         {:ok, {seq, prev, ev}} <- decode(body),
         :ok <- check_seq(seq, prev, st) do
      {:ok, %{apply_event(st, ev) | seq: seq, tag: tag}}
    end
  rescue
    _e in [ArgumentError, FunctionClauseError, KeyError, BadMapError, MatchError] ->
      {:error, :journal_corrupt}
  end

  # Trust boundary: journal/head bodies are `[:safe]`-decoded and then
  # shape-validated ({seq, prev, ev} / {seq, tag}) below, so a corrupt or
  # hostile file fails closed to `:journal_corrupt` instead of minting atoms
  # or deserializing funs.
  # sobelow_skip ["Misc.BinToTerm"]
  defp decode(body) do
    case :erlang.binary_to_term(body, [:safe]) do
      {seq, prev, ev} when is_integer(seq) and is_binary(prev) -> {:ok, {seq, prev, ev}}
      _ -> {:error, :journal_corrupt}
    end
  rescue
    ArgumentError -> {:error, :journal_corrupt}
  end

  defp check_seq(seq, prev, st) do
    cond do
      seq != st.seq + 1 -> {:error, :journal_sequence_gap}
      prev != st.tag -> {:error, :prepared_authentication_failed}
      true -> :ok
    end
  end

  # {:ok, :none | {seq, tag}} | {:error, reason}; verified head file.
  defp read_head(h) do
    case File.read(head_path(h)) do
      {:ok, <<blen::32, body::binary-size(blen), htag::binary>>} ->
        with :ok <- verify(h, body, htag),
             {:ok, {seq, tag}} <- decode_head(body) do
          {:ok, {seq, tag}}
        end

      {:ok, _} ->
        {:error, :journal_corrupt}

      {:error, :enoent} ->
        {:ok, :none}

      {:error, r} ->
        {:error, {:journal_io, r}}
    end
  end

  # A crash between the first frame's fsync and the first head write leaves
  # exactly one valid frame and no head: under the writer lock that is a
  # repairable remnant (the frame's MAC and chain were already verified by
  # replay), so the head is written instead of refusing :journal_truncated.
  defp check_head({:ok, :none}, %{seq: 1, tag: tag} = st, h, true) do
    with :ok <- write_head(h, 1, tag), do: {:ok, st}
  end

  defp check_head(head, st, _h, _repair?), do: check_head(head, st)

  defp check_head({:error, _} = e, _st), do: e
  defp check_head({:ok, :none}, %{seq: 0} = st), do: {:ok, st}
  defp check_head({:ok, :none}, _st), do: {:error, :journal_truncated}

  defp check_head({:ok, {seq, _tag}}, %{seq: s}) when s < seq, do: {:error, :journal_truncated}

  # The head MAC covers (seq, tag): the log entry at that sequence must carry
  # that very tag, else the log was rewritten behind the head.
  defp check_head({:ok, {_seq, tag}}, st) do
    if Map.get(st, :at_head) == tag,
      do: {:ok, st},
      else: {:error, :journal_head_mismatch}
  end

  # sobelow_skip ["Misc.BinToTerm"]
  defp decode_head(body) do
    case :erlang.binary_to_term(body, [:safe]) do
      {seq, tag} when is_integer(seq) and seq >= 1 and is_binary(tag) -> {:ok, {seq, tag}}
      _ -> {:error, :journal_corrupt}
    end
  rescue
    ArgumentError -> {:error, :journal_corrupt}
  end

  defp mac(h, bytes) do
    {provider, opts} = h.key_provider
    KeyCustody.mac(provider, bytes, opts)
  end

  defp verify(h, bytes, tag) do
    {provider, opts} = h.key_provider

    case KeyCustody.verify(provider, bytes, tag, opts) do
      :ok -> :ok
      {:error, :prepared_key_unavailable} = e -> e
      _ -> {:error, :prepared_authentication_failed}
    end
  end

  # -- cross-process lock --

  defp with_lock(h, fun) do
    with :ok <- ensure_dir(h),
         {:ok, lock, nonce} <-
           acquire(Path.join(h.dir, "lock"), System.monotonic_time(:millisecond)) do
      try do
        fun.()
      after
        release(lock, nonce)
      end
    end
  end

  defp lock_wait_ms, do: Application.get_env(:ash_a2a, :journal_lock_wait_ms, @lock_wait_ms)

  defp deadline_passed?(started),
    do: System.monotonic_time(:millisecond) - started > lock_wait_ms()

  defp poll_or_fail(lock, started, err) do
    if deadline_passed?(started) do
      {:error, err}
    else
      # SLEEP-CLASS: POLL-STEP (bounded by lock_wait_ms deadline)
      Process.sleep(2)
      acquire(lock, started)
    end
  end

  defp acquire(lock, started) do
    case File.mkdir(lock) do
      :ok ->
        nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

        case File.write(holder_path(lock), holder_body(nonce)) do
          :ok ->
            {:ok, lock, nonce}

          {:error, r} ->
            File.rm(holder_path(lock))
            File.rmdir(lock)
            {:error, {:journal_io, r}}
        end

      {:error, :eexist} ->
        if stale?(lock) do
          case steal(lock) do
            :ok -> poll_or_fail(lock, started, :journal_lock_timeout)
            {:wait, err} -> poll_or_fail(lock, started, err)
            {:error, _} = refused -> refused
          end
        else
          poll_or_fail(lock, started, :journal_lock_timeout)
        end

      {:error, r} ->
        {:error, {:journal_io, r}}
    end
  end

  defp lock_age(lock) do
    case File.stat(lock, time: :posix) do
      {:ok, %{mtime: m}} -> {:ok, System.os_time(:second) - m}
      _ -> :error
    end
  end

  defp stale?(lock) do
    case lock_age(lock) do
      {:ok, age} -> age > @lock_stale_s
      :error -> false
    end
  end

  # Holder record inside the lock dir (v2):
  # "v2\n<os pid>\n<host>\n<nonce>\n<process start time or ->\n".
  # v1 (no start time) is still read.
  defp holder_path(lock), do: Path.join(lock, "holder")

  defp holder_body(nonce) do
    start =
      case proc_start(System.pid()) do
        {:ok, s} -> String.replace(s, "\n", " ")
        :error -> "-"
      end

    "v2\n#{System.pid()}\n#{host()}\n#{nonce}\n#{start}\n"
  end

  defp host do
    {:ok, h} = :inet.gethostname()
    List.to_string(h)
  end

  defp proc_start(pid) do
    case System.find_executable("ps") do
      nil ->
        :error

      ps when is_binary(ps) ->
        case System.cmd(ps, ["-o", "lstart=", "-p", pid], stderr_to_stdout: true) do
          {out, 0} ->
            case String.trim(out) do
              "" -> :error
              s -> {:ok, s}
            end

          {_out, status} when is_integer(status) ->
            :error
        end
    end
  rescue
    ErlangError -> :error
  end

  defp parse_pid(s) do
    case Integer.parse(s) do
      {n, ""} when n > 0 -> {:ok, Integer.to_string(n)}
      _ -> :error
    end
  end

  defp read_holder(lock) do
    case File.read(holder_path(lock)) do
      {:ok, body} -> parse_holder(String.split(body, "\n"))
      _ -> :unknown
    end
  end

  defp parse_holder(["v2", pid, host, nonce, start | _]) do
    case parse_pid(pid) do
      {:ok, pid} ->
        {:ok,
         %{pid: pid, host: host, nonce: nonce, start: if(start in ["", "-"], do: nil, else: start)}}

      :error ->
        :unknown
    end
  end

  defp parse_holder(["v1", pid, host, nonce | _]) do
    case parse_pid(pid) do
      {:ok, pid} -> {:ok, %{pid: pid, host: host, nonce: nonce, start: nil}}
      :error -> :unknown
    end
  end

  defp parse_holder(_), do: :unknown

  # Only remove the lock if it is still ours (a stolen lock is not ours to free).
  defp release(lock, nonce) do
    case read_holder(lock) do
      {:ok, %{nonce: ^nonce}} ->
        File.rm(holder_path(lock))
        File.rmdir(lock)

      _ ->
        :ok
    end
  end

  # Called only after the age threshold passed. Never steals from a live or
  # other-host holder. A lock with no readable holder record (pre-holder
  # version, or mid-creation) falls back to age-only stealing: legacy
  # "unknown holder" behaviour kept for backward compatibility.
  # Returns :ok (reaped, retry), {:wait, err} (live/unverifiable holder or a
  # steal race: poll until the lock deadline) or {:error, err} (fail closed).
  defp steal(lock) do
    case read_holder(lock) do
      :unknown ->
        reap(lock, nil)

      {:ok, %{host: h} = holder} ->
        if h != host() do
          # Liveness is unverifiable across hosts: age-only, 10x ceiling.
          case lock_age(lock) do
            {:ok, age} when age > @lock_stale_s * 10 -> reap(lock, holder)
            _ -> {:wait, {:journal_lock_held, holder}}
          end
        else
          case holder_state(holder) do
            :dead ->
              reap(lock, holder)

            :alive ->
              {:wait, {:journal_lock_held, holder}}

            :unverifiable ->
              # Age-only with an absolute ceiling of 10x the stale threshold.
              case lock_age(lock) do
                {:ok, age} when age > @lock_stale_s * 10 -> reap(lock, holder)
                _ -> {:wait, {:journal_lock_held, holder}}
              end
          end
        end
    end
  end

  @doc false
  # Test seam: reap `lock` judging `judged` (holder map with :nonce, or nil).
  def __reap__(lock, judged), do: reap(lock, judged)

  # Atomic rename elects one reaper; re-check the reaped dir still carries the
  # holder judged dead (or, holder-less, is still stale), else put it back.
  # The lock path is empty between the two renames, so a failed restore fails
  # closed and the grave is never deleted unless verified stale.
  #
  # A reap-guard dir (`lock.reap`, mkdir-elected) serialises reapers, so only
  # one reaper at a time can judge+rename. Under the guard the judgement is
  # re-verified against the live lock before renaming (a lock re-acquired by
  # another process after the judgement is never touched), and after the
  # rename against the grave. Restore claims the lock path with mkdir first:
  # if another process took the path in the gap the grave is kept and the
  # caller waits.
  defp reap(lock, judged) do
    guard = lock <> ".reap"

    case File.mkdir(guard) do
      :ok ->
        try do
          reap_guarded(lock, judged)
        after
          File.rmdir(guard)
        end

      {:error, :eexist} ->
        # A crashed reaper leaves a stale guard: clear it, then wait/retry.
        case lock_age(guard) do
          {:ok, age} when age > @lock_stale_s -> File.rmdir(guard)
          _ -> :ok
        end

        {:wait, {:journal_lock_held, :reap_in_progress}}

      {:error, :enoent} ->
        :ok

      {:error, r} ->
        {:wait, {:journal_io, r}}
    end
  end

  defp still_judged?(path, judged) do
    case {judged, read_holder(path)} do
      {nil, :unknown} -> stale?(path)
      # Same holder judged dead, but a fresh mtime means a new acquirer
      # wrote into the path: never delete it (matches durable_file.ex).
      {%{nonce: n}, {:ok, %{nonce: n}}} -> stale?(path)
      _ -> false
    end
  end

  defp reap_guarded(lock, judged) do
    grave = lock <> ".stale." <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    cond do
      not File.exists?(lock) ->
        # someone else reaped or released it first; retry acquisition
        :ok

      not still_judged?(lock, judged) ->
        {:wait, {:journal_lock_held, :changed_during_steal}}

      true ->
        case File.rename(lock, grave) do
          :ok ->
            if still_judged?(grave, judged) do
              File.rm_rf(grave)
              :ok
            else
              restore_grave(lock, grave)
            end

          {:error, :enoent} ->
            :ok

          {:error, r} ->
            # persistent failure: wait out the lock deadline, then typed error
            {:wait, {:journal_io, r}}
        end
    end
  end

  defp restore_grave(lock, grave) do
    case File.mkdir(lock) do
      :ok ->
        # Our empty placeholder is replaced atomically by the grave.
        case File.rename(grave, lock) do
          :ok ->
            {:wait, {:journal_lock_held, :changed_during_steal}}

          {:error, r} ->
            File.rmdir(lock)
            {:error, {:journal_lock_restore_failed, r, grave}}
        end

      {:error, _} ->
        # Another process took the path in the gap: it owns the lock now.
        # Keep the grave (never delete an unverified holder) and wait.
        {:wait, {:journal_lock_held, :changed_during_steal}}
    end
  end

  defp holder_state(%{pid: pid, start: start}) do
    case System.find_executable("kill") do
      nil ->
        :unverifiable

      kill when is_binary(kill) ->
        case run_kill(kill, pid) do
          {out, status} ->
            cond do
              status == 0 -> verify_start(pid, start)
              String.contains?(out, "No such process") -> :dead
              # EPERM: exists under another user.
              String.contains?(out, "not permitted") -> verify_start(pid, start)
              true -> :unverifiable
            end

          :error ->
            :unverifiable
        end
    end
  end

  defp run_kill(kill, pid) do
    System.cmd(kill, ["-0", pid], stderr_to_stdout: true)
  rescue
    ErlangError -> :error
  end

  defp verify_start(_pid, nil), do: :unverifiable

  defp verify_start(pid, recorded) do
    case proc_start(pid) do
      {:ok, ^recorded} -> :alive
      # Same pid, different start time: the pid was reused, holder is dead.
      {:ok, _other} -> :dead
      :error -> :unverifiable
    end
  end
end
