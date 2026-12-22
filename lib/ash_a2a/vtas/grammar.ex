# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Vtas.Grammar do
  @moduledoc """
  `RFC-BCR-0001` Amendment A1 sub-Turing V-TAS command grammar (0xE701 law,
  `BCR-E016` / `BCR-E017` refusal classes) (`W-C3` / lane `L1-VTAS-GRAMMAR`).

  The acoustic kernel presents the grammar with a **typed token list**: one
  token per grammar unit. A verb arrives as one token in any of three lawful
  forms — the pinned phrase (`"SET MARGIN FLOOR"`, case-insensitive), the
  pinned verb atom (`:set_margin_floor_bps`), or the pinned opcode byte
  (`0x01`) — followed by its operand tokens (one for every verb except
  `SET_BILLING_RATE_CENTS` (0x09), which takes two; see the compound-operand
  law below). The grammar accepts at most 4 tokens per command; more than 4
  tokens refuses (`BCR-E016`), so an utterance can never smuggle a second
  command past the gate.

  Laws pinned here (Amendment A1 §13.8 / §13.13):

  - **Pinned verb table**: exactly the 16 field-service verbs below, each a
    bitmask atom with an opcode byte, a session mode-mask requirement, and a
    per-verb operand bound. Nothing outside the table parses.
  - **SET_BILLING_RATE_CENTS (0x09) compound operand (this verb only)**: the
    16th verb carries the table's only two-token operand — a ROLE_ENUM token
    in `{:tech_l1, :tech_l2, :master}` plus an exact-integer cents token
    bounded `5000..95000`. Its canonical acoustic utterance is five words
    ("SET BILLING RATE" + role + exact-integer cents); presented one token
    per grammar unit it is three typed tokens `[verb, role, cents]`, inside
    the 4-token bound, so the bound law itself is unchanged. The unit travels
    in the verb atom (`:set_billing_rate_cents`), never as a separate UNIT
    token: a trailing unit token refuses `:unexpected_operand_token` and a
    lone role token refuses `:missing_operand`. Pinned by the named constants
    `@billing_rate_roles`, `@billing_rate_cents_lo` and
    `@billing_rate_cents_hi`.
  - **0xF0-0xFF masking**: opcodes `0xF0`-`0xFF` are hardcoded `0x0000` in
    the ROM — presenting one refuses `BCR-E016` under any mode mask,
    fail-closed, before any table lookup can rescue it.
  - **Zero escalation (`L(G_VTAS) ∩ V_human = ∅`)**: the human-escalation
    lexicon ("call founder", "schedule human", "escalate operator") is never
    in the admissible table; escalation text in ANY token refuses
    `BCR-E016` with `:human_escalation_unrepresentable` — structurally
    unrepresentable: no operand shape, no mode mask, no casing parses it.
  - **Mode-mask pruning**: a verb parses only when its required mode bits
    are all set in the session `mode_mask` (`A = VERB_ENABLE_TABLE[M_mode]`;
    a 0 bit prunes the verb before any operand scoring).
  - **Exact integers**: operands are exact integers; a float anywhere in the
    command is a typed `BCR-E012` precision refusal, never a rounded value.
    A binary operand must be all digits with an optional leading `-`.
  - **Acoustic ROM pin (`BCR-E017`)**: `acoustic_rom_check/2` compares the
    presented Acoustic Template ROM digest against the pinned canonical
    86-char `ni:///sha-512;` digest through `AshA2A.Genesis.DigestCanon`;
    any mismatch, malformed presented form, or non-canonical pin refuses
    `BCR-E017`. A form change is never a digest change: hex and bare
    Base64url forms of the pinned digest verify.

  Refusal atoms follow the existing RFC-BCR-0001 vocabulary (`:bcr_e016`,
  `:bcr_e017`, `:bcr_e012`) — never the deferred `0xE701`-`0xE71F` band.
  Pure functions only: no process state, no wall clock, no I/O, no network.
  Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  alias AshA2A.Genesis.DigestCanon

  @masked_opcode_low 0xF0

  @max_tokens 4

  # SET_BILLING_RATE_CENTS (0x09) operand law, pinned as named constants (this
  # verb only): ROLE_ENUM membership + exact-integer cents bounds 5000..95000.
  @billing_rate_roles [:tech_l1, :tech_l2, :master]
  @billing_rate_cents_lo 5000
  @billing_rate_cents_hi 95000

  # Pinned sub-Turing verb table (RFC-BCR-0001 A1 §13.8, opcodes 0x00-0x0F;
  # the 16th verb SET_BILLING_RATE_CENTS pins the previously-reserved 0x09
  # slot). `:mask` is the session mode-mask requirement; a verb parses only
  # when every required bit is set.
  @verbs %{
    arm_sandbox_edit: %{phrase: "arm sandbox edit", opcode: 0x00, mask: 0x0001, operand: :none},
    set_margin_floor_bps: %{
      phrase: "set margin floor",
      opcode: 0x01,
      mask: 0x0002,
      operand: {:integer, 1500, 8500}
    },
    set_sla_window_min: %{
      phrase: "set sla window",
      opcode: 0x02,
      mask: 0x0002,
      operand: {:integer, 15, 1440}
    },
    set_sla_penalty_bps: %{
      phrase: "set sla penalty",
      opcode: 0x03,
      mask: 0x0002,
      operand: {:integer, 0, 2500}
    },
    set_crew_wip_cap: %{
      phrase: "set crew wip cap",
      opcode: 0x04,
      mask: 0x0002,
      operand: {:integer, 1, 8}
    },
    set_shift_ceiling_min: %{
      phrase: "set shift ceiling",
      opcode: 0x05,
      mask: 0x0002,
      operand: {:integer, 240, 720}
    },
    set_cooldown_min: %{
      phrase: "set cooldown",
      opcode: 0x06,
      mask: 0x0002,
      operand: {:integer, 15, 120}
    },
    add_field_step: %{
      phrase: "add field step",
      opcode: 0x07,
      mask: 0x0002,
      operand: {:enum, [:parts_check, :photo_proof, :safety_lockout, :sign_off]}
    },
    remove_field_step: %{
      phrase: "remove field step",
      opcode: 0x08,
      mask: 0x0002,
      operand: {:enum, [:parts_check, :photo_proof]}
    },
    set_billing_rate_cents: %{
      phrase: "set billing rate",
      opcode: 0x09,
      mask: 0x0002,
      operand: {:billing_rate, @billing_rate_roles, @billing_rate_cents_lo, @billing_rate_cents_hi}
    },
    run_parity_check: %{phrase: "run parity check", opcode: 0x0A, mask: 0x0006, operand: :none},
    simulate_dispatch: %{
      phrase: "simulate dispatch",
      opcode: 0x0B,
      mask: 0x000A,
      operand: {:enum, [:peak_load, :storm_surge, :crew_outage]}
    },
    compile_sandbox_ui: %{
      phrase: "compile sandbox ui",
      opcode: 0x0C,
      mask: 0x0002,
      operand: :none
    },
    commit_sandbox_epoch: %{
      phrase: "commit sandbox epoch",
      opcode: 0x0D,
      mask: 0x000A,
      operand: :none
    },
    rollback_sandbox: %{phrase: "rollback sandbox", opcode: 0x0E, mask: 0x0006, operand: :none},
    request_cutover: %{phrase: "request cutover", opcode: 0x0F, mask: 0x0008, operand: :none}
  }

  @opcodes Map.new(@verbs, fn {verb, spec} -> {spec.opcode, verb} end)
  @phrases Map.new(@verbs, fn {verb, spec} -> {spec.phrase, verb} end)
  @verb_names Map.new(@verbs, fn {verb, _spec} -> {Atom.to_string(verb), verb} end)

  # Permanently masked human-escalation lexicon: structurally absent from the
  # admissible verb table; containment (case-insensitive) refuses BCR-E016.
  @escalation_phrases [
    "call founder",
    "schedule human",
    "escalate operator",
    "call human",
    "escalate founder",
    "phone team",
    "page oncall"
  ]

  @zero_width_re ~r/[\x{200B}-\x{200D}\x{2060}\x{FEFF}\x{00AD}]/u
  @separator_re ~r/[\s_-]+/u

  @typedoc "Pinned V-TAS verb atom."
  @type verb :: atom()

  @typedoc "Session mode mask (BIT0..BIT3)."
  @type mode_mask :: 0x0000..0x000F

  @typedoc "Typed grammar token: verb phrase binary, verb/enum atom, or integer opcode/operand."
  @type token :: String.t() | atom() | integer()

  @typedoc "Deterministic candidate sandbox ontology delta."
  @type candidate_delta :: %{:verb => verb(), :opcode => 0x00..0x0F, :operand => term()}

  @typedoc "Typed grammar-gate refusal (BCR-E016) carrying the exact violated law."
  @type grammar_refusal :: {:error, %{refusal: :bcr_e016, detail: atom()}}

  @typedoc "Typed precision refusal (BCR-E012) on any float."
  @type precision_refusal :: {:error, %{refusal: :bcr_e012, detail: :float_forbidden}}

  @typedoc "Typed acoustic-ROM drift refusal (BCR-E017)."
  @type rom_refusal :: {:error, %{refusal: :bcr_e017, detail: atom()}}

  @doc """
  Parses one V-TAS command (`mode_mask` + typed `tokens`) into a candidate
  sandbox delta, or refuses with the exact violated grammar law.

      iex> AshA2A.Vtas.Grammar.parse(0x0002, [:set_margin_floor_bps, 1500])
      {:ok, %{verb: :set_margin_floor_bps, opcode: 0x01, operand: 1500}}

      iex> AshA2A.Vtas.Grammar.parse(0x0002, [:set_billing_rate_cents, :tech_l2, 7500])
      {:ok, %{verb: :set_billing_rate_cents, opcode: 0x09, operand: %{role: :tech_l2, rate_cents: 7500}}}

      iex> AshA2A.Vtas.Grammar.parse(0x0002, ["CALL FOUNDER"])
      {:error, %{refusal: :bcr_e016, detail: :human_escalation_unrepresentable}}

  The 16th verb `SET_BILLING_RATE_CENTS` (0x09) carries the table's only
  compound operand: `ROLE_ENUM` in `{:tech_l1, :tech_l2, :master}` plus an
  exact-integer cents token bounded `5000..95000`, presented as two operand
  tokens (`[verb, role, cents]`). A verb parses only when every required mode bit is set (`SET_*` requires
  the edit-armed `0x0002` bit); a pruned verb refuses `BCR-E016` exactly as
  an out-of-table verb does. Any float in `mode_mask`, the verb position, or
  the operand position is a typed `BCR-E012` refusal. Refusal details, in
  gate order: `:tokens_not_a_list`, `:mode_mask_not_integer`,
  `:token_bound_exceeded`, `:float_forbidden` (BCR-E012),
  `:human_escalation_unrepresentable`, `:empty_command`, `:masked_opcode_range`,
  `:unknown_verb`, `:mode_mask_pruned`, `:missing_operand`,
  `:unexpected_operand_token`, `:non_integer_operand`,
  `:operand_out_of_bounds`, `:operand_not_in_enum`.
  """
  @doc since: "26.12.15"
  @spec parse(term(), term()) ::
          {:ok, candidate_delta()} | grammar_refusal() | precision_refusal()
  def parse(mode_mask, tokens)

  def parse(mode_mask, tokens) when is_list(tokens) do
    cond do
      is_float(mode_mask) ->
        {:error, %{refusal: :bcr_e012, detail: :float_forbidden}}

      not is_integer(mode_mask) or mode_mask < 0 ->
        {:error, %{refusal: :bcr_e016, detail: :mode_mask_not_integer}}

      length(tokens) > @max_tokens ->
        {:error, %{refusal: :bcr_e016, detail: :token_bound_exceeded}}

      true ->
        with :ok <- no_floats(tokens),
             :ok <- no_escalation(tokens),
             :ok <- non_empty(tokens) do
          resolve(hd(tokens), tl(tokens), mode_mask)
        end
    end
  end

  def parse(_mode_mask, _tokens), do: {:error, %{refusal: :bcr_e016, detail: :tokens_not_a_list}}

  # -- command-level guards -----------------------------------------------------------

  defp no_floats(tokens) do
    if Enum.any?(tokens, &is_float/1) do
      {:error, %{refusal: :bcr_e012, detail: :float_forbidden}}
    else
      :ok
    end
  end

  defp no_escalation(tokens) do
    normalized = Enum.map(tokens, &normalize_escalation_token(&1, ""))
    spaced = Enum.map(tokens, &normalize_escalation_token(&1, " "))
    joined = normalized |> Enum.reject(&(&1 == "")) |> Enum.join(" ")
    joined_spaced = spaced |> Enum.reject(&(&1 == "")) |> Enum.join(" ")

    escalated =
      Enum.any?(normalized, &contains_escalation?/1) or
        Enum.any?(spaced, &contains_escalation?/1) or
        contains_escalation?(joined) or
        contains_escalation?(joined_spaced)

    if escalated do
      {:error, %{refusal: :bcr_e016, detail: :human_escalation_unrepresentable}}
    else
      :ok
    end
  end

  defp normalize_escalation_token(t, zw_replacement) when is_atom(t),
    do: t |> Atom.to_string() |> normalize_escalation_token(zw_replacement)

  defp normalize_escalation_token(t, zw_replacement) when is_binary(t) do
    t
    |> String.downcase()
    |> String.replace(@zero_width_re, zw_replacement)
    |> String.replace(@separator_re, " ")
    |> String.trim()
  end

  defp normalize_escalation_token(_other, _zw_replacement), do: ""

  defp contains_escalation?(""), do: false

  defp contains_escalation?(text) do
    Enum.any?(@escalation_phrases, &String.contains?(text, &1))
  end

  defp non_empty([]), do: {:error, %{refusal: :bcr_e016, detail: :empty_command}}
  defp non_empty(_tokens), do: :ok

  # -- verb + operand resolution --------------------------------------------------------

  defp resolve(verb_token, rest, mode_mask) do
    case verb_of(verb_token) do
      {:ok, verb} ->
        spec = Map.fetch!(@verbs, verb)
        gated(mode_mask, spec, verb, rest)

      {:error, detail} ->
        {:error, %{refusal: :bcr_e016, detail: detail}}
    end
  end

  defp gated(mode_mask, spec, verb, rest) do
    if Bitwise.band(spec.mask, mode_mask) == spec.mask do
      operand(spec, verb, rest)
    else
      {:error, %{refusal: :bcr_e016, detail: :mode_mask_pruned}}
    end
  end

  defp operand(%{operand: :none} = spec, verb, rest) do
    if rest == [] do
      {:ok, %{verb: verb, opcode: spec.opcode, operand: nil}}
    else
      {:error, %{refusal: :bcr_e016, detail: :unexpected_operand_token}}
    end
  end

  # SET_BILLING_RATE_CENTS (0x09): the table's only compound operand — a
  # ROLE_ENUM token plus an exact-integer cents token, this verb only. The
  # cents token re-enters the pinned exact-integer law through operand_value/3
  # (`:integer` spec rebind), so integer and all-digit-binary forms share one
  # bounds law with every other integer operand in the table.
  defp operand(%{operand: {:billing_rate, roles, lo, hi}} = spec, verb, [role_token, cents]) do
    case billing_role(role_token, roles) do
      {:ok, role} ->
        case operand_value(%{spec | operand: {:integer, lo, hi}}, verb, cents) do
          {:ok, %{operand: rate}} ->
            {:ok, %{verb: verb, opcode: spec.opcode, operand: %{role: role, rate_cents: rate}}}

          error ->
            error
        end

      {:error, detail} ->
        {:error, %{refusal: :bcr_e016, detail: detail}}
    end
  end

  # A lone role token is an incomplete compound operand: the exact-integer
  # cents word is required (typed :missing_operand, never a defaulted rate).
  defp operand(%{operand: {:billing_rate, _, _, _}}, _verb, [_one]),
    do: {:error, %{refusal: :bcr_e016, detail: :missing_operand}}

  defp operand(_spec, _verb, []), do: {:error, %{refusal: :bcr_e016, detail: :missing_operand}}
  defp operand(spec, verb, [raw_operand]), do: operand_value(spec, verb, raw_operand)

  defp operand(_spec, _verb, [_operand, _extra | _]),
    do: {:error, %{refusal: :bcr_e016, detail: :unexpected_operand_token}}

  defp operand_value(%{operand: {:integer, lo, hi}} = spec, verb, value) when is_integer(value) do
    if value >= lo and value <= hi do
      {:ok, %{verb: verb, opcode: spec.opcode, operand: value}}
    else
      {:error, %{refusal: :bcr_e016, detail: :operand_out_of_bounds}}
    end
  end

  # Bounds were already enforced by the integer clause; the binary form
  # re-enters it through String.to_integer, so lo/hi are unused here.
  defp operand_value(%{operand: {:integer, _lo, _hi}} = spec, verb, value) when is_binary(value) do
    if Regex.match?(~r/\A-?\d+\z/, value) do
      operand_value(spec, verb, String.to_integer(value))
    else
      {:error, %{refusal: :bcr_e016, detail: :non_integer_operand}}
    end
  end

  defp operand_value(%{operand: {:integer, _lo, _hi}}, _verb, _other) do
    {:error, %{refusal: :bcr_e016, detail: :non_integer_operand}}
  end

  defp operand_value(%{operand: {:enum, values}} = spec, verb, value) when is_atom(value) do
    if value in values do
      {:ok, %{verb: verb, opcode: spec.opcode, operand: value}}
    else
      {:error, %{refusal: :bcr_e016, detail: :operand_not_in_enum}}
    end
  end

  defp operand_value(%{operand: {:enum, values}} = spec, verb, value) when is_binary(value) do
    down = String.downcase(value)

    case Enum.find(values, fn v -> Atom.to_string(v) == down end) do
      nil ->
        {:error, %{refusal: :bcr_e016, detail: :operand_not_in_enum}}

      v ->
        {:ok, %{verb: verb, opcode: spec.opcode, operand: v}}
    end
  end

  defp operand_value(%{operand: {:enum, _values}}, _verb, _other) do
    {:error, %{refusal: :bcr_e016, detail: :operand_not_in_enum}}
  end

  # -- SET_BILLING_RATE_CENTS (0x09) role token -----------------------------------------
  #
  # Same enum law as every `{:enum, _}` verb: pinned atoms only, binary forms
  # matched case-insensitively against Atom.to_string/1, everything else a
  # typed :operand_not_in_enum refusal (floats already refused BCR-E012
  # upstream, so a float role never reaches this clause).

  defp billing_role(token, roles) when is_atom(token) do
    if token in roles do
      {:ok, token}
    else
      {:error, :operand_not_in_enum}
    end
  end

  defp billing_role(token, roles) when is_binary(token) do
    down = String.downcase(token)

    case Enum.find(roles, fn role -> Atom.to_string(role) == down end) do
      nil -> {:error, :operand_not_in_enum}
      role -> {:ok, role}
    end
  end

  defp billing_role(_other, _roles), do: {:error, :operand_not_in_enum}

  # -- verb token resolution --------------------------------------------------------------

  defp verb_of(token) when is_atom(token) do
    if Map.has_key?(@verbs, token) do
      {:ok, token}
    else
      {:error, :unknown_verb}
    end
  end

  defp verb_of(token) when is_integer(token) and token >= @masked_opcode_low do
    {:error, :masked_opcode_range}
  end

  defp verb_of(token) when is_integer(token) do
    case Map.fetch(@opcodes, token) do
      {:ok, verb} -> {:ok, verb}
      :error -> {:error, :unknown_verb}
    end
  end

  defp verb_of(token) when is_binary(token) do
    down = String.downcase(token)

    cond do
      Map.has_key?(@phrases, down) -> {:ok, Map.fetch!(@phrases, down)}
      Map.has_key?(@verb_names, down) -> {:ok, Map.fetch!(@verb_names, down)}
      true -> {:error, :unknown_verb}
    end
  end

  defp verb_of(_other), do: {:error, :unknown_verb}

  # -- acoustic ROM pin (BCR-E017) ----------------------------------------------------------

  @doc """
  Verifies the presented Acoustic Template ROM digest against the pinned
  canonical `ni:///sha-512;` digest through `AshA2A.Genesis.DigestCanon`.

  The pin must itself be canonical (the 86-char unpadded Base64url `ni`
  form); the presented digest may arrive in any `DigestCanon`-decodable form
  — canonical `ni`, bare Base64url, or lowercase hex — because a form change
  is never a digest change. Any mismatch, malformed presented form, or
  non-canonical pin refuses `BCR-E017` (`REFUSE_ACOUSTIC_TEMPLATE_DRIFT`),
  never an exception, never a silent pass.

      iex> {:ok, pin} = AshA2A.Genesis.DigestCanon.encode_canon(
      ...>   :crypto.hash(:sha512, "acoustic-rom-v1"))
      iex> {:ok, verified} = AshA2A.Vtas.Grammar.acoustic_rom_check(pin, pin)
      iex> verified
      :acoustic_rom_verified

  """
  @doc since: "26.12.15"
  @spec acoustic_rom_check(term(), term()) ::
          {:ok, :acoustic_rom_verified} | rom_refusal()
  def acoustic_rom_check(pinned, presented) do
    case pinned_digest(pinned) do
      {:ok, pinned_raw} ->
        case DigestCanon.decode(presented) do
          {:ok, presented_raw} ->
            if pinned_raw == presented_raw do
              {:ok, :acoustic_rom_verified}
            else
              {:error, %{refusal: :bcr_e017, detail: :rom_digest_mismatch}}
            end

          {:error, reason} ->
            {:error, %{refusal: :bcr_e017, detail: :rom_digest_malformed, cause: reason}}
        end

      {:error, %{refusal: :bcr_e017}} = refusal ->
        refusal

      {:error, reason} ->
        {:error, %{refusal: :bcr_e017, detail: :rom_pin_not_canonical, cause: reason}}
    end
  end

  defp pinned_digest(pinned) when is_binary(pinned) do
    with {:ok, raw} <- DigestCanon.decode(pinned),
         {:ok, canonical} <- DigestCanon.encode_canon(raw) do
      if canonical == pinned do
        {:ok, raw}
      else
        {:error, %{refusal: :bcr_e017, detail: :rom_pin_not_canonical}}
      end
    end
  end

  defp pinned_digest(_other), do: {:error, %{refusal: :bcr_e017, detail: :rom_pin_not_canonical}}
end
