# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.BCR.Airlock do
  @moduledoc """
  `RFC-BCR-0001` base-sections Zero-Persuasion Detachment-Filter Airlock
  (Level 2 `BCR-DETACHMENT-AIRLOCK` intake + outbound anti-solicitation gate,
  shadow->sovereign promotion gate, and non-custodial capability-lease
  validation) (`W-C2` / lane `L4-BCR-AIRLOCK`).

  Strictly scoped to the base sections on detachment + quarantine: ZERO
  `A1` V-TAS / 1-Safe Petri / T6 UI / deferred OSIRIS band code (`B-9`
  deferred), zero floats, zero clocks read from the wall (every time
  comparison is against an injected integer `:now`), and zero retries:

  - `intake/2` evaluates the 4-point Equal Business Stature first-touch gate
    (`:authority`, `:cutover`, `:advisors`, `:commercial`). 4/4 admits
    `:detached_ready`; any fewer is terminally parked (`BCR-E007`,
    `ATTACHED_PARKED`) with the exact `:failed_points` list.
  - `park_once/2` records the one canonical terminal parking notice against
    the counterparty in the passed park state. Any second outreach attempt
    through `intake/2` or `park_once/2` refuses with `BCR-E007` (zero
    retries, zero operator escalation).
  - `outbound_gate/2` admits a dossier delivery only on a counterparty
    `:pull_event` provenance or a valid, unexpired, target-matching
    Warm-Introduction Token (`BCR-E008` otherwise; zero bytes sent).
  - `promote/2` refuses any shadow->sovereign promotion carrying the
    `SHADOW_ADVISORY_ONLY` assurance tier or `sovereign_authority: false`
    (`BCR-E025`), and requires fresh live-ledger proof opts carrying a
    canonical `ni:///sha-512;` digest (`BCR-E006` otherwise).
  - `validate_lease/1` enforces the non-custodial conservation laws:
    `custody_balance_minor_units == 0` and `platformFeeSplitBps == 0`
    (`BCR-E010`), all minor units exact integers (`BCR-E012` on any float).

  Canonical digests are 86-char unpadded Base64url `ni:///sha-512;` decoded
  through `AshA2A.Genesis.DigestCanon`. Pure functions only: no process
  state, no wall clock, no I/O. Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  alias AshA2A.Genesis.DigestCanon
  alias AshA2A.Sovereign.ReceiptSeal

  @shadow_tier "urn:oid:2.999.obs.tier.SHADOW_ADVISORY_ONLY"

  @stature_points [:authority, :cutover, :advisors, :commercial]

  @custody_key :custody_balance_minor_units
  @split_key :platformFeeSplitBps

  @typedoc "Passed park state: counterparty -> the single terminal parking notice."
  @type park_state :: map()

  @typedoc "Failed intake: terminally parked with the exact failed stature points."
  @type parked_refusal :: %{
          required(:outcome) => :attached_parked,
          required(:refusal) => :bcr_e007,
          required(:failed_points) => [atom()]
        }

  # ----------------------------------------------------------------------------
  # (a) 4-point Equal Business Stature intake + park-once (BCR-E007)
  # ----------------------------------------------------------------------------

  @doc """
  Classifies one inbound counterparty request through the 4-point Equal
  Business Stature first-touch gate against the passed park state.

  The request map carries four boolean answers under `:authority`,
  `:cutover`, `:advisors`, `:commercial`. 4/4 `true` admits
  `{:ok, :detached_ready}`. Any fewer is terminally parked:
  `{:error, %{outcome: :attached_parked, failed_points: [...],
  refusal: :bcr_e007}}` — the `:failed_points` list is exact and ordered.

  A counterparty already recorded in `park_state` (a prior `park_once/2`)
  is refused on any second outreach attempt with `:park_once_exhausted:
  true` and `:retries: 0` — zero retries, zero operator escalation
  (`BCR-E007`). Any float anywhere in the request is a typed `BCR-E012`
  precision refusal, never an answer.
  """
  @doc since: "26.12.15"
  @spec intake(term(), park_state()) :: {:ok, :detached_ready} | {:error, map()}
  def intake(request, park_state)

  def intake(request, park_state) when is_map(request) and is_map(park_state) do
    cond do
      ReceiptSeal.contains_float?(request) ->
        {:error, %{outcome: :refused, refusal: :bcr_e012, failed_points: []}}

      already_parked?(park_state, request) ->
        {:error,
         %{
           outcome: :attached_parked,
           refusal: :bcr_e007,
           failed_points: [],
           park_once_exhausted: true,
           notices: 1,
           retries: 0
         }}

      true ->
        failed = Enum.filter(@stature_points, fn point -> Map.get(request, point) != true end)

        if failed == [] do
          {:ok, :detached_ready}
        else
          {:error, %{outcome: :attached_parked, failed_points: failed, refusal: :bcr_e007}}
        end
    end
  end

  def intake(_request, _park_state), do: {:error, %{outcome: :refused, refusal: :bcr_e012}}

  @doc """
  Records the ONE canonical terminal parking notice for the request's
  counterparty into the passed park state.

  First park for a counterparty returns `{:ok, new_state}` carrying the
  notice (`notices: 1`, `retries: 0`). Any second outreach attempt for an
  already-parked counterparty refuses with `{:error, :bcr_e007}` — the
  notice is emitted at most once and no retry, nudge, or escalation is
  ever performed (`BCR-E007`, zero-persuasion finite bound).
  """
  @doc since: "26.12.15"
  @spec park_once(term(), term()) :: {:ok, park_state()} | {:error, :bcr_e007}
  def park_once(park_state, request)

  def park_once(park_state, request) when is_map(park_state) and is_map(request) do
    key = Map.get(request, :counterparty)

    if non_empty_binary?(key) and not Map.has_key?(park_state, key) do
      {:ok, Map.put(park_state, key, %{outcome: :attached_parked, refusal: :bcr_e007, notices: 1, retries: 0})}
    else
      {:error, :bcr_e007}
    end
  end

  def park_once(_park_state, _request), do: {:error, :bcr_e007}

  # ----------------------------------------------------------------------------
  # (b) outbound anti-solicitation gate (BCR-E008)
  # ----------------------------------------------------------------------------

  @doc """
  Gates one outbound dossier delivery (`BCR-E008`).

  Admission requires either provenance `:pull_event` on the delivery map,
  or a valid Warm-Introduction Token map under `:warm_intro` that is (1)
  addressed to the delivery's exact `:target`, (2) unexpired against the
  INJECTED integer `opts[:now]` (`now < expires_at`, both exact integers —
  the wall clock is never read), and (3) carrying a well-formed
  `:token_ni` canonical `ni:///sha-512;` digest.

  Every other shape refuses `{:error, :bcr_e008}` — zero bytes sent. A
  float anywhere in the delivery or token is a typed `BCR-E012` precision
  refusal.
  """
  @doc since: "26.12.15"
  @spec outbound_gate(term(), keyword()) :: {:ok, :outbound_admitted} | {:error, :bcr_e008 | :bcr_e012}
  def outbound_gate(delivery, opts \\ [])

  def outbound_gate(delivery, opts) when is_map(delivery) and is_list(opts) do
    cond do
      ReceiptSeal.contains_float?(delivery) ->
        {:error, :bcr_e012}

      Map.get(delivery, :provenance) == :pull_event ->
        {:ok, :outbound_admitted}

      true ->
        warm_intro_gate(delivery, opts)
    end
  end

  def outbound_gate(_delivery, _opts), do: {:error, :bcr_e008}

  defp warm_intro_gate(delivery, opts) do
    token = Map.get(delivery, :warm_intro)
    now = Keyword.get(opts, :now)

    cond do
      not is_map(token) ->
        {:error, :bcr_e008}

      not valid_warm_intro_target?(token, delivery) ->
        {:error, :bcr_e008}

      not is_integer(now) or not is_integer(Map.get(token, :expires_at)) or now >= Map.get(token, :expires_at) ->
        {:error, :bcr_e008}

      malformed_token_digest?(token) ->
        {:error, :bcr_e008}

      true ->
        {:ok, :outbound_admitted}
    end
  end

  # :token_ni must be present as a binary and decode as a canonical 86-char
  # unpadded Base64url ni:///sha-512; digest (RFC 6920) via DigestCanon.
  defp malformed_token_digest?(token) do
    case Map.get(token, :token_ni) do
      ni when is_binary(ni) ->
        not match?({:ok, <<_::size(512)>>}, DigestCanon.decode(ni))

      _other ->
        true
    end
  end

  # ----------------------------------------------------------------------------
  # (c) shadow -> sovereign promotion gate (BCR-E006 / BCR-E025)
  # ----------------------------------------------------------------------------

  @doc """
  Gates a shadow->sovereign promotion delta into a Sovereign Entity
  Compartment (`O*_E`).

  Refuses any delta carrying `assurance_tier ==
  "urn:oid:2.999.obs.tier.SHADOW_ADVISORY_ONLY"` or
  `sovereign_authority: false` with `{:error, :bcr_e025}` (shadow estimate
  authority leak; `O*_E` untouched). Requires fresh live-ledger proof opts:
  `opts[:live_ledger_verified] == true` AND `opts[:live_ledger_proof_ni]`
  decoding as a canonical `ni:///sha-512;` digest — anything else refuses
  `{:error, :bcr_e006}` (promotion without fresh live-ledger verification).
  Any float in the delta is a typed `BCR-E012` refusal.

  On success returns `{:ok, :sovereign_promoted}`.
  """
  @doc since: "26.12.15"
  @spec promote(term(), keyword()) :: {:ok, :sovereign_promoted} | {:error, :bcr_e006 | :bcr_e012 | :bcr_e025}
  def promote(delta, opts \\ [])

  def promote(delta, opts) when is_map(delta) and is_list(opts) do
    cond do
      ReceiptSeal.contains_float?(delta) ->
        {:error, :bcr_e012}

      Map.get(delta, :assurance_tier) == @shadow_tier or Map.get(delta, :sovereign_authority) !== true ->
        {:error, :bcr_e025}

      true ->
        live_ledger_gate(opts)
    end
  end

  def promote(_delta, _opts), do: {:error, :bcr_e012}

  defp live_ledger_gate(opts) do
    proof_ni = Keyword.get(opts, :live_ledger_proof_ni)

    if Keyword.get(opts, :live_ledger_verified) == true and
         match?({:ok, <<_::size(512)>>}, DigestCanon.decode(proof_ni)) do
      {:ok, :sovereign_promoted}
    else
      {:error, :bcr_e006}
    end
  end

  # ----------------------------------------------------------------------------
  # (d) non-custodial capability-lease validation (BCR-E010 / BCR-E012)
  # ----------------------------------------------------------------------------

  @doc """
  Validates one capability-lease commercial-terms map (`BCR-E010` /
  `BCR-E012`).

  The non-custodial conservation law requires
  `custody_balance_minor_units == 0` AND `platformFeeSplitBps == 0`
  (percentage-of-assets brokerage is refused) — violations refuse
  `{:error, :bcr_e010}`. Every minor unit must be an EXACT integer: any
  float anywhere in the lease, or a non-integer minor-unit value, refuses
  `{:error, :bcr_e012}`. On success returns `{:ok, :lease_admitted}`;
  the lease is never mutated.
  """
  @doc since: "26.12.15"
  @spec validate_lease(term()) :: {:ok, :lease_admitted} | {:error, :bcr_e010 | :bcr_e012}
  def validate_lease(lease)

  def validate_lease(lease) when is_map(lease) do
    custody = Map.get(lease, @custody_key)
    split = Map.get(lease, @split_key)

    cond do
      ReceiptSeal.contains_float?(lease) ->
        {:error, :bcr_e012}

      not is_integer(custody) or not is_integer(split) ->
        {:error, :bcr_e012}

      custody != 0 or split != 0 ->
        {:error, :bcr_e010}

      true ->
        {:ok, :lease_admitted}
    end
  end

  def validate_lease(_lease), do: {:error, :bcr_e012}

  # ----------------------------------------------------------------------------
  # internal helpers
  # ----------------------------------------------------------------------------

  defp already_parked?(park_state, request) do
    key = Map.get(request, :counterparty)
    non_empty_binary?(key) and Map.has_key?(park_state, key)
  end

  defp valid_warm_intro_target?(token, delivery) do
    token_target = Map.get(token, :target)
    delivery_target = Map.get(delivery, :target)

    non_empty_binary?(token_target) and non_empty_binary?(delivery_target) and
      token_target == delivery_target
  end

  defp non_empty_binary?(value) when is_binary(value) and byte_size(value) > 0, do: true
  defp non_empty_binary?(_value), do: false
end
