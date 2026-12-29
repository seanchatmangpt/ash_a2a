# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Security.DLPFilter do
  @moduledoc """
  Inline bidirectional DLP for A2A payloads (PRD FR-02.1 / FR-02.2).

  Walks inbound task parameters and outbound results, detects sensitive
  spans, and replaces each with a deterministic, reversible pseudonym
  (`AshA2A.Security.DLP.Pseudonym`):

    * PCI-DSS PAN -- digit runs validated by Luhn (`AshA2A.Security.DLP.Luhn`)
    * US SSN -- with invalid-area rejection (000/666/9xx areas, 00 group, 0000 serial)
    * high-entropy API keys -- Shannon entropy scoring (`AshA2A.Security.DLP.Entropy`)
    * PHI entities -- configurable pattern set (defaults: MRN, patient/member id)

  ## API

      {redacted, findings} = AshA2A.Security.DLPFilter.redact(payload, key: key)
      restored = AshA2A.Security.DLPFilter.restore(redacted, key: key)

  `findings` entries are `%{type: :pan | :ssn | :api_key | :phi, token: token,
  span: {offset, length}}` (plus `:pattern` for PHI) and never carry the
  matched plaintext, so they are safe to keep, count, or emit.

  ## Wire integration (FR-02.1)

  `AshA2A.Security.DLPFilter.Plug` wraps any inner transport plug and
  redacts both directions: the JSON-RPC `params` of the request body and the
  JSON response body. Wiring point once lane V4-14's pipeline chain lands:
  its step 4 (after `AuthZEN.DecisionGate`, before `FinOps.BudgetCeiling`)
  should call `redact/2` on inbound `params` and outbound results; until
  then the plug is the integration surface:

      forward "/a2a", AshA2A.Security.DLPFilter.Plug,
        inner: AshA2A.A2ATransport.Plug,
        agent: MyAgent,
        dlp: [key: Application.fetch_env!(:ash_a2a, ...)]

  ## Configuration

      config :ash_a2a, AshA2A.Security.DLPFilter,
        key: <at least 16 bytes of secret>,       # never logged
        entropy_floor: 3.5,                        # bits/char for API keys
        phi_patterns: [%{id: :mrn, pattern: ~r/.../}, ...],  # or regex strings
        enabled: true

  `:key` falls back to an ephemeral per-VM key (generated once, cached in
  `:persistent_term`, a warning is logged once -- the key itself is never
  logged); ephemeral-key pseudonyms are stable within the VM lifetime only.

  Redaction is idempotent: the filter never re-tokenizes its own `dlt1_`
  tokens, so a tokenized payload can be re-inspected safely.

  Telemetry: `[:ash_a2a, :security, :dlp]` with `%{duration_ns, findings}` (native-unit monotonic delta)
  measurements and `%{types}` count metadata (no plaintext, no keys).
  """

  alias AshA2A.Security.DLP.{Entropy, Luhn, Pseudonym}

  require Logger

  @typedoc "A detection/redaction finding (no plaintext)."
  @type finding :: %{
          required(:type) => :pan | :ssn | :api_key | :phi,
          required(:token) => String.t(),
          required(:span) => {non_neg_integer, pos_integer},
          optional(:pattern) => atom | String.t()
        }

  @default_entropy_floor 3.5

  @default_phi_patterns [
    %{id: :mrn, pattern: ~r/(?i)\bMRN[:#\s]*[A-Z0-9][A-Z0-9-]{5,}/},
    %{
      id: :patient_id,
      pattern: ~r/(?i)\b(?:patient|member)[\s_-]*(?:id|no|number)[:#\s]*[A-Z0-9][A-Z0-9-]{5,}/
    }
  ]

  @pan ~r/(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)/
  @ssn ~r/(?<![\d-])(?!000|666|9\d\d)\d{3}-\d{2}-\d{4}(?![\d-])/
  @entropy_candidate ~r/[A-Za-z0-9][A-Za-z0-9_\-+=\/]{19,}/
  @token_scan ~r/dlt1_[A-Za-z0-9_\-]+/
  @opaque_structs [Date, Time, DateTime, NaiveDateTime, Regex]

  @doc """
  Redacts every sensitive span in `term` (map/list/tuple/binary tree).

  Returns `{redacted_term, findings}`. Map keys are structural and are not
  redacted; only values are inspected.
  """
  @spec redact(term, keyword) :: {term, [finding]}
  def redact(term, opts \\ []) do
    cfg = config(opts)

    if cfg.enabled do
      started = System.monotonic_time()
      {term, nested} = walk_redact(term, cfg, [])
      findings = List.flatten(nested)
      duration = System.monotonic_time() - started

      :telemetry.execute(
        [:ash_a2a, :security, :dlp],
        %{duration_ns: duration, findings: length(findings)},
        %{types: type_counts(findings)}
      )

      {term, findings}
    else
      {term, []}
    end
  end

  @doc """
  Redacts a single binary. Returns `{redacted, findings}`.
  """
  @spec redact_string(term, keyword) :: {term, [finding]}
  def redact_string(value, opts \\ [])

  def redact_string(binary, opts) when is_binary(binary) do
    cfg = config(opts)

    if cfg.enabled do
      redact_binary(binary, cfg)
    else
      {binary, []}
    end
  end

  def redact_string(other, _opts), do: {other, []}

  @doc """
  Reverses `redact/2` (and `redact_string/2`) with the same key. Tokens that
  fail authenticated decryption (wrong key) are left in place.
  """
  @spec restore(term, keyword) :: term
  def restore(term, opts \\ []) do
    cfg = config(opts)
    if cfg.enabled, do: walk_restore(term, cfg), else: term
  end

  @doc """
  Reverses a single redacted binary with the key from `opts`.
  """
  @spec restore_string(term, keyword) :: term
  def restore_string(value, opts \\ [])

  def restore_string(binary, opts) when is_binary(binary) do
    cfg = config(opts)
    if cfg.enabled, do: restore_binary(binary, cfg), else: binary
  end

  def restore_string(other, _opts), do: other

  @doc """
  The default PHI pattern set (MRN, patient/member id).
  """
  @spec default_phi_patterns() :: list
  def default_phi_patterns, do: @default_phi_patterns

  # -- redaction ------------------------------------------------------------

  defp walk_redact(binary, cfg, findings) when is_binary(binary) do
    {redacted, found} = redact_binary(binary, cfg)
    {redacted, [found | findings]}
  end

  defp walk_redact(%mod{} = s, _cfg, findings) when is_struct(s) and mod in @opaque_structs,
    do: {s, findings}

  defp walk_redact(%mod{} = s, cfg, findings) when is_struct(s) do
    {fields, findings} = walk_redact(Map.from_struct(s), cfg, findings)
    {struct(mod, fields), findings}
  end

  defp walk_redact(map, cfg, findings) when is_map(map) do
    {entries, findings} =
      Enum.reduce(map, {[], findings}, fn {k, v}, {acc, fs} ->
        {v, fs} = walk_redact(v, cfg, fs)
        {[{k, v} | acc], fs}
      end)

    {Map.new(entries), findings}
  end

  defp walk_redact(list, cfg, findings) when is_list(list) do
    {list, findings} =
      list
      |> Enum.reverse()
      |> Enum.reduce({[], findings}, fn item, {acc, fs} ->
        {item, fs} = walk_redact(item, cfg, fs)
        {[item | acc], fs}
      end)

    {list, findings}
  end

  defp walk_redact(tuple, cfg, findings) when is_tuple(tuple) do
    {values, findings} = walk_redact(Tuple.to_list(tuple), cfg, findings)
    {List.to_tuple(values), findings}
  end

  defp walk_redact(other, _cfg, findings), do: {other, findings}

  defp redact_binary(binary, cfg) do
    case spans(binary, cfg) do
      {:error, _reason} ->
        # Fail closed: never emit unscanned plaintext.
        {"[dlp_scan_failed]",
         [%{type: :phi, token: "", span: {0, max(byte_size(binary), 1)}, pattern: :scan_failed}]}

      {:ok, []} ->
        {binary, []}

      {:ok, spans} ->
        {rev_parts, rev_findings, offset} =
          Enum.reduce(spans, {[], [], 0}, fn finding, {parts, fs, off} ->
            {start, len} = finding.span
            plain = binary_part(binary, start, len)
            token = Pseudonym.token(plain, finding.type, cfg.key, Map.get(finding, :pattern, ""))
            finding = Map.put(finding, :token, token)

            chunk = if start == off, do: "", else: binary_part(binary, off, start - off)

            {
              [token, chunk | parts],
              [finding | fs],
              start + len
            }
          end)

        tail = binary_part(binary, offset, byte_size(binary) - offset)

        redacted = IO.iodata_to_binary(Enum.reverse([tail | rev_parts]))
        findings = Enum.reverse(rev_findings)

        {redacted, findings}
    end
  end

  # -- restoration ----------------------------------------------------------

  defp walk_restore(binary, cfg) when is_binary(binary), do: restore_binary(binary, cfg)

  defp walk_restore(%mod{} = s, _cfg) when is_struct(s) and mod in @opaque_structs, do: s

  defp walk_restore(%mod{} = s, cfg) when is_struct(s) do
    fields = walk_restore(Map.from_struct(s), cfg)
    struct(mod, fields)
  end

  defp walk_restore(map, cfg) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, walk_restore(v, cfg)} end)

  defp walk_restore(list, cfg) when is_list(list),
    do: for(item <- list, do: walk_restore(item, cfg))

  defp walk_restore(tuple, cfg) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&walk_restore(&1, cfg)) |> List.to_tuple()

  defp walk_restore(other, _cfg), do: other

  defp restore_binary(binary, cfg) do
    matches =
      @token_scan
      |> Regex.scan(binary, return: :index)
      |> List.flatten()
      |> Enum.sort_by(fn {start, _} -> start end)

    {rev_parts, offset} =
      Enum.reduce(matches, {[], 0}, fn {start, len}, {parts, off} ->
        token = binary_part(binary, start, len)

        case Pseudonym.reveal(token, cfg.key) do
          {:ok, plain, _type} ->
            chunk = if start == off, do: "", else: binary_part(binary, off, start - off)
            {[plain, chunk | parts], start + len}

          :error ->
            {parts, off}
        end
      end)

    if offset == 0 do
      binary
    else
      tail = binary_part(binary, offset, byte_size(binary) - offset)
      IO.iodata_to_binary(Enum.reverse([tail | rev_parts]))
    end
  end

  # -- detection ------------------------------------------------------------

  # Inspection is chunked: payloads larger than one chunk are partitioned
  # into owned windows (+ an overlap tail so a match is only ever missed if
  # a single sensitive run exceeds @chunk_overlap bytes) and scanned in
  # parallel across schedulers. This is what keeps FR-02's <= 2.5ms/64KB
  # budget: per-chunk scan cost is bounded and scales out with cores.
  @chunk_size 4096
  @chunk_overlap 1024

  defp spans(binary, cfg) do
    ranges = chunk_ranges(byte_size(binary))
    size = byte_size(binary)

    results =
      if ranges == [{0, size}] do
        Enum.map(ranges, &safe_scan(binary, &1, cfg, size))
      else
        ranges
        |> Task.async_stream(&safe_scan(binary, &1, cfg, size),
          max_concurrency: System.schedulers_online(),
          timeout: 30_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.map(fn
          {:ok, result} -> result
          {:exit, reason} -> {:error, {:exit, reason}}
        end)
      end

    case Enum.find(results, &match?({:error, _}, &1)) do
      {:error, reason} ->
        {:error, reason}

      nil ->
        {pans, ssns, phis, keys} =
          Enum.reduce(results, {[], [], [], []}, fn {p, s, ph, k}, {ap, as, aph, ak} ->
            {ap ++ p, as ++ s, aph ++ ph, ak ++ k}
          end)

        {:ok,
         [pans, ssns, phis, keys]
         |> claim_non_overlapping()
         |> coalesce()}
    end
  end

  defp safe_scan(binary, range, cfg, size) do
    scan_chunk(binary, range, cfg, size)
  rescue
    e -> {:error, {:raised, e.__struct__}}
  end

  # Sorts spans and merges any that overlap (chunk-window overlap can yield
  # overlapping spans of one detector type), so redaction offsets are monotone.
  defp coalesce(spans) do
    spans
    |> Enum.sort_by(fn %{span: {start, len}} -> {start, -len} end)
    |> Enum.reduce([], fn
      finding, [] ->
        [finding]

      %{span: {start, len}}, [%{span: {pstart, plen}} = prev | rest] when start < pstart + plen ->
        merged_end = max(pstart + plen, start + len)
        [%{prev | span: {pstart, merged_end - pstart}} | rest]

      finding, acc ->
        [finding | acc]
    end)
    |> Enum.reverse()
  end

  defp chunk_ranges(size) when size <= @chunk_size, do: [{0, size}]

  defp chunk_ranges(size) do
    for start <- 0..(size - 1)//@chunk_size do
      owned_end = min(start + @chunk_size, size)
      {start, min(owned_end + @chunk_overlap, size) - start}
    end
  end

  defp scan_chunk(binary, {offset, scan_len}, cfg, size) do
    text = binary_part(binary, offset, scan_len)
    owned_end = min(offset + @chunk_size, size)

    local =
      [
        pan_spans(text),
        ssn_spans(text),
        phi_spans(text, cfg.phi_patterns),
        api_key_spans(text, cfg.entropy_floor)
      ]

    kept =
      local
      |> claim_non_overlapping()
      |> Enum.filter(fn %{span: {start, _}} -> offset + start < owned_end end)
      |> Enum.map(fn %{span: {start, len}} = finding ->
        %{finding | span: {offset + start, len}}
      end)

    {
      Enum.filter(kept, &(&1.type == :pan)),
      Enum.filter(kept, &(&1.type == :ssn)),
      Enum.filter(kept, &(&1.type == :phi)),
      Enum.filter(kept, &(&1.type == :api_key))
    }
  end

  defp pan_spans(binary) do
    @pan
    |> Regex.scan(binary, return: :index)
    |> List.flatten()
    |> Enum.flat_map(fn {start, len} ->
      matched = binary_part(binary, start, len)
      digits = String.replace(matched, [" ", "-"], "")

      if byte_size(digits) in 13..19 and Luhn.valid?(digits) do
        [%{type: :pan, span: {start, len}}]
      else
        []
      end
    end)
  end

  defp ssn_spans(binary) do
    @ssn
    |> Regex.scan(binary, return: :index)
    |> List.flatten()
    |> Enum.map(&%{type: :ssn, span: &1})
  end

  defp phi_spans(binary, patterns) do
    Enum.flat_map(patterns, fn %{id: id, pattern: pattern} ->
      pattern
      |> Regex.scan(binary, return: :index)
      |> List.flatten()
      |> Enum.map(&%{type: :phi, span: &1, pattern: id})
    end)
  end

  defp api_key_spans(binary, entropy_floor) do
    @entropy_candidate
    |> Regex.scan(binary, return: :index)
    |> List.flatten()
    |> Enum.filter(fn {start, len} ->
      Entropy.secret?(binary_part(binary, start, len), entropy_floor)
    end)
    |> Enum.map(&%{type: :api_key, span: &1})
  end

  # Detector priority is list order: PAN > SSN > PHI > API key, so a digit
  # run claimed as a PAN is never double-claimed as something else.
  # On partial overlap (neither encloses the other), expand the kept span to
  # the union so no leading or trailing secret bytes escape redaction.
  defp claim_non_overlapping([first | rest]) do
    Enum.reduce(rest, first, fn spans, kept ->
      {surviving, rev_new} =
        Enum.reduce(spans, {kept, []}, fn %{span: b} = candidate, {acc_kept, acc_new} ->
          if Enum.any?(acc_kept, fn %{span: a} ->
               spans_overlap?(a, b) and not strictly_encloses?(b, a)
             end) do
            updated_kept =
              acc_kept
              |> Enum.reject(fn %{span: a} -> strictly_encloses?(b, a) end)
              |> Enum.map(fn %{span: a} = existing ->
                if partial_overlap?(a, b) do
                  %{existing | span: union_span(a, b)}
                else
                  existing
                end
              end)

            {updated_kept, acc_new}
          else
            remaining_kept =
              Enum.reject(acc_kept, fn %{span: a} -> strictly_encloses?(b, a) end)

            {remaining_kept, [candidate | acc_new]}
          end
        end)

      surviving ++ Enum.reverse(rev_new)
    end)
  end

  defp spans_overlap?({a_start, a_len}, {b_start, b_len}) do
    b_start < a_start + a_len and a_start < b_start + b_len
  end

  defp strictly_encloses?({b_start, b_len}, {a_start, a_len}) do
    encloses?({b_start, b_len}, {a_start, a_len}) and b_len > a_len
  end

  defp encloses?({outer_start, outer_len}, {inner_start, inner_len}) do
    outer_start <= inner_start and inner_start + inner_len <= outer_start + outer_len
  end

  defp partial_overlap?(a, b) do
    spans_overlap?(a, b) and not encloses?(a, b) and not encloses?(b, a)
  end

  defp union_span({a_start, a_len}, {b_start, b_len}) do
    start = min(a_start, b_start)
    finish = max(a_start + a_len, b_start + b_len)
    {start, finish - start}
  end

  defp type_counts(findings) do
    findings
    |> Enum.frequencies_by(& &1.type)
  end

  # -- configuration --------------------------------------------------------

  defp config(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "AshA2A.Security.DLPFilter opts must be a keyword list (got #{term_type(opts)})"
    end

    env = Application.get_env(:ash_a2a, __MODULE__, [])

    unless Keyword.keyword?(env) do
      raise ArgumentError,
            "AshA2A.Security.DLPFilter application env must be a keyword list (got #{term_type(env)})"
    end

    enabled = Keyword.get(opts, :enabled, Keyword.get(env, :enabled, true))

    unless is_boolean(enabled) do
      raise ArgumentError,
            "AshA2A.Security.DLPFilter :enabled must be a boolean (got #{inspect(enabled)})"
    end

    raw_key =
      case Keyword.get(opts, :key) do
        nil -> Keyword.get(env, :key)
        value -> value
      end

    entropy_floor =
      Keyword.get(
        opts,
        :entropy_floor,
        Keyword.get(env, :entropy_floor, @default_entropy_floor)
      )

    unless is_number(entropy_floor) and entropy_floor > 0 and entropy_floor <= 8.0 do
      raise ArgumentError,
            "AshA2A.Security.DLPFilter :entropy_floor must be a number in (0, 8.0] (got #{inspect(entropy_floor)})"
    end

    %{
      enabled: enabled,
      key: key(raw_key),
      entropy_floor: entropy_floor,
      phi_patterns:
        compile_phi(
          Keyword.get(opts, :phi_patterns, Keyword.get(env, :phi_patterns, @default_phi_patterns))
        )
    }
  end

  defp key(nil) do
    case :persistent_term.get({__MODULE__, :ephemeral_key}, :missing) do
      :missing ->
        generated = :crypto.strong_rand_bytes(32)
        :persistent_term.put({__MODULE__, :ephemeral_key}, generated)

        Logger.warning(
          "AshA2A.Security.DLPFilter: no :key configured; using an ephemeral per-VM key " <>
            "(pseudonyms reset on restart). The key itself is never logged."
        )

        generated

      generated ->
        generated
    end
  end

  defp key(key) when is_binary(key) and byte_size(key) >= 16, do: key

  defp key(key) when is_binary(key) do
    raise ArgumentError,
          "AshA2A.Security.DLPFilter :key must be at least 16 bytes (got #{byte_size(key)})"
  end

  defp key(key) do
    raise ArgumentError, "AshA2A.Security.DLPFilter :key must be a binary (got #{term_type(key)})"
  end

  defp term_type(term) when is_boolean(term), do: "boolean"
  defp term_type(nil), do: "nil"
  defp term_type(term) when is_atom(term), do: "atom"
  defp term_type(term) when is_binary(term), do: "binary"
  defp term_type(term) when is_bitstring(term), do: "bitstring"
  defp term_type(term) when is_integer(term), do: "integer"
  defp term_type(term) when is_float(term), do: "float"
  defp term_type(term) when is_list(term), do: "list"
  defp term_type(term) when is_struct(term), do: "struct"
  defp term_type(term) when is_map(term), do: "map"
  defp term_type(term) when is_tuple(term), do: "tuple"
  defp term_type(term) when is_function(term), do: "function"
  defp term_type(term) when is_pid(term), do: "pid"
  defp term_type(term) when is_port(term), do: "port"
  defp term_type(term) when is_reference(term), do: "reference"
  defp term_type(_term), do: "term"

  defp compile_phi(patterns) when not is_list(patterns) do
    raise ArgumentError,
          "AshA2A.Security.DLPFilter :phi_patterns must be a list (got #{inspect(patterns)})"
  end

  defp compile_phi(patterns) do
    cache_key =
      {__MODULE__, :phi, :crypto.hash(:sha512, :erlang.term_to_binary(patterns, [:deterministic]))}

    case :persistent_term.get(cache_key, :missing) do
      :missing ->
        compiled = do_compile_phi(patterns)
        :persistent_term.put(cache_key, compiled)
        compiled

      compiled ->
        compiled
    end
  end

  defp do_compile_phi(patterns) do
    Enum.map(patterns, fn
      %{id: id, pattern: %Regex{} = pattern} ->
        %{id: id, pattern: pattern}

      %{id: id, pattern: source} when is_binary(source) ->
        case Regex.compile(source) do
          {:ok, compiled} -> %{id: id, pattern: compiled}
          {:error, reason} -> raise ArgumentError, "invalid PHI pattern #{inspect(id)}: #{reason}"
        end

      other ->
        raise ArgumentError,
              "PHI patterns must be %{id: term, pattern: Regex | String.t()} (got #{inspect(other)})"
    end)
  end
end
