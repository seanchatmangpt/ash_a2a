defmodule AshA2A.Quarantine.Art30Airlock do
  @moduledoc """
  Regulation (EU) 2023/2854 (Data Act) Article 30 open-export ingest through the
  `B = 1` quarantine airlock.

  A customer switching away from a data processing service is entitled, at
  request, to an export of all **exportable data** "in a structured, commonly
  used and machine-readable format" (Art. 30(5)). Exportable data is "the input
  and output data, including metadata, directly or indirectly generated, or
  cogenerated, by the customer's use of the data processing service"
  (Art. 2(38)). This module models the three export item classes named by the
  Aleph gap-closure PRD (AI prompts and uploaded documents as input data,
  outputs as output data, plus per-item metadata) and admits them one at a time
  through a single-slot (`B = 1`) airlock:

  1. envelope check — exact item key set, known `:kind`, allowed
     `:media_type`, bounded size (else `:refused_bad_envelope`, fmam-abi
     `0xE502`);
  2. seal check — every item arrives sealed with the repository digest
     primitive (`:crypto.hash(:sha256, payload)` rendered as lowercase hex);
     a missing or ill-formed seal is unsealed (`:refused_witness_invalid`,
     `0xE503`) and a seal that does not reproduce over the presented bytes is a
     tamper, also `:refused_witness_invalid`;
  3. quarantine check — the fmam-abi conjunctive six-wall admission mask
     (`0x3F`, `crates/fmam-abi/src/quarantine.rs`) must be fully admitted, and
     a seal already consumed by this airlock instance is refused as a replay
     (both `:refused_quarantine`, `0xE50A`).

  An admitted item is returned as a sealed export record and accumulated into
  the airlock state; `shadow_handoff/2` projects that state into the DFCM-T2
  shadow-reconciliation hand-off (`0x041F`, minimum Cpk `2.000` milli-units,
  zero mutated live bytes) for `ash_pplan`. Ingest admits data only: nothing
  here writes domain state or actuates (`SELECT != CONSTRUCT != DO`).

  ## Purity contract (mirrors `AshA2A.Ingress.Channel`)

  All airlock state is passed in and returned; nothing is held in a process.
  This keeps the module directly court-testable.

      state = Art30Airlock.empty_state()
      {result, state} =
        case Art30Airlock.ingest(state, item, now: now_ns) do
          {:ok, _sealed, state} -> {:ingested, state}
          {:refused, _refusal} -> {:refused, state}
        end

  `ingest/3` returns `{:ok, sealed_export, new_state}` or
  `{:refused, refusal}` where `refusal` is
  `%{code: atom, status: integer, reason: binary}`.

  ## Statute anchors (verified against the consolidated text on EUR-Lex)

  - Art. 2(38) — definition of exportable data (input + output data, including
    metadata; excludes provider/third-party IP and trade secrets).
  - Art. 25(2)(a) — switching completed within the maximum transitional period
    of 30 calendar days.
  - Art. 25(2)(d) — maximum notice period not exceeding two months.
  - Art. 25(2)(g) — minimum data retrieval period of at least 30 calendar days.
  - Art. 25(2)(h) — full erasure of exportable data and digital assets after
    the retrieval period.
  - Art. 25(4) — technical unfeasibility notified within 14 working days with
    an alternative transitional period not exceeding seven months.
  - Art. 29(1) — from 12 January 2027 no switching charges may be imposed.
  - Art. 30(5) — export of all exportable data in a structured, commonly used
    and machine-readable format.
  """

  @moduledoc since: "26.11.30"

  @refusal_codes [:refused_bad_envelope, :refused_witness_invalid, :refused_quarantine]
  @refusal_statuses %{
    refused_bad_envelope: 0xE502,
    refused_witness_invalid: 0xE503,
    refused_quarantine: 0xE50A
  }
  @export_kinds [:ai_prompt, :uploaded_document, :output]
  @allowed_media_types ["application/json", "application/xml", "text/csv"]
  @max_export_item_bytes 1_048_576
  @max_consumed_seals 256
  @seal_format ~r/\A[0-9a-f]{64}\z/
  @walls_all_6 0x3F
  @shadow_reconcile_op 0x041F
  @shadow_min_cpk_milli 2_000

  @typedoc "Typed refusal, pinned to the fmam-abi refusal codes."
  @type refusal :: %{
          required(:code) =>
            :refused_bad_envelope | :refused_witness_invalid | :refused_quarantine,
          required(:status) => 0xE502 | 0xE503 | 0xE50A,
          required(:reason) => String.t()
        }

  @typedoc "One export item handed over by the upstream `B = 1` airlock."
  @type export_item :: %{
          required(:kind) => :ai_prompt | :uploaded_document | :output,
          required(:media_type) => String.t(),
          required(:metadata) => map(),
          required(:payload) => binary(),
          required(:seal) => String.t()
        }

  @typedoc "Pure airlock state: consumed seals (bounded FIFO) and admitted records."
  @type airlock_state :: %{
          required(:consumed_seals) => [String.t()],
          required(:admitted) => [sealed_export()]
        }

  @typedoc "A sealed export record admitted by the airlock."
  @type sealed_export :: %{
          required(:kind) => atom(),
          required(:media_type) => String.t(),
          required(:byte_size) => pos_integer(),
          required(:sha256) => String.t(),
          required(:quarantined_at) => non_neg_integer(),
          required(:walls) => 0x3F,
          required(:shadow_reconcile) => %{
            required(:op) => 0x041F,
            required(:min_cpk_milli) => 2_000,
            required(:mutated_live_bytes_required) => 0,
            required(:actuation) => :none
          }
        }

  @doc """
  Seals one export item with the repository digest primitive: lowercase-hex
  SHA-256 over the payload bytes. Refuses a non-binary payload.
  """
  @doc since: "26.11.30"
  @spec seal_export_item(term()) :: {:ok, String.t()} | {:refused, refusal()}
  def seal_export_item(%{payload: payload}) when is_binary(payload) do
    {:ok, digest(payload)}
  end

  def seal_export_item(_) do
    refuse(:refused_bad_envelope, "payload must be a binary")
  end

  @doc "Empty pure airlock state."
  @spec empty_state() :: airlock_state()
  def empty_state, do: %{consumed_seals: [], admitted: []}

  @doc """
  Ingests exactly one export item through the `B = 1` airlock slot.

  Options: `:now` (nanosecond timestamp stamped on the sealed record; defaults
  to `System.system_time/1`) and `:walls` (fmam-abi six-wall admission mask;
  defaults to `0x3F` — any mask that is not the full conjunctive six walls is
  a quarantine failure).
  """
  @spec ingest(airlock_state(), term(), keyword()) ::
          {:ok, sealed_export(), airlock_state()} | {:refused, refusal()}
  def ingest(state, item, opts \\ [])

  def ingest(%{consumed_seals: consumed, admitted: admitted} = state, item, opts)
      when is_list(consumed) and is_list(admitted) and is_list(opts) do
    now = Keyword.get(opts, :now, System.system_time(:nanosecond))
    walls = Keyword.get(opts, :walls, @walls_all_6)

    with :ok <- check_envelope(item),
         {:ok, seal} <- check_seal(item),
         :ok <- check_walls(walls),
         :ok <- check_replay(consumed, seal) do
      record = %{
        kind: item.kind,
        media_type: item.media_type,
        byte_size: byte_size(item.payload),
        sha256: seal,
        quarantined_at: now,
        walls: @walls_all_6,
        shadow_reconcile: %{
          op: @shadow_reconcile_op,
          min_cpk_milli: @shadow_min_cpk_milli,
          mutated_live_bytes_required: 0,
          actuation: :none
        }
      }

      {:ok, record,
       %{state | consumed_seals: bounded(consumed, seal), admitted: [record | admitted]}}
    end
  end

  def ingest(_state, _item, _opts) do
    refuse(:refused_bad_envelope, "airlock state must come from empty_state/0")
  end

  @doc """
  Projects admitted export items into the DFCM-T2 shadow-reconciliation
  hand-off for `ash_pplan` (`0x041F`, Cpk >= 2.000, zero mutated live bytes,
  no actuation). Export payloads stay with the caller's export bundle; the
  hand-off carries the binding digests.
  """
  @spec shadow_handoff(airlock_state(), keyword()) ::
          {:ok,
           %{
             op: 0x041F,
             consumer: :ash_pplan,
             plan_state: :Art30_OpenExportIngest,
             min_cpk_milli: 2_000,
             mutated_live_bytes_required: 0,
             actuation: :none,
             items: [map()]
           }}
          | {:refused, refusal()}
  def shadow_handoff(state, opts \\ [])

  def shadow_handoff(%{admitted: admitted}, _opts) when is_list(admitted) do
    {:ok,
     %{
       op: @shadow_reconcile_op,
       consumer: :ash_pplan,
       plan_state: :Art30_OpenExportIngest,
       min_cpk_milli: @shadow_min_cpk_milli,
       mutated_live_bytes_required: 0,
       actuation: :none,
       items:
         for record <- admitted do
           %{
             kind: record.kind,
             media_type: record.media_type,
             byte_size: record.byte_size,
             sha256: record.sha256,
             quarantined_at: record.quarantined_at
           }
         end
     }}
  end

  def shadow_handoff(_state, _opts) do
    refuse(:refused_bad_envelope, "airlock state must come from empty_state/0")
  end

  # --- envelope (0xE502) -----------------------------------------------------

  defp check_envelope(
         %{kind: kind, media_type: media_type, metadata: metadata, payload: payload} = item
       )
       when map_size(item) == 5 do
    cond do
      kind not in @export_kinds ->
        refuse(:refused_bad_envelope, "unknown export kind: #{inspect(kind)}")

      media_type not in @allowed_media_types ->
        refuse(
          :refused_bad_envelope,
          "media_type not a structured, commonly used machine-readable format: #{inspect(media_type)}"
        )

      not is_map(metadata) ->
        refuse(
          :refused_bad_envelope,
          "metadata must be a map (Art. 2(38) exportable data includes metadata)"
        )

      not is_binary(payload) or byte_size(payload) == 0 ->
        refuse(:refused_bad_envelope, "payload must be a non-empty binary")

      byte_size(payload) > @max_export_item_bytes ->
        refuse(:refused_bad_envelope, "payload exceeds the B = 1 airlock containment bound")

      true ->
        :ok
    end
  end

  defp check_envelope(other) when is_map(other) do
    keys = other |> Map.keys() |> Enum.sort()

    if keys == [:kind, :media_type, :metadata, :payload] do
      refuse(:refused_witness_invalid, "item is unsealed (missing :seal)")
    else
      refuse(:refused_bad_envelope, "unknown export shape (keys: #{inspect(keys)})")
    end
  end

  defp check_envelope(other) do
    refuse(:refused_bad_envelope, "unknown export shape (not a map: #{inspect(other)})")
  end

  # --- seal (0xE503) ---------------------------------------------------------

  defp check_seal(%{payload: payload, seal: seal}) do
    if not valid_seal_format?(seal) do
      refuse(:refused_witness_invalid, "unsealed: seal must be 64 lowercase hex characters")
    else
      expected = digest(payload)

      if is_binary(expected) and is_binary(seal) and byte_size(expected) == byte_size(seal) and
           :crypto.hash_equals(expected, seal) do
        {:ok, seal}
      else
        refuse(
          :refused_witness_invalid,
          "seal does not reproduce over the presented payload (tampered)"
        )
      end
    end
  end

  # --- six-wall quarantine (0xE50A) ------------------------------------------

  defp check_walls(walls) do
    conjunctive? =
      :erlang.band(walls, :erlang.bnot(@walls_all_6)) == 0 and
        :erlang.band(walls, @walls_all_6) == @walls_all_6

    if conjunctive? do
      :ok
    else
      refuse(
        :refused_quarantine,
        "conjunctive six-wall admission mask not fully admitted: #{inspect(walls, base: :hex)}"
      )
    end
  end

  defp check_replay(consumed, seal) do
    if seal in consumed do
      refuse(:refused_quarantine, "seal already consumed by this B = 1 airlock slot (replay)")
    else
      :ok
    end
  end

  # --- helpers ---------------------------------------------------------------

  defp digest(payload), do: Base.encode16(:crypto.hash(:sha256, payload), case: :lower)

  defp valid_seal_format?(seal), do: is_binary(seal) and Regex.match?(@seal_format, seal)

  defp bounded(consumed, seal), do: Enum.take([seal | consumed], @max_consumed_seals)

  defp refuse(code, reason) when code in @refusal_codes do
    {:refused, %{code: code, status: Map.fetch!(@refusal_statuses, code), reason: reason}}
  end
end
