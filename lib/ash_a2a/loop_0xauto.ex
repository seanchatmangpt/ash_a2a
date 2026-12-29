# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Loop0xAuto do
  @moduledoc """
  Fail-closed `LOOP-0xAUTO` v26.12.19 ingress guard and receipt-chain verifier.

  Pure Elixir + Erlang `:crypto` with zero external dependencies. Mirrors the
  canonical `graphlaw` state machine (`src/autonomic_loop.rs`) and contract
  schema (`contracts/loop-0xauto-v26.12.19.schema.json`):

    * Eight lifecycle states: `:sense`, `:ingest`, `:validate`, `:mutate`,
      `:verify`, `:commit`, `:rollback`, `:refused`.
    * Hard single-WIP trunk discipline: `wip_ceiling/0 == 1`, `wip_active in 0..1`.
    * Strict `(epoch, seq)` monotonicity across consecutive receipts.
    * Bounded `:verify -> :mutate` replan depth when `:max_replan_depth` is set.
    * Domain-separated full 64-byte SHA-512 digest chaining with
      `last_committed_digest` restoration on `:rollback -> :sense`.
    * Constant-time 64-byte digest comparison via `:crypto.hash_equals/2`.
    * Typed `{:error, atom()}` refusals with catch-all `:invalid_input`.
  """

  @protocol "LOOP-0xAUTO"
  @schema_version "v26.12.19"
  @digest_domain "LOOP-0xAUTO\0v26.12.19\0"
  @wip_ceiling 1
  @u64_max 0xFFFF_FFFF_FFFF_FFFF
  @u32_max 0xFFFF_FFFF
  @zero_digest <<0::512>>
  @zero_digest_hex String.duplicate("0", 128)

  @states [:sense, :ingest, :validate, :mutate, :verify, :commit, :rollback, :refused]

  @type state ::
          :sense
          | :ingest
          | :validate
          | :mutate
          | :verify
          | :commit
          | :rollback
          | :refused

  @type error_reason ::
          :illegal_transition
          | :epoch_regression
          | :wip_ceiling_exceeded
          | :replan_depth_exceeded
          | :digest_mismatch
          | :chain_broken
          | :invalid_input

  @type digest_input :: <<_::512>> | binary()

  @type receipt :: %{
          optional(atom() | binary()) => term()
        }

  @doc "Canonical protocol identifier (`\"LOOP-0xAUTO\"`)."
  @spec protocol() :: binary()
  def protocol, do: @protocol

  @doc "Canonical contract version identifier (`\"v26.12.19\"`)."
  @spec schema_version() :: binary()
  def schema_version, do: @schema_version

  @doc "Digest domain separation prefix (`\"LOOP-0xAUTO\\0v26.12.19\\0\"`)."
  @spec digest_domain() :: binary()
  def digest_domain, do: @digest_domain

  @doc "Hard trunk WIP ceiling under `LOOP-0xAUTO` v26.12.19 (always `1`)."
  @spec wip_ceiling() :: 1
  def wip_ceiling, do: @wip_ceiling

  @doc "Canonical list of the eight `LOOP-0xAUTO` lifecycle states."
  @spec states() :: [state(), ...]
  def states, do: @states

  @doc "Zero 64-byte genesis digest anchor."
  @spec zero_digest() :: <<_::512>>
  def zero_digest, do: @zero_digest

  @doc "Zero 128-character lowercase hex genesis digest anchor."
  @spec zero_digest_hex() :: binary()
  def zero_digest_hex, do: @zero_digest_hex

  @doc """
  Returns `true` if `from -> to` is permitted by the `LOOP-0xAUTO` v26.12.19
  transition table. Accepts canonical state atoms or lowercase state strings.
  Any unknown or malformed input returns `false`.
  """
  @spec legal_transition?(term(), term()) :: boolean()
  def legal_transition?(from, to) do
    case {normalize_state(from), normalize_state(to)} do
      {{:ok, f}, {:ok, t}} -> transition_allowed?(f, t)
      _ -> false
    end
  end

  defp transition_allowed?(:sense, to) when to in [:ingest, :refused], do: true
  defp transition_allowed?(:ingest, to) when to in [:validate, :rollback, :refused], do: true
  defp transition_allowed?(:validate, to) when to in [:mutate, :rollback, :refused], do: true
  defp transition_allowed?(:mutate, to) when to in [:verify, :rollback, :refused], do: true

  defp transition_allowed?(:verify, to) when to in [:commit, :rollback, :mutate, :refused],
    do: true

  defp transition_allowed?(from, :sense) when from in [:commit, :rollback, :refused], do: true
  defp transition_allowed?(_, _), do: false

  @doc """
  Computes the canonical full 64-byte SHA-512 receipt digest encoded as a
  128-character lowercase hex string.

  The preimage follows `graphlaw/src/autonomic_loop.rs::LoopReceipt::compute_digest`
  with full 64-byte `prev_digest` and full 64-byte SHA-512 output:

      digest_domain
      <> epoch::little-u64
      <> seq::little-u64
      <> state_str
      <> <<0>>
      <> prev_digest::64-bytes
      <> replan_depth::little-u32
      <> wip_active::little-u64
      <> byte_size(payload)::little-u64
      <> payload

  Returns `{:ok, hex128}` or `{:error, :invalid_input}`.
  """
  @spec compute_digest(term(), term()) :: {:ok, binary()} | {:error, :invalid_input}
  def compute_digest(receipt, payload) do
    with {:ok, raw} <- compute_digest_raw(receipt, payload) do
      {:ok, Base.encode16(raw, case: :lower)}
    end
  end

  @doc """
  Computes the canonical 64-byte raw SHA-512 receipt digest.
  Returns `{:ok, <<_::512>>}` or `{:error, :invalid_input}`.
  """
  @spec compute_digest_raw(term(), term()) :: {:ok, <<_::512>>} | {:error, :invalid_input}
  def compute_digest_raw(receipt, payload) when is_map(receipt) and is_binary(payload) do
    with {:ok, epoch} <- fetch_u64(receipt, :epoch, "epoch"),
         {:ok, seq} <- fetch_u64(receipt, :seq, "seq"),
         {:ok, state} <- fetch_state(receipt),
         {:ok, prev_digest} <- fetch_digest(receipt, :prev_digest, "prev_digest"),
         {:ok, replan_depth} <- fetch_u32(receipt, :replan_depth, "replan_depth"),
         {:ok, wip_active} <- fetch_u64(receipt, :wip_active, "wip_active") do
      state_str = Atom.to_string(state)
      payload_len = byte_size(payload)

      preimage = [
        @digest_domain,
        <<epoch::little-unsigned-integer-size(64)>>,
        <<seq::little-unsigned-integer-size(64)>>,
        state_str,
        <<0>>,
        prev_digest,
        <<replan_depth::little-unsigned-integer-size(32)>>,
        <<wip_active::little-unsigned-integer-size(64)>>,
        <<payload_len::little-unsigned-integer-size(64)>>,
        payload
      ]

      <<digest::binary-size(64)>> = :crypto.hash(:sha512, preimage)
      {:ok, digest}
    end
  end

  def compute_digest_raw(_, _), do: {:error, :invalid_input}

  @doc """
  Verifies a receipt's `state_digest` against `payload` in constant time using
  `:crypto.hash_equals/2`. Returns `true` on match, `false` otherwise.
  """
  @spec verify_digest?(term(), term()) :: boolean()
  def verify_digest?(receipt, payload) when is_map(receipt) and is_binary(payload) do
    with {:ok, expected} <- compute_digest_raw(receipt, payload),
         {:ok, actual} <- fetch_digest(receipt, :state_digest, "state_digest") do
      ct_eq(actual, expected)
    else
      {:error, :invalid_input} -> false
    end
  end

  def verify_digest?(_, _), do: false

  @doc """
  Verifies structural and cryptographic integrity of an ordered `LoopReceipt`
  chain.

  Options (`keyword()` or `map()`):

    * `:max_replan_depth` — optional non-negative integer (`0..u32_max`). When
      provided, rejects any receipt whose `replan_depth` exceeds it and any
      `:verify -> :mutate` transition that fails to stay within bounds.
    * `:genesis_digest` — optional 64-byte binary or 128-char lowercase hex
      string that must match `hd(receipts).prev_digest` (constant-time).
    * `:head_digest` — optional 64-byte binary or 128-char lowercase hex string
      that must match `List.last(receipts).state_digest` (constant-time).
    * `:payloads` — optional list of binaries (same length as `receipts`). When
      provided, each receipt's `state_digest` is recomputed and compared in
      constant time via `:crypto.hash_equals/2`.
    * `:allow_empty` — boolean (default `true`). When `false`, `[]` returns
      `{:error, :invalid_input}`.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec verify_chain(term(), term()) :: :ok | {:error, error_reason()}
  def verify_chain(receipts, opts \\ [])

  def verify_chain(receipts, opts) when is_list(receipts) do
    with {:ok, parsed_opts} <- parse_opts(opts) do
      do_verify_chain(receipts, parsed_opts)
    end
  end

  def verify_chain(_, _), do: {:error, :invalid_input}

  defp do_verify_chain([], %{allow_empty: true, genesis_digest: nil, head_digest: nil, payloads: nil}),
    do: :ok

  defp do_verify_chain([], %{allow_empty: true, payloads: []}), do: :ok
  defp do_verify_chain([], _opts), do: {:error, :invalid_input}

  defp do_verify_chain(receipts, %{payloads: payloads} = opts) when is_list(payloads) do
    if length(payloads) == length(receipts) do
      verify_receipts(receipts, payloads, opts)
    else
      {:error, :invalid_input}
    end
  end

  defp do_verify_chain(receipts, opts) do
    verify_receipts(receipts, nil, opts)
  end

  defp verify_receipts([first | rest], payloads, opts) do
    {first_payload, rest_payloads} = split_payloads(payloads)

    with {:ok, r0} <- parse_receipt(first),
         :ok <- check_wip_ceiling(r0.wip_active),
         :ok <- check_replan_bound(r0.replan_depth, opts.max_replan_depth),
         :ok <- check_optional_anchor(r0.prev_digest, opts.genesis_digest, :chain_broken),
         :ok <- check_payload_digest(r0, first_payload) do
      initial_committed = if r0.state == :commit, do: r0.state_digest, else: @zero_digest

      case walk_chain(rest, rest_payloads, r0, initial_committed, opts.max_replan_depth) do
        {:ok, last} ->
          check_optional_anchor(last.state_digest, opts.head_digest, :chain_broken)

        {:error, _} = err ->
          err
      end
    end
  end

  defp walk_chain([], _payloads, last, _last_committed, _max_replan), do: {:ok, last}

  defp walk_chain([curr_raw | rest], payloads, prev, last_committed, max_replan) do
    {curr_payload, rest_payloads} = split_payloads(payloads)

    with {:ok, curr} <- parse_receipt(curr_raw),
         :ok <- check_wip_ceiling(curr.wip_active),
         :ok <- check_transition(prev.state, curr.state),
         :ok <- check_monotonic(prev, curr),
         :ok <- check_replan_step(prev, curr, max_replan),
         :ok <- check_link(prev, curr, last_committed),
         :ok <- check_payload_digest(curr, curr_payload) do
      next_committed = if curr.state == :commit, do: curr.state_digest, else: last_committed
      walk_chain(rest, rest_payloads, curr, next_committed, max_replan)
    end
  end

  defp check_wip_ceiling(active) when is_integer(active) and active >= 0 and active <= @wip_ceiling,
    do: :ok

  defp check_wip_ceiling(active) when is_integer(active) and active > @wip_ceiling,
    do: {:error, :wip_ceiling_exceeded}

  defp check_wip_ceiling(_), do: {:error, :invalid_input}

  defp check_transition(from, to) do
    if transition_allowed?(from, to), do: :ok, else: {:error, :illegal_transition}
  end

  defp check_monotonic(prev, curr) do
    if curr.epoch > prev.epoch or (curr.epoch == prev.epoch and curr.seq > prev.seq) do
      :ok
    else
      {:error, :epoch_regression}
    end
  end

  defp check_replan_bound(_depth, nil), do: :ok

  defp check_replan_bound(depth, max_replan) when depth <= max_replan, do: :ok
  defp check_replan_bound(_depth, _max_replan), do: {:error, :replan_depth_exceeded}

  defp check_replan_step(_prev, _curr, nil), do: :ok

  defp check_replan_step(%{state: :verify, replan_depth: prev_depth}, %{state: :mutate, replan_depth: curr_depth}, max_replan) do
    cond do
      curr_depth > max_replan -> {:error, :replan_depth_exceeded}
      prev_depth + 1 > max_replan -> {:error, :replan_depth_exceeded}
      true -> :ok
    end
  end

  defp check_replan_step(_prev, %{replan_depth: curr_depth}, max_replan),
    do: check_replan_bound(curr_depth, max_replan)

  defp check_link(prev, curr, last_committed) do
    expected_prev =
      if prev.state == :rollback and curr.state == :sense do
        last_committed
      else
        prev.state_digest
      end

    if ct_eq(curr.prev_digest, expected_prev) do
      :ok
    else
      {:error, :chain_broken}
    end
  end

  defp check_optional_anchor(_actual, nil, _err), do: :ok

  defp check_optional_anchor(actual, expected, err) do
    if ct_eq(actual, expected), do: :ok, else: {:error, err}
  end

  defp check_payload_digest(_receipt, nil), do: :ok

  defp check_payload_digest(receipt, payload) when is_binary(payload) do
    case compute_digest_raw(receipt.raw, payload) do
      {:ok, expected} ->
        if ct_eq(receipt.state_digest, expected) do
          :ok
        else
          {:error, :digest_mismatch}
        end

      {:error, _} = err ->
        err
    end
  end

  defp check_payload_digest(_receipt, _payload), do: {:error, :invalid_input}

  defp split_payloads(nil), do: {nil, nil}
  defp split_payloads([p | rest]), do: {p, rest}

  defp parse_receipt(receipt) when is_map(receipt) do
    with :ok <- check_optional_const(receipt, :protocol, "protocol", @protocol),
         :ok <- check_optional_const(receipt, :schema_version, "schema_version", @schema_version),
         :ok <- check_optional_wip_ceiling(receipt),
         {:ok, epoch} <- fetch_u64(receipt, :epoch, "epoch"),
         {:ok, seq} <- fetch_u64(receipt, :seq, "seq"),
         {:ok, state} <- fetch_state(receipt),
         {:ok, prev_digest} <- fetch_digest(receipt, :prev_digest, "prev_digest"),
         {:ok, state_digest} <- fetch_digest(receipt, :state_digest, "state_digest"),
         {:ok, replan_depth} <- fetch_u32(receipt, :replan_depth, "replan_depth"),
         {:ok, wip_active} <- fetch_u64(receipt, :wip_active, "wip_active") do
      {:ok,
       %{
         epoch: epoch,
         seq: seq,
         state: state,
         prev_digest: prev_digest,
         state_digest: state_digest,
         replan_depth: replan_depth,
         wip_active: wip_active,
         raw: receipt
       }}
    end
  end

  defp parse_receipt(_), do: {:error, :invalid_input}

  defp parse_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      parse_opts_map(Map.new(opts))
    else
      {:error, :invalid_input}
    end
  end

  defp parse_opts(opts) when is_map(opts), do: parse_opts_map(opts)
  defp parse_opts(_), do: {:error, :invalid_input}

  defp parse_opts_map(opts) do
    with {:ok, max_replan_depth} <- parse_optional_u32(Map.get(opts, :max_replan_depth)),
         {:ok, genesis_digest} <- parse_optional_digest(Map.get(opts, :genesis_digest)),
         {:ok, head_digest} <- parse_optional_digest(Map.get(opts, :head_digest)),
         {:ok, payloads} <- parse_optional_payloads(Map.get(opts, :payloads)),
         {:ok, allow_empty} <- parse_allow_empty(Map.get(opts, :allow_empty, true)) do
      {:ok,
       %{
         max_replan_depth: max_replan_depth,
         genesis_digest: genesis_digest,
         head_digest: head_digest,
         payloads: payloads,
         allow_empty: allow_empty
       }}
    end
  end

  defp parse_optional_u32(nil), do: {:ok, nil}

  defp parse_optional_u32(v) when is_integer(v) and v >= 0 and v <= @u32_max,
    do: {:ok, v}

  defp parse_optional_u32(_), do: {:error, :invalid_input}

  defp parse_optional_digest(nil), do: {:ok, nil}
  defp parse_optional_digest(v), do: normalize_digest(v)

  defp parse_optional_payloads(nil), do: {:ok, nil}

  defp parse_optional_payloads(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: {:error, :invalid_input}
  end

  defp parse_optional_payloads(_), do: {:error, :invalid_input}

  defp parse_allow_empty(v) when is_boolean(v), do: {:ok, v}
  defp parse_allow_empty(_), do: {:error, :invalid_input}

  defp check_optional_const(map, atom_key, str_key, expected) do
    case fetch_field(map, atom_key, str_key) do
      :error -> :ok
      {:ok, ^expected} -> :ok
      {:ok, _} -> {:error, :invalid_input}
    end
  end

  defp check_optional_wip_ceiling(map) do
    case fetch_field(map, :wip_ceiling, "wip_ceiling") do
      :error -> :ok
      {:ok, @wip_ceiling} -> :ok
      {:ok, v} when is_integer(v) and v > @wip_ceiling -> {:error, :wip_ceiling_exceeded}
      {:ok, _} -> {:error, :invalid_input}
    end
  end

  defp fetch_u64(map, atom_key, str_key) do
    case fetch_field(map, atom_key, str_key) do
      {:ok, v} when is_integer(v) and v >= 0 and v <= @u64_max -> {:ok, v}
      _ -> {:error, :invalid_input}
    end
  end

  defp fetch_u32(map, atom_key, str_key) do
    case fetch_field(map, atom_key, str_key) do
      {:ok, v} when is_integer(v) and v >= 0 and v <= @u32_max -> {:ok, v}
      _ -> {:error, :invalid_input}
    end
  end

  defp fetch_state(map) do
    case fetch_field(map, :state, "state") do
      {:ok, v} -> normalize_state(v)
      :error -> {:error, :invalid_input}
    end
  end

  defp fetch_digest(map, atom_key, str_key) do
    case fetch_field(map, atom_key, str_key) do
      {:ok, v} -> normalize_digest(v)
      :error -> {:error, :invalid_input}
    end
  end

  defp fetch_field(map, atom_key, str_key) do
    case Map.fetch(map, atom_key) do
      {:ok, _} = hit -> hit
      :error -> Map.fetch(map, str_key)
    end
  end

  defp normalize_state(state) when state in @states, do: {:ok, state}
  defp normalize_state("sense"), do: {:ok, :sense}
  defp normalize_state("ingest"), do: {:ok, :ingest}
  defp normalize_state("validate"), do: {:ok, :validate}
  defp normalize_state("mutate"), do: {:ok, :mutate}
  defp normalize_state("verify"), do: {:ok, :verify}
  defp normalize_state("commit"), do: {:ok, :commit}
  defp normalize_state("rollback"), do: {:ok, :rollback}
  defp normalize_state("refused"), do: {:ok, :refused}
  defp normalize_state(_), do: {:error, :invalid_input}

  defp normalize_digest(<<digest::binary-size(64)>>), do: {:ok, digest}

  defp normalize_digest(hex) when is_binary(hex) and byte_size(hex) == 128 do
    case Base.decode16(hex, case: :lower) do
      {:ok, <<digest::binary-size(64)>>} -> {:ok, digest}
      _ -> {:error, :invalid_input}
    end
  end

  defp normalize_digest(_), do: {:error, :invalid_input}

  # Constant-time equality over fixed 64-byte digests via Erlang :crypto.
  defp ct_eq(<<a::binary-size(64)>>, <<b::binary-size(64)>>),
    do: :crypto.hash_equals(a, b)

  defp ct_eq(_, _), do: false
end
