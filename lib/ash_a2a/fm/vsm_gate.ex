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

  # RFC-SA2A-001 S42 provider hook: registers VsmGate codes absent from
  # `AshA2A.Semantic.Refusal.@mapping` (other codes such as `:fm_clip`,
  # `:canonical_float_forbidden`, and `:canonical_type_forbidden` are already
  # mapped there).
  @refusal_codes %{
    bcr_e018: :refused_bounds,
    breaker_open_tripped: :blocked_resource,
    breaker_probe_in_flight: :blocked_resource
  }

  @doc false
  def __sa2a_refusal_codes__, do: @refusal_codes

  @moduledoc """
  FM capability 5 / DoD gate 6 -- the VSM operator admission gate.

  PRD capability 5 (Autonomic Cybernetic FM RevOps Engine): the VSM loop
  "enforces Little's Law WIP ceilings ... and trips fail-closed circuit
  breakers ... without human intervention"; DoD gate 6 pins
  `operator_wip_ceiling = 1` for the autonomous loop. This module is the
  fail-closed admission classifier for that loop's operator station.

  Two call forms. The default ATOM FORM (the `:breaker` state atom, default
  `:closed`) is a pure function of its arguments: the clock is injected
  (`:now`, a `DateTime`), no wall-clock read, no process, no
  `Process.sleep`, no side effect anywhere. The LIVE FORM (`:breaker_pid`)
  additionally performs exactly ONE read-only `GenServer.call(pid, :status)`
  -- no wall-clock read, no `Process.sleep`, no state transition on the
  consulted server (an AshPPlan.Breaker, or any process answering `:status`
  with a map carrying a known `:state`); a dead pid exits (let-it-crash).
  In both forms the type laws below run BEFORE any process is contacted.

  REENTRANCY LAW (RFC-HWC-0001 §3.2): `admit/2` with `:breaker_pid` must
  NEVER run inside the consulted breaker process itself -- e.g. as that
  breaker's probe MFA, where a `GenServer.call` to self deadlocks. A probe
  collaborator consults this gate in ATOM form only.

  Three behavioural laws are evaluated in a deterministic order, first
  refusal wins:

  1. **Circuit-breaker precheck** -- atom form: a passed-in breaker state
     atom refuses while tripped: `:open` (the FM contract's spelling) and
     `:open_tripped` (the AshPPlan.Breaker open state witnessed by the
     BurnIn.Soak legs of court 11) refuse with the existing
     `:breaker_open_tripped` atom; `:closed` (the default: an absent
     breaker is no trip signal) admits. Live form: the single `:status`
     reply maps onto the same vocabulary -- `:closed` admits,
     `:open_tripped` refuses `:breaker_open_tripped` carrying the live
     state and the consulted pid as provenance, `:half_open_probe` refuses
     fail-closed with `:breaker_probe_in_flight`; any other reply (a
     non-map, a map without a known `:state`, or an unknown state atom --
     `:open` is atom-form-only vocabulary) is a malformed consult and
     refuses `:canonical_type_forbidden` with the reply as `:value`.
     Passing both the `:breaker` and `:breaker_pid` opts at one call site
     is an ambiguous source, refused fail-closed with
     `{:error, %{reason: :fm_clip, law: :ambiguous_breaker_source, ...}}`.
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
  consequence_kernel exact-integer law); `:breaker_pid` must be `nil` (the
  default) or a pid, else the typed `:canonical_type_forbidden` refusal.
  Every `:reason` atom is existing vocabulary: the interim FM band symbols,
  `:bcr_e018`, `:breaker_open_tripped`, `:breaker_probe_in_flight` (the
  consulted AshPPlan.Breaker's registered half-open atom, imported from the
  composed system's own refusal vocabulary), and the canonical_* atoms.
  Zero new wire codes, zero private HTTP IRIs, zero DCAT, zero Ash signals.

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
  state (default `:closed`), a live breaker pid (default `nil`; performs
  exactly one read-only `:status` consult), and an explicit exact-integer
  WIP ceiling override (default #{@default_wip_ceiling}, the DoD gate-6
  constant).
  """
  @type opt ::
          {:now, DateTime.t()}
          | {:breaker, breaker_state()}
          | {:breaker_pid, pid()}
          | {:wip_ceiling, pos_integer()}

  @typedoc "Admission report: the plane admitted and the Pacific-time date observed."
  @type admission :: %{plane: plane(), pt_date: Date.t()}

  @typedoc "Typed refusal map; every `:reason` is existing/interim vocabulary."
  @type refusal :: %{required(:reason) => atom(), optional(atom()) => term()}

  @typedoc "Verdict: `{:ok, admission}`, or a typed refusal."
  @type verdict :: {:ok, admission()} | {:error, refusal()}

  @doc """
  Dual-law VSM operator admission gate (the atom form pure; the
  `:breaker_pid` form performs exactly one read-only `:status` consult).

  Laws in evaluation order (first refusal wins): type laws (clock, plane,
  breaker source, exact integers) -> circuit-breaker precheck (atom form)
  or the single live `:status` consult (pid form) -> dual-plane clock law
  -> operator WIP ceiling. See the moduledoc for each law, for the live
  reply mapping, and for the reentrancy law: never run the `:breaker_pid`
  form inside the consulted breaker's own probe MFA.

  The live form consults the pid exactly once, after every type law has
  passed: the reply must be a map whose `:state` is `:closed` (admit),
  `:open_tripped` (refuse `:breaker_open_tripped` with the live state and
  the pid as provenance) or `:half_open_probe` (refuse
  `:breaker_probe_in_flight`); any other reply refuses
  `:canonical_type_forbidden` with the full reply as `:value`. Passing both
  `:breaker` and `:breaker_pid` opts refuses
  `{:error, %{reason: :fm_clip, law: :ambiguous_breaker_source, ...}}`
  before any process is contacted.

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
    with :ok <- opts_law(opts) do
      now = Keyword.get(opts, :now)
      plane = Map.get(request, :plane)
      active_wip = Map.get(request, :active_wip)
      breaker = Keyword.get(opts, :breaker, :closed)
      breaker_pid = Keyword.get(opts, :breaker_pid)

      both_breaker_opts? =
        Keyword.has_key?(opts, :breaker) and Keyword.has_key?(opts, :breaker_pid)

      wip_ceiling = Keyword.get(opts, :wip_ceiling, @default_wip_ceiling)

      with :ok <- clock_law(now),
           :ok <- atom_field_law(:plane, plane, @planes),
           :ok <- breaker_source_law(breaker, breaker_pid, both_breaker_opts?),
           :ok <- int_field_law(:active_wip, active_wip, 0),
           :ok <- int_field_law(:wip_ceiling, wip_ceiling, 1),
           :ok <- breaker_law(breaker, breaker_pid),
           :ok <- quiet_window_law(plane, now),
           :ok <- wip_ceiling_law(active_wip, wip_ceiling) do
        {:ok, %{plane: plane, pt_date: pt_date(now)}}
      end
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
    # Normalize to UTC first so non-UTC offsets (e.g. -08:00 or +14:00) do not
    # double-shift or cross calendar boundaries before applying the fixed UTC-8 offset.
    now_dt
    |> DateTime.to_unix(:second)
    |> DateTime.from_unix!(:second)
    |> DateTime.add(@pt_utc_offset_seconds, :second)
    |> DateTime.to_date()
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

  # Options list law: must be a well-formed keyword list with unique keys so
  # duplicate or malformed options cannot silently shadow earlier values.
  defp opts_law(opts) do
    if Keyword.keyword?(opts) do
      keys = Keyword.keys(opts)

      case keys -- Enum.uniq(keys) do
        [] ->
          :ok

        duplicates ->
          {:error,
           %{
             code: :fm_clip,
             reason: :fm_clip,
             law: :duplicate_opts,
             field: :opts,
             duplicates: Enum.uniq(duplicates)
           }}
      end
    else
      canonical_refusal(:canonical_type_forbidden, :opts, opts)
    end
  end

  # Injected-clock type law: DateTime only; a float literal is the typed
  # exact-integer refusal, any other type the type-class refusal.
  defp clock_law(%DateTime{}), do: :ok

  defp clock_law(value) when is_float(value),
    do: canonical_refusal(:canonical_float_forbidden, :now, value)

  defp clock_law(value),
    do: canonical_refusal(:canonical_type_forbidden, :now, value)

  # Exact-integer field law: exact integer >= minimum only; float refused as
  # canonical_float_forbidden, any other type as canonical_type_forbidden.
  defp int_field_law(_field, value, minimum) when is_integer(value) and value >= minimum, do: :ok

  defp int_field_law(field, value, _minimum) when is_float(value),
    do: canonical_refusal(:canonical_float_forbidden, field, value)

  defp int_field_law(field, value, _minimum),
    do: canonical_refusal(:canonical_type_forbidden, field, value)

  # Closed-vocabulary atom field law: anything outside the known atoms is a
  # typed refusal, never a raise. (:lists.member/2 -- not Kernel.in/2 --
  # because the vocabulary list arrives as a variable, and Kernel.in/2 with
  # a variable right side is not a lawful guard.)
  defp atom_field_law(_field, nil, _values),
    do: {:error, %{code: :fm_clip, reason: :fm_clip, law: :missing_atom_field}}

  # A non-atom value (e.g. the breaker passed as "open") is a precision/type
  # violation, distinct from a well-typed but unknown atom.
  defp atom_field_law(field, value, _values) when not is_atom(value),
    do: canonical_refusal(:canonical_type_forbidden, field, value)

  defp atom_field_law(_field, value, values) do
    if value in values,
      do: :ok,
      else:
        {:error, %{code: :fm_clip, reason: :fm_clip, law: :unknown_atom_field, value: value}}
  end

  # Shared constructor for canonical type/float refusal payloads.
  defp canonical_refusal(code, field, value) do
    {:error, %{code: code, reason: code, field: field, value: value}}
  end

  # Law 1 -- circuit-breaker precheck: a tripped breaker refuses everything.
  defp breaker_precheck(:closed), do: :ok

  defp breaker_precheck(state) when state in @open_breaker_states do
    {:error, %{code: :breaker_open_tripped, reason: :breaker_open_tripped, breaker: state}}
  end

  # Type law for both breaker opts, evaluated before any process is
  # contacted: the inert atom form and the live pid form are exclusive
  # sources -- both opts at one call site is an ambiguous source, refused
  # fail-closed; a live source must be a pid (nil = the atom form); an atom
  # source must be in the pinned @breaker_states vocabulary.
  defp breaker_source_law(_breaker, _breaker_pid, true),
    do: {:error, %{code: :fm_clip, reason: :fm_clip, law: :ambiguous_breaker_source}}

  defp breaker_source_law(breaker, nil, false),
    do: atom_field_law(:breaker, breaker, @breaker_states)

  defp breaker_source_law(_breaker, breaker_pid, false) when is_pid(breaker_pid), do: :ok

  defp breaker_source_law(_breaker, breaker_pid, false),
    do: canonical_refusal(:canonical_type_forbidden, :breaker_pid, breaker_pid)

  # Law 1 -- circuit-breaker precheck, dispatched on the source form. Atom
  # form: the pinned precheck vocabulary above, unchanged. Live form:
  # exactly ONE read-only :status consult of the given pid, mapped onto the
  # same vocabulary; anything outside the live contract (`:closed`,
  # `:open_tripped`, `:half_open_probe`) is a malformed reply and refuses
  # typed, fail-closed. Never called from inside the consulted breaker's
  # own process (reentrancy law, see the moduledoc).
  defp breaker_law(breaker, nil), do: breaker_precheck(breaker)

  defp breaker_law(_breaker, breaker_pid) when is_pid(breaker_pid) do
    case GenServer.call(breaker_pid, :status) do
      %{state: :closed} ->
        :ok

      %{state: :open_tripped} ->
        {:error,
         %{
           code: :breaker_open_tripped,
           reason: :breaker_open_tripped,
           breaker: :open_tripped,
           breaker_pid: breaker_pid
         }}

      %{state: :half_open_probe} ->
        {:error,
         %{
           code: :breaker_probe_in_flight,
           reason: :breaker_probe_in_flight,
           breaker: :half_open_probe,
           breaker_pid: breaker_pid
         }}

      status ->
        canonical_refusal(:canonical_type_forbidden, :breaker_pid, status)
    end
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
       code: :bcr_e018,
       reason: :bcr_e018,
       law: :operator_wip_ceiling,
       active_wip: active_wip,
       wip_ceiling: wip_ceiling
     }}
  end

  # ---- X07 ratified FM-RevOps hex binding (0xE561) ----------------------------

  @fm_hex_binding %{
    fm_clip: {:"0xE561", :am_clip},
    am_clip: {:"0xE561", :am_clip}
  }

  @doc "X07 ratified FM-RevOps hex-band binding for VSM amplitude holds (`0xE561`)."
  @spec hex_binding() :: %{atom() => {atom(), atom()}}
  def hex_binding, do: @fm_hex_binding

  @doc "Resolves `:fm_clip` / `:am_clip` to `{:ok, {:\"0xE561\", :am_clip}}`."
  @spec ratified_hex(atom()) :: {:ok, {atom(), atom()}} | :error
  def ratified_hex(code) when is_atom(code), do: Map.fetch(@fm_hex_binding, code)
  def ratified_hex(_), do: :error

  @doc """
  Evaluates `admit/2` and enriches `:fm_clip` refusals with ratified X07
  `:hex_code` (`:"0xE561"`) and `:ratified_symbol` (`:am_clip`) while preserving
  backwards-readable `:reason`.

  For `:s5_explore_hold` refusals, the existing integer `:code` (`58_704` =
  `0xE550`, mirrored from `Tai.Planes`) is retained for backwards compatibility
  alongside `:hex_code` (`:"0xE561"`) and `:ratified_symbol` (`:am_clip`).
  """
  @spec admit_ratified(request(), [opt()]) :: verdict()
  def admit_ratified(request, opts) do
    case admit(request, opts) do
      {:ok, _} = ok ->
        ok

      {:error, %{reason: reason} = refusal} ->
        case ratified_hex(reason) do
          {:ok, {hex, sym}} ->
            {:error, Map.merge(refusal, %{hex_code: hex, ratified_symbol: sym})}

          :error ->
            {:error, refusal}
        end
    end
  end
end
