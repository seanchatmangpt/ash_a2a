# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.FM.Limiter do
  @moduledoc """
  FM RevOps Engine PRD capability 1: hard amplitude limiting (ingress
  clipping) — seven AM-band noise filters evaluated IN ORDER over one
  inbound payload (`ARDPRD_FM_REVOPS_ENGINE.md` functional capability 1,
  invariants `ARD-INV-03`..`ARD-INV-08`; W-FM lane L1-FM-LIMITER).

  `evaluate/2` synchronously evaluates the filters over `{payload, opts}`;
  the FIRST violation clips the request at W = 0 and every later filter is
  never consulted. A clip returns the W = 0 refusal map:

      {:error, %{code: <gate atom>, clipped_at: <filter name atom>,
                 pages_sent: 0, queue_writes: 0, payload_ni: <ni digest>,
                 detail: <filter-specific detail>}}

  and a payload passing every filter admits as

      {:ok, %{outcome: :admitted, clipped_at: nil, pages_sent: 0,
              queue_writes: 0, payload_ni: <ni digest>}}

  `:payload_ni` is the content-addressed receipt digest of the payload: the
  canonical RFC 6920 `ni:///sha-512;` form (via
  `AshA2A.Genesis.DigestCanon.encode_canon/1`) of the SHA-512 of the
  deterministic term serialization of the payload.

  Filter law (first match clips; later filters unconsulted):

  | # | filter | gate atom (`:code`) | `:clipped_at` |
  |---|--------|---------------------|---------------|
  | 0 | precision: a float anywhere in payload or opts; a non-keyword-list `opts` | `:bcr_e012` | `:exact_integer_precision` / `:opts_invalid` |
  | 1 | unsolicited prose: a non-map (free-text or other) payload | `:fm_clip` | `:unsolicited_prose` |
  | 2 | station floor: fewer than 4 declared public stations (EHT `N >= 4` law) | `:station_floor` | `:station_floor` |
  | 3 | synchronous meeting verbs: "intro call" / "book a meeting" / "discovery call" lexicon, case-insensitive, any depth | `:fm_clip` | `:meeting_verb` |
  | 4 | zero-custom: any `__c`-suffixed map key (atom or binary) or a custom-schema / RFP / questionnaire ask, any depth | `:zero_custom` | `:zero_custom` |
  | 5 | horizon trap: `eta_min_bps >= 10000` or `ebs_score < 4` | `:horizon_trap` | `:horizon_trap` |
  | 6 | non-zero custody: `custody_balance_minor_units != 0` | `:custody_breach` | `:custody_breach` |
  | 7 | 2-hop LEI interlock: truthy `opts[:interlock]` | `:bcr_e023` | `:two_hop_lei_interlock` |

  Hex-band collision law: the ARD refusal hexes `0xE541`-`0xE545` are
  COLLIDED with the registered avec band (operator decision `B-9` pending),
  so no hex code is ever emitted at runtime. The interim symbolic atoms
  (`:fm_clip`, `:station_floor`, `:zero_custom`, `:horizon_trap`,
  `:custody_breach`) are the interim vocabulary; the synchronous-meeting-verb
  clip rides the `:fm_clip` amplitude atom (`0xE606` is likewise
  unregistered here); the interlock clip rides the registered `:bcr_e023`
  correlated-authority evidence law
  (`insufficient_or_correlated_stations`); exactness refusals ride the
  registered `:bcr_e012` precision law
  (`AshA2A.ConsequenceKernel.RefusalCodes`).

  Fail-closed posture: an UNDECLARED station count (no exact-integer
  `:station_count` opt and no `:stations` list opt) counts as zero; absent or
  non-integer `:eta_min_bps` / `:ebs_score` opts are treated as trapped; an
  absent `:custody_balance_minor_units` payload key is a breach — admission
  always requires affirmative evidence, never silence. Evaluating with the
  default (empty) opts therefore refuses at the station floor.

  Purity contract: a pure function of its arguments; no process state, no
  clock, no I/O, exact integers only (a float is a typed refusal, never a
  value). The limiter itself performs ZERO I/O — `pages_sent` and
  `queue_writes` count writes performed BY THE LIMITER (always 0). Directly
  court-testable.
  """

  @moduledoc since: "26.12.15"

  alias AshA2A.Genesis.DigestCanon
  alias AshA2A.Sovereign.ReceiptSeal

  @min_stations 4
  @horizon_bps 10_000
  @ebs_floor 4

  @meeting_verb_lexicon ["intro call", "book a meeting", "discovery call"]
  @custom_ask_lexicon ["custom schema", "custom field", "custom object", "rfp", "questionnaire"]

  @typedoc "One interim FM gate atom or registered family atom riding the clip."
  @type gate_atom ::
          :fm_clip
          | :station_floor
          | :zero_custom
          | :horizon_trap
          | :custody_breach
          | :bcr_e012
          | :bcr_e023

  @typedoc "Content-addressed receipt digest of the payload (RFC 6920 canonical ni form)."
  @type payload_ni :: DigestCanon.ni_digest()

  @typedoc """
  W = 0 clip refusal: the gate atom, the clipping filter's name, the zero
  wait-time fields, the content-addressed payload digest, and a
  filter-specific detail.
  """
  @type clip_refusal :: %{
          required(:code) => gate_atom(),
          required(:clipped_at) => atom(),
          required(:pages_sent) => 0,
          required(:queue_writes) => 0,
          required(:payload_ni) => payload_ni(),
          required(:detail) => term()
        }

  @typedoc "Admission past every filter: W = 0 fields carried, nothing clipped."
  @type admission :: %{
          required(:outcome) => :admitted,
          required(:clipped_at) => nil,
          required(:pages_sent) => 0,
          required(:queue_writes) => 0,
          required(:payload_ni) => payload_ni()
        }

  @doc """
  Evaluates the seven AM-band noise filters in order over `payload` under
  `opts` and clips the first violation at W = 0 (the module doc carries the
  exact per-filter law and the fail-closed postures).

      iex> {:ok, admission} =
      ...>   AshA2A.FM.Limiter.evaluate(%{custody_balance_minor_units: 0},
      ...>     station_count: 4, eta_min_bps: 6_900, ebs_score: 4
      ...>   )
      iex> {admission.outcome, admission.clipped_at, admission.pages_sent, admission.queue_writes}
      {:admitted, nil, 0, 0}

      iex> {:error, floor} =
      ...>   AshA2A.FM.Limiter.evaluate(%{custody_balance_minor_units: 0},
      ...>     station_count: 3, eta_min_bps: 6_900, ebs_score: 4
      ...>   )
      iex> floor.code
      :station_floor

      iex> {:error, trapped} =
      ...>   AshA2A.FM.Limiter.evaluate(%{custody_balance_minor_units: 0},
      ...>     station_count: 4, eta_min_bps: 10_000, ebs_score: 4
      ...>   )
      iex> trapped.code
      :horizon_trap

      iex> {:error, prose} =
      ...>   AshA2A.FM.Limiter.evaluate("please book a meeting",
      ...>     station_count: 4, eta_min_bps: 6_900, ebs_score: 4
      ...>   )
      iex> {prose.code, prose.clipped_at, prose.pages_sent, prose.queue_writes}
      {:fm_clip, :unsolicited_prose, 0, 0}
  """
  @doc since: "26.12.15"
  @spec evaluate(term(), term()) :: {:ok, admission()} | {:error, clip_refusal()}
  def evaluate(payload, opts \\ []) do
    cond do
      not is_list(opts) ->
        {:error, clip(:bcr_e012, :opts_invalid, payload, :opts_not_a_keyword_list)}

      ReceiptSeal.contains_float?(payload) or ReceiptSeal.contains_float?(opts) ->
        {:error, clip(:bcr_e012, :exact_integer_precision, payload, :float_forbidden)}

      not is_map(payload) ->
        {:error, clip(:fm_clip, :unsolicited_prose, payload, :payload_not_a_map)}

      station_count(opts) < @min_stations ->
        {:error, clip(:station_floor, :station_floor, payload, %{declared: station_count(opts)})}

      matched_phrase(payload, @meeting_verb_lexicon) != nil ->
        {:error,
         clip(:fm_clip, :meeting_verb, payload, %{
           matched_verb: matched_phrase(payload, @meeting_verb_lexicon)
         })}

      custom_violation(payload) != nil ->
        {:error, clip(:zero_custom, :zero_custom, payload, custom_violation(payload))}

      horizon_trapped?(opts) ->
        {:error, clip(:horizon_trap, :horizon_trap, payload, :capacity_or_stature_trapped)}

      Map.get(payload, :custody_balance_minor_units) != 0 ->
        {:error, clip(:custody_breach, :custody_breach, payload, :custody_balance_not_zero)}

      opts[:interlock] ->
        {:error, clip(:bcr_e023, :two_hop_lei_interlock, payload, :two_hop_lei_interlock)}

      true ->
        {:ok,
         %{
           outcome: :admitted,
           clipped_at: nil,
           pages_sent: 0,
           queue_writes: 0,
           payload_ni: payload_ni(payload)
         }}
    end
  end

  # ---- internal helpers -------------------------------------------------------

  # Uniform W = 0 clip: the gate atom, the clipping filter's name, the zero
  # wait-time fields, and the content-addressed payload digest.
  defp clip(code, clipped_at, payload, detail) do
    %{
      code: code,
      clipped_at: clipped_at,
      pages_sent: 0,
      queue_writes: 0,
      payload_ni: payload_ni(payload),
      detail: detail
    }
  end

  defp payload_ni(payload) do
    {:ok, ni} =
      DigestCanon.encode_canon(
        :crypto.hash(:sha512, :erlang.term_to_binary(payload, [:deterministic]))
      )

    ni
  end

  # EHT N >= 4 station floor: an exact-integer `:station_count` opt is taken
  # as declared; otherwise a `:stations` list opt is counted; anything else is
  # an UNDECLARED count and fails closed to zero.
  defp station_count(opts) do
    cond do
      is_integer(opts[:station_count]) -> opts[:station_count]
      is_list(opts[:stations]) -> length(opts[:stations])
      true -> 0
    end
  end

  # Horizon trap (ARD-INV-06): eta_min_bps >= 10000 (capacity horizon) or
  # ebs_score < 4 (stature shortfall). Absent or non-integer evidence is
  # trapped (fail-closed), never a pass.
  defp horizon_trapped?(opts) do
    eta = opts[:eta_min_bps]
    ebs = opts[:ebs_score]

    cond do
      not is_integer(eta) -> true
      not is_integer(ebs) -> true
      eta >= @horizon_bps or ebs < @ebs_floor -> true
      true -> false
    end
  end

  # Case-insensitive lexicon scan over every string at any depth of the
  # payload. Deterministic: the first string value (depth-first map/list
  # order), then the first lexicon entry, wins.
  defp matched_phrase(payload, lexicon) do
    payload
    |> strings_in()
    |> Enum.find_value(fn value ->
      downcased = String.downcase(value)
      Enum.find(lexicon, fn phrase -> String.contains?(downcased, phrase) end)
    end)
  end

  defp strings_in(term) when is_binary(term), do: [term]

  defp strings_in(term) when is_map(term),
    do: term |> Map.values() |> Enum.flat_map(&strings_in/1)

  defp strings_in(term) when is_list(term), do: Enum.flat_map(term, &strings_in/1)
  defp strings_in(_), do: []

  # Zero-custom law (ARD-INV-05): any __c-suffixed map key (atom or binary) at
  # any depth, or a custom-schema / RFP / questionnaire ask in any string
  # value.
  defp custom_violation(payload) do
    cond do
      private_schema?(payload) -> :private_schema_c_field
      true -> custom_ask(matched_phrase(payload, @custom_ask_lexicon))
    end
  end

  defp custom_ask(nil), do: nil
  defp custom_ask(phrase), do: {:custom_ask, phrase}

  defp private_schema?(term) when is_map(term),
    do: Enum.any?(term, fn {key, value} -> custom_key?(key) or private_schema?(value) end)

  defp private_schema?(term) when is_list(term), do: Enum.any?(term, &private_schema?/1)
  defp private_schema?(_), do: false

  defp custom_key?(key) when is_atom(key), do: custom_key?(Atom.to_string(key))
  defp custom_key?(key) when is_binary(key), do: String.ends_with?(key, "__c")
  defp custom_key?(_), do: false

  # ---- X07 ratified FM-RevOps hex binding (0xE560-0xE565) ---------------------

  @fm_hex_binding %{
    fm_clip: {:"0xE561", :am_clip},
    am_clip: {:"0xE561", :am_clip},
    station_floor: {:"0xE562", :collation_floor},
    collation_floor: {:"0xE562", :collation_floor},
    zero_custom: {:"0xE563", :zero_custom},
    horizon_trap: {:"0xE564", :horizon_trap},
    custody_breach: {:"0xE565", :custody_breach}
  }

  @doc "X07 ratified FM-RevOps hex-band table (`0xE561`-`0xE565`)."
  @spec hex_binding() :: %{atom() => {atom(), atom()}}
  def hex_binding, do: @fm_hex_binding

  @doc "Resolves an FM symbolic gate atom to its ratified `{hex_code, ratified_symbol}`."
  @spec ratified_hex(atom()) :: {:ok, {atom(), atom()}} | :error
  def ratified_hex(code) when is_atom(code), do: Map.fetch(@fm_hex_binding, code)
  def ratified_hex(_), do: :error

  @doc """
  Evaluates `evaluate/2` and enriches any FM clip refusal with ratified X07
  `:hex_code` (`:"0xE561"`..`:"0xE565"`) and `:ratified_symbol` while preserving
  backwards-readable `:code`.
  """
  @spec evaluate_ratified(term(), term()) :: {:ok, admission()} | {:error, map()}
  def evaluate_ratified(payload, opts \\ []) do
    case evaluate(payload, opts) do
      {:ok, _} = ok ->
        ok

      {:error, %{code: code} = refusal} ->
        case ratified_hex(code) do
          {:ok, {hex, sym}} ->
            {:error, Map.merge(refusal, %{hex_code: hex, ratified_symbol: sym})}

          :error ->
            {:error, refusal}
        end
    end
  end
end
