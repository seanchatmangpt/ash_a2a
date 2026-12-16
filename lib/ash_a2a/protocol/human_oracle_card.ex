# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Protocol.HumanOracleCard do
  @moduledoc """
  RFC-HOR-0001 §5 Human-Oracle Agent Card admission (`validate/2`) over a
  string-keyed card MAP mirroring the `priv/ontology/sovereign/hor_oracle_cards.ttl`
  vocabulary (TTL local names, e.g. `"agentDid"`, `"platformFeeSplitBps"`); the
  snake_case spellings (`"agent_did"`, `"custody_balance_minor_units"`,
  `"digest_alg"`, ...) are accepted as aliases of the same field.

  Enforced laws (RFC-HOR-0001 §5 SHACL + §9 refusal algebra, checked in order):

  1. **Structure / closed world** (`HOR-E001`, `:blocked_invalid`): input is a
     map; `:now` is injected via opts as a `%DateTime{}` (never read from any
     clock in here); only the known field vocabulary is admitted — unknown or
     non-string keys refuse.
  2. **Exact-integer conservation** (`BCR-E012`, `:blocked_invalid`): every
     integer-law field (`"spanStartUtcSec"`, `"spanEndUtcSec"`,
     `"coverageMinorUnits"`, `"platformFeeSplitBps"`, `"custodyBalanceMinorUnits"`,
     `"envelopeByteLength"`) must be an exact integer — any float (or other
     non-integer) input refuses BEFORE the field's own law runs.
  3. **PccfV2 envelope / zero-vault law** (`0xE549` semantics as the existing
     `:pccf_len_*` wire atoms, never the hex literal): `"envelopeByteLength" == 768`
     (overflow past 768 refuses `:pccf_len_vault_spill`, everything else refuses
     `:pccf_len_not_768`) and `"zeroVaultDisclosure" == true` (else
     `:pccf_len_vault_spill`).
  4. **Rule 5.4 / custody law** (`HOR-E003`, `:blocked_policy`):
     `"platformFeeSplitBps" == 0`, `"feeStructure" == "FlatDirectRetainer"`,
     `"custodyBalanceMinorUnits" == 0`.
  5. **Credential / identity / algorithm law** (`HOR-E002`, `:blocked_authority`):
     `"agentDid"` matches `^did:`; `"credentialStatus" == "ACTIVE_GOOD_STANDING"`;
     the credential time interval (`spanStartUtcSec <= now <= spanEndUtcSec`)
     covers the injected `:now` (expired when the end precedes `:now`,
     not-yet-valid when the start follows it); the E&O/malpractice policy is
     present with positive integer `"coverageMinorUnits"`; `"digestAlg" == "SHA-512"`
     and `"signatureAlg" == "ML-DSA-87"` (any downgrade refuses; §7 "any downgrade
     refuses fail-closed").

  Refusal atoms (`:hor_e001`..`:hor_e003`, `:bcr_e012`, `:pccf_len_not_768`,
  `:pccf_len_vault_spill`) are the HOR wire-class atoms already registered in
  `AshA2A.ConsequenceKernel.RefusalCodes`; they are atom emissions only — the
  hex band `0xE5xx` strings are NEVER emitted by this module (the `:pccf_len_*`
  family carries the `0xE549` semantics per the existing ingress convention,
  and no `0xE701-0xE71F` band atoms exist here).

  Every refusal returns `{:error, {code, detail}}` with a typed detail map
  `%{field:, reason:, value:}`; admission returns `{:ok, card}` (the card
  unchanged). Pure function of its arguments: no clock, no I/O, no process
  state.
  """

  @moduledoc since: "26.12.15"

  @envelope_bytes 768
  @did_format ~r/^did:/
  @active_status "ACTIVE_GOOD_STANDING"
  @flat_retainer "FlatDirectRetainer"
  @sha512 "SHA-512"
  @ml_dsa_87 "ML-DSA-87"

  # Canonical string-keyed card vocabulary (TTL local names from
  # priv/ontology/sovereign/hor_oracle_cards.ttl). Each field's alias list is
  # walked in order; the first present key wins, so a card carrying both
  # spellings is read deterministically.
  @field_agent_did ["agentDid", "agent_did", "signer"]
  @field_credential_status ["credentialStatus", "credential_status"]
  @field_span_start ["spanStartUtcSec", "span_start_utc_sec"]
  @field_span_end ["spanEndUtcSec", "span_end_utc_sec"]
  @field_coverage ["coverageMinorUnits", "coverage_minor_units"]
  @field_split ["platformFeeSplitBps", "platform_fee_split_bps"]
  @field_fee_structure ["feeStructure", "fee_structure"]
  @field_custody ["custodyBalanceMinorUnits", "custody_balance_minor_units"]
  @field_envelope ["envelopeByteLength", "envelope_byte_length"]
  @field_vault ["zeroVaultDisclosure", "zero_vault_disclosure"]
  @field_digest_alg ["digestAlg", "digest_alg"]
  @field_signature_alg ["signatureAlg", "signature_alg"]

  @integer_fields [
    @field_span_start,
    @field_span_end,
    @field_coverage,
    @field_split,
    @field_custody,
    @field_envelope
  ]

  @known_keys MapSet.new([
                "agentDid",
                "agent_did",
                "signer",
                "credentialStatus",
                "credential_status",
                "spanStartUtcSec",
                "span_start_utc_sec",
                "spanEndUtcSec",
                "span_end_utc_sec",
                "coverageMinorUnits",
                "coverage_minor_units",
                "platformFeeSplitBps",
                "platform_fee_split_bps",
                "feeStructure",
                "fee_structure",
                "custodyBalanceMinorUnits",
                "custody_balance_minor_units",
                "envelopeByteLength",
                "envelope_byte_length",
                "zeroVaultDisclosure",
                "zero_vault_disclosure",
                "digestAlg",
                "digest_alg",
                "signatureAlg",
                "signature_alg"
              ])

  @typedoc "HOR wire-class refusal atoms (registered kernel classification atoms, not hex emissions)."
  @type refusal_code :: :hor_e001 | :hor_e002 | :hor_e003 | :bcr_e012 | :pccf_len_not_768 | :pccf_len_vault_spill

  @typedoc "Typed refusal detail: offending field, machine reason, offending value."
  @type detail :: %{field: String.t() | nil, reason: atom(), value: term()}

  @typedoc "Typed refusal: `{code, detail}` — never an exception, never a silent pass."
  @type refusal :: {:error, {refusal_code(), detail()}}

  @doc """
  Admits or refuses an RFC-HOR-0001 Human-Oracle card map at an injected `:now`.

  `card` is a string-keyed map in the `hor_oracle_cards.ttl` vocabulary;
  `opts` must inject `now:` as a `%DateTime{}` admission instant (the module
  never reads a wall clock). Laws and refusal codes: see the moduledoc.

      iex> card = %{
      ...>   "agentDid" => "did:key:zDoctestOracle",
      ...>   "credentialStatus" => "ACTIVE_GOOD_STANDING",
      ...>   "spanStartUtcSec" => 0,
      ...>   "spanEndUtcSec" => 4_102_444_800,
      ...>   "coverageMinorUnits" => 500_000_000,
      ...>   "platformFeeSplitBps" => 0,
      ...>   "feeStructure" => "FlatDirectRetainer",
      ...>   "custodyBalanceMinorUnits" => 0,
      ...>   "envelopeByteLength" => 768,
      ...>   "zeroVaultDisclosure" => true,
      ...>   "digestAlg" => "SHA-512",
      ...>   "signatureAlg" => "ML-DSA-87"
      ...> }
      iex> {:ok, ^card} =
      ...>   AshA2A.Protocol.HumanOracleCard.validate(card, now: ~U[2027-06-01 00:00:00Z])
      iex> {:error, {:hor_e003, %{field: "platformFeeSplitBps", reason: :rule54_or_custody_breach, value: 500}}} =
      ...>   AshA2A.Protocol.HumanOracleCard.validate(
      ...>     Map.put(card, "platformFeeSplitBps", 500), now: ~U[2027-06-01 00:00:00Z])
      iex> {:error, {:bcr_e012, %{field: "coverageMinorUnits", reason: :exact_integer_required, value: 5.0e8}}} =
      ...>   AshA2A.Protocol.HumanOracleCard.validate(
      ...>     Map.put(card, "coverageMinorUnits", 500_000_000.0), now: ~U[2027-06-01 00:00:00Z])

  """
  @doc since: "26.12.15"
  @spec validate(term(), keyword()) :: {:ok, map()} | refusal()
  def validate(card, opts \\ [])

  def validate(card, opts) when is_map(card) and is_list(opts) do
    with {:ok, now} <- injected_now(opts),
         :ok <- closed_world(card),
         :ok <- integer_law(card),
         :ok <- envelope_law(card),
         :ok <- vault_law(card),
         :ok <- fee_law(card),
         :ok <- credential_law(card, now) do
      {:ok, card}
    end
  end

  def validate(card, _opts), do: {:error, {:hor_e001, %{field: nil, reason: :invalid_input, value: card}}}

  # --- law 1: injected clock + closed-world structure -------------------------

  defp injected_now(opts) do
    case Keyword.fetch(opts, :now) do
      {:ok, %DateTime{} = now} -> {:ok, now}
      {:ok, other} -> {:error, {:hor_e001, %{field: nil, reason: :now_not_a_datetime, value: other}}}
      :error -> {:error, {:hor_e001, %{field: nil, reason: :missing_injected_now, value: nil}}}
    end
  end

  defp closed_world(card) do
    case Enum.find(Map.keys(card), fn key -> not MapSet.member?(@known_keys, key) end) do
      nil -> :ok
      key -> {:error, {:hor_e001, %{field: key, reason: :unknown_card_key, value: Map.get(card, key)}}}
    end
  end

  # --- law 2: exact-integer conservation (BCR-E012) ---------------------------

  defp integer_law(card) do
    Enum.find_value(@integer_fields, :ok, fn field ->
      case fetch_field(card, field) do
        nil -> nil
        value when is_integer(value) -> nil
        value -> {:error, {:bcr_e012, %{field: hd(field), reason: :exact_integer_required, value: value}}}
      end
    end)
  end

  # --- law 3: PccfV2 envelope / zero-vault disclosure (0xE549 semantics) ------

  defp envelope_law(card) do
    env = fetch_field(card, @field_envelope)

    cond do
      env == @envelope_bytes ->
        :ok

      is_integer(env) and env > @envelope_bytes ->
        {:error, {:pccf_len_vault_spill, %{field: hd(@field_envelope), reason: :pccfv2_envelope_or_vault_violation, value: env}}}

      true ->
        {:error, {:pccf_len_not_768, %{field: hd(@field_envelope), reason: :pccfv2_envelope_or_vault_violation, value: env}}}
    end
  end

  defp vault_law(card) do
    case fetch_field(card, @field_vault) do
      true ->
        :ok

      other ->
        {:error, {:pccf_len_vault_spill, %{field: hd(@field_vault), reason: :pccfv2_envelope_or_vault_violation, value: other}}}
    end
  end

  # --- law 4: Rule 5.4 / custody (HOR-E003) -----------------------------------

  defp fee_law(card) do
    split = fetch_field(card, @field_split)
    fee_structure = fetch_field(card, @field_fee_structure)
    custody = fetch_field(card, @field_custody)

    cond do
      split != 0 ->
        {:error, {:hor_e003, %{field: hd(@field_split), reason: :rule54_or_custody_breach, value: split}}}

      fee_structure != @flat_retainer ->
        {:error, {:hor_e003, %{field: hd(@field_fee_structure), reason: :rule54_or_custody_breach, value: fee_structure}}}

      custody != 0 ->
        {:error, {:hor_e003, %{field: hd(@field_custody), reason: :rule54_or_custody_breach, value: custody}}}

      true ->
        :ok
    end
  end

  # --- law 5: credential / identity / algorithm (HOR-E002) --------------------

  defp credential_law(card, now) do
    did = fetch_field(card, @field_agent_did)
    status = fetch_field(card, @field_credential_status)
    start_sec = fetch_field(card, @field_span_start)
    end_sec = fetch_field(card, @field_span_end)
    coverage = fetch_field(card, @field_coverage)

    cond do
      not (is_binary(did) and Regex.match?(@did_format, did)) ->
        {:error, hor_e002("agentDid", :invalid_agent_did, did)}

      status != @active_status ->
        {:error, hor_e002(hd(@field_credential_status), :credential_status_not_active, status)}

      is_nil(start_sec) or is_nil(end_sec) ->
        {:error, hor_e002(hd(@field_span_start), :missing_credential_interval, start_sec)}

      DateTime.compare(now, from_unix!(end_sec)) == :gt ->
        {:error, hor_e002(hd(@field_span_end), :expired_credential, end_sec)}

      DateTime.compare(now, from_unix!(start_sec)) == :lt ->
        {:error, hor_e002(hd(@field_span_start), :credential_interval_not_covering_now, start_sec)}

      coverage == nil ->
        {:error, hor_e002(hd(@field_coverage), :missing_liability_coverage, nil)}

      coverage <= 0 ->
        {:error, hor_e002(hd(@field_coverage), :coverage_not_positive, coverage)}

      true ->
        algorithm_law(card)
    end
  end

  defp algorithm_law(card) do
    alg = fetch_field(card, @field_digest_alg)
    sig = fetch_field(card, @field_signature_alg)

    cond do
      alg != @sha512 ->
        {:error, hor_e002(hd(@field_digest_alg), :algorithm_downgrade, alg)}

      sig != @ml_dsa_87 ->
        {:error, hor_e002(hd(@field_signature_alg), :algorithm_downgrade, sig)}

      true ->
        :ok
    end
  end

  defp hor_e002(field, reason, value), do: {:hor_e002, %{field: field, reason: reason, value: value}}

  defp from_unix!(secs) when is_integer(secs), do: DateTime.from_unix!(secs)

  defp fetch_field(card, keys) when is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(card, key) do
        {:ok, value} -> value
        :error -> nil
      end
    end)
  end
end
