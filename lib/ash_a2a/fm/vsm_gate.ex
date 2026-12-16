# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.FM.VsmGate do
  # Pinned constants must precede the moduledoc: the docs interpolate them,
  # and a module attribute is only readable after its definition.
  @default_wip_ceiling 1

  # 0xE550 (58704) -- the System-5 explore hold code pinned by Tai.Planes in
  # the tai repo. This module mirrors the Tai.Planes law and carries the code
  # as provenance DATA in the hold refusal; it is never emitted as a new wire
  # code (the FM PRD/ARD 0xE541-0xE545 band is collided and refused with the
  # interim symbolic atoms instead).
  @s5_explore_hold_code 0xE550

  # Pacific time pinned to fixed UTC-8 year-round: Tai.Planes' own disclosed
  # convention (see the DST seam table in Tai.Planes' moduledoc). The court
  # legs inject December instants, where the pinned offset is exact.
  @pt_utc_offset_seconds -8 * 3600

  # Date.day_of_week/1: 6 = Saturday, 7 = Sunday.
  @pt_quiet_days [6, 7]

  @planes [:system5_explore, :autonomous_hardening]
  @breaker_states [:closed, :open, :open_tripped]
  @open_breaker_states [:open, :open_tripped]

  @moduledoc """
  FM capability 5 / DoD gate 6 -- the pure VSM operator admission gate.

  PRD capability 5 (Autonomic Cybernetic FM RevOps Engine): the VSM loop
  "enforces Little's Law WIP ceilings ... and trips fail-closed circuit
  breakers ... without human intervention"; DoD gate 6 pins
  `operator_wip_ceiling = 1` for the autonomous loop. This module is the
  fail-closed admission classifier for that loop's operator station.

  `admit/2` is a pure function of its arguments: the clock is injected
  (`:now`, a `DateTime`), no wall-clock read, no process, no
  `Process.sleep`, no side effect anywhere. Three behavioural laws are
  evaluated in a deterministic order, first refusal wins:

  1. **Circuit-breaker precheck** -- a passed-in breaker state atom refuses
     while tripped: `:open` (the FM contract's spelling) and `:open_tripped`
     (the AshPPlan.Breaker open state witnessed by the BurnIn.Soak legs of
     court 11) refuse with the existing `:breaker_open_tripped` atom;
     `:closed` (the default: an absent breaker is no trip signal) admits.
  2. **Dual-plane clock law** -- mirrors the pinned Tai.Planes semantics.
     This module documents and reimplements the Tai.Planes verdict law as a
     pure local function; it does NOT import or depend on the tai repo.
     `now` is the injected clock; Pacific time is pinned to fixed UTC-8
     year-round (Tai.Planes' disclosed convention; during the PDT season the
     seam-hour divergence documented there applies here identically). The
     `:system5_explore` plane is held during the Saturday/Sunday Pacific
     quiet window with the interim symbolic atom `:fm_clip` (the ARD
     0xE541-0xE545 band is collided with the registered avec band; interim
     symbols are the lawful vocabulary, and the mirrored Tai.Planes hold
     code 0xE550 = 58704 is carried as data). `:autonomous_hardening`
     admits 24/7 -- court runs, hardening, receipt sealing and audit work
     are lawful inside the window.
  3. **Operator WIP ceiling** -- Little's Law at the operator station,
     DoD gate 6: `active_wip >= wip_ceiling` refuses with `:bcr_e018`
     (RFC-BCR-0001 Operational Workload Proxy, INV-OW-04 bounded WIP
     ceiling). Exact integers only; the ceiling defaults to
     #{@default_wip_ceiling} and applies on both planes.

  Type laws run before every behavioural law: `:now` must be a `DateTime`
  (a float literal is the typed `:canonical_float_forbidden` refusal; any
  other non-DateTime is `:canonical_type_forbidden`); `:active_wip` must be
  an exact non-negative integer and `:wip_ceiling` an exact positive
  integer (floats refuse with `:canonical_float_forbidden` per the
  consequence_kernel exact-integer law). Every `:reason` atom is existing
  vocabulary: the interim FM band symbols, `:bcr_e018`,
  `:breaker_open_tripped`, and the canonical_* atoms. Zero new wire codes,
  zero private HTTP IRIs, zero DCAT, zero Ash signals.

  A non-map request or non-list opts raises `FunctionClauseError`
  (let-it-crash; the supervisor owns retries).
  """

  @moduledoc since: "26.12.15"

  @typedoc "Admission plane (Tai.Planes-shaped, mirrored locally, not imported)."
  @type plane :: :system5_explore | :autonomous_hardening

  @typedoc "Breaker precheck state: `:closed`, or an open state (`:open` / `:open_tripped`)."
  @type breaker_state :: :closed | :open | :open_tripped

  @typedoc "Observed operational state at the injected instant."
  @type request :: %{required(:plane) => plane(), required(:active_wip) => non_neg_integer()}

  @typedoc """
  Gate options: the injected clock (`:now`, required), the breaker precheck
  state (default `:closed`), an explicit exact-integer WIP ceiling override
  (default #{@default_wip_ceiling}, the DoD gate-6 constant).
  """
  @type opt :: {:now, DateTime.t()} | {:breaker, breaker_state()} | {:wip_ceiling, pos_integer()}

  @typedoc "Admission report: the plane admitted and the Pacific-time date observed."
  @type admission :: %{plane: plane(), pt_date: Date.t()}

  @typedoc "Typed refusal map; every `:reason` is existing/interim vocabulary."
  @type refusal :: %{required(:reason) => atom(), optional(atom()) => term()}

  @typedoc "Verdict: `{:ok, admission}`, or a typed refusal."
  @type verdict :: {:ok, admission()} | {:error, refusal()}

  @doc """
  Pure dual-law VSM operator admission gate.

  Laws in evaluation order (first refusal wins): type laws (clock, plane,
  breaker state, exact integers) -> circuit-breaker precheck -> dual-plane
  clock law -> operator WIP ceiling. See the moduledoc for each law.

  Returns `{:ok, %{plane: plane, pt_date: date}}` on admission -- `:pt_date`
  is the Pacific-time calendar date observed at the injected instant (fixed
  UTC-8, mirrored law) -- or `{:error, refusal}`.

  ## Examples

      iex> {:ok, admitted} =
      ...>   AshA2A.FM.VsmGate.admit(%{plane: :system5_explore, active_wip: 0},
      ...>     now: ~U[2026-12-15T18:00:00Z]
      ...>   )
      iex> {admitted.plane, admitted.pt_date}
      {:system5_explore, ~D[2026-12-15]}

      iex> {:error, hold} =
      ...>   AshA2A.FM.VsmGate.admit(%{plane: :system5_explore, active_wip: 0},
      ...>     now: ~U[2026-12-19T18:00:00Z]
      ...>   )
      iex> {hold.reason, hold.law, hold.code, hold.pt_date}
      {:fm_clip, :s5_explore_hold, 58704, ~D[2026-12-19]}

      iex> {:error, refusal} =
      ...>   AshA2A.FM.VsmGate.admit(%{plane: :autonomous_hardening, active_wip: 0},
      ...>     now: ~U[2026-12-15T18:00:00Z], breaker: :open
      ...>   )
      iex> {refusal.reason, refusal.breaker}
      {:breaker_open_tripped, :open}

      iex> {:error, refusal} =
      ...>   AshA2A.FM.VsmGate.admit(%{plane: :system5_explore, active_wip: 1},
      ...>     now: ~U[2026-12-15T18:00:00Z]
      ...>   )
      iex> {refusal.reason, refusal.active_wip, refusal.wip_ceiling}
      {:bcr_e018, 1, 1}

      iex> {:error, refusal} =
      ...>   AshA2A.FM.VsmGate.admit(%{plane: :system5_explore, active_wip: 0}, now: 1.5)
      iex> refusal.reason
      :canonical_float_forbidden

  """
  @doc since: "26.12.15"
  @spec admit(request(), [opt()]) :: verdict()
  def admit(request, opts) when is_map(request) and is_list(opts) do
    now = Keyword.get(opts, :now)
    plane = Map.get(request, :plane)
    active_wip = Map.get(request, :active_wip)
    breaker = Keyword.get(opts, :breaker, :closed)
    wip_ceiling = Keyword.get(opts, :wip_ceiling, @default_wip_ceiling)

    with :ok <- clock_law(now),
         :ok <- atom_field_law(:plane, plane, @planes),
         :ok <- atom_field_law(:breaker, breaker, @breaker_states),
         :ok <- int_field_law(:active_wip, active_wip, 0),
         :ok <- int_field_law(:wip_ceiling, wip_ceiling, 1),
         :ok <- breaker_precheck(breaker),
         :ok <- quiet_window_law(plane, now),
         :ok <- wip_ceiling_law(active_wip, wip_ceiling) do
      {:ok, %{plane: plane, pt_date: pt_date(now)}}
    end
  end

  @doc """
  The Pacific-time calendar date observed at `now_dt` (fixed UTC-8 offset,
  mirrored from Tai.Planes).

  ## Examples

      iex> AshA2A.FM.VsmGate.pt_date(~U[2026-12-20T07:59:00Z])
      ~D[2026-12-19]

  """
  @doc since: "26.12.15"
  @spec pt_date(DateTime.t()) :: Date.t()
  def pt_date(%DateTime{} = now_dt) do
    now_dt |> DateTime.add(@pt_utc_offset_seconds, :second) |> DateTime.to_date()
  end

  @doc """
  Whether `now_dt` falls inside the weekend Pacific-time quiet window
  (Saturday/Sunday after converting to PT with the fixed UTC-8 offset),
  mirroring Tai.Planes.

  ## Examples

      iex> AshA2A.FM.VsmGate.quiet_window_pt?(~U[2026-12-19T18:00:00Z])
      true

      iex> AshA2A.FM.VsmGate.quiet_window_pt?(~U[2026-12-15T18:00:00Z])
      false

  """
  @doc since: "26.12.15"
  @spec quiet_window_pt?(DateTime.t()) :: boolean()
  def quiet_window_pt?(%DateTime{} = now_dt) do
    Date.day_of_week(pt_date(now_dt)) in @pt_quiet_days
  end

  # -- law implementations (private, pure)

  # Injected-clock type law: DateTime only; a float literal is the typed
  # exact-integer refusal, any other type the type-class refusal.
  defp clock_law(%DateTime{}), do: :ok

  defp clock_law(value) when is_float(value),
    do: {:error, %{reason: :canonical_float_forbidden, field: :now, value: value}}

  defp clock_law(value),
    do: {:error, %{reason: :canonical_type_forbidden, field: :now, value: value}}

  # Exact-integer field law: exact integer >= minimum only; float refused as
  # canonical_float_forbidden, any other type as canonical_type_forbidden.
  defp int_field_law(_field, value, minimum) when is_integer(value) and value >= minimum, do: :ok

  defp int_field_law(field, value, _minimum) when is_float(value),
    do: {:error, %{reason: :canonical_float_forbidden, field: field, value: value}}

  defp int_field_law(field, value, _minimum),
    do: {:error, %{reason: :canonical_type_forbidden, field: field, value: value}}

  # Closed-vocabulary atom field law: anything outside the known atoms is a
  # typed refusal, never a raise. (:lists.member/2 -- not Kernel.in/2 --
  # because the vocabulary list arrives as a variable, and Kernel.in/2 with
  # a variable right side is not a lawful guard.)
  defp atom_field_law(_field, nil, _values),
    do: {:error, %{reason: :fm_clip, law: :missing_atom_field}}

  # A non-atom value (e.g. the breaker passed as "open") is a precision/type
  # violation, distinct from a well-typed but unknown atom.
  defp atom_field_law(field, value, _values) when not is_atom(value),
    do: {:error, %{reason: :canonical_type_forbidden, field: field, value: value}}

  defp atom_field_law(_field, value, values) do
    if value in values,
      do: :ok,
      else: {:error, %{reason: :fm_clip, law: :unknown_atom_field, value: value}}
  end

  # Law 1 -- circuit-breaker precheck: a tripped breaker refuses everything.
  defp breaker_precheck(:closed), do: :ok

  defp breaker_precheck(state) when state in @open_breaker_states do
    {:error, %{reason: :breaker_open_tripped, breaker: state}}
  end

  # Law 2 -- dual-plane clock law (mirrors Tai.Planes, import-free):
  # :autonomous_hardening admits 24/7; :system5_explore holds during the PT
  # weekend quiet window (fixed UTC-8).
  defp quiet_window_law(:autonomous_hardening, %DateTime{}), do: :ok

  defp quiet_window_law(:system5_explore, %DateTime{} = now) do
    if quiet_window_pt?(now) do
      {:error,
       %{
         reason: :fm_clip,
         law: :s5_explore_hold,
         code: @s5_explore_hold_code,
         plane: :system5_explore,
         pt_date: pt_date(now)
       }}
    else
      :ok
    end
  end

  # Law 3 -- operator WIP ceiling (Little's Law, DoD gate 6): at-or-above
  # the exact-integer ceiling refuses (BCR-E018 Operational Workload Proxy).
  defp wip_ceiling_law(active_wip, wip_ceiling) when active_wip < wip_ceiling, do: :ok

  defp wip_ceiling_law(active_wip, wip_ceiling) do
    {:error,
     %{
       reason: :bcr_e018,
       law: :operator_wip_ceiling,
       active_wip: active_wip,
       wip_ceiling: wip_ceiling
     }}
  end
end
