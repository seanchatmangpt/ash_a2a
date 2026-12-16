# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.FM.Lattice do
  @moduledoc """
  FM RevOps Engine PRD capability 3: zero-meeting 5-axis Cartesian lattice
  routing (`ARDPRD_FM_REVOPS_ENGINE.md` functional capability 3, invariants
  `ARD-INV-03`..`ARD-INV-07`; W-FM lane L2-FM-LATTICE).

  `route/2` takes a 5-axis Cartesian coordinate (a 5-tuple or 5-element list
  of exact integers, each axis enumerated 1..5) and deterministically compiles
  the read-only vertical dossier `%{vertical: ..., gates: [...], lease_terms:
  %{...}, digest: "ni:///sha-512;..."}` for the routed cell. The dossier is
  content-addressed: `:digest` is the canonical RFC 6920 `ni` form (via
  `AshA2A.Genesis.DigestCanon.encode_canon/1`) of the SHA-512 of a
  deterministic serialization of the dossier content, so one coordinate is
  one dossier and the list and tuple forms of one coordinate compile
  byte-identical dossiers.

  Axis law: each of the five axes is governed by one FM ingress gate, and the
  axis value is the enumerated routing position (1..5) on that axis:

  | axis        | gate atom       | ARD invariant (collided hex)  |
  |-------------|-----------------|-------------------------------|
  | `:amplitude`  | `:fm_clip`        | `ARD-INV-03` (`0xE541`, collided) |
  | `:stations`   | `:station_floor`  | `ARD-INV-04` (`0xE542`, collided) |
  | `:custom`     | `:zero_custom`    | `ARD-INV-05` (`0xE543`, collided) |
  | `:horizon`    | `:horizon_trap`   | `ARD-INV-06` (`0xE544`, collided) |
  | `:settlement` | `:custody_breach` | `ARD-INV-07` (`0xE545`, collided) |

  Hex-band collision law: the FM ARD's `0xE541`-`0xE545` are COLLIDED with
  the registered avec band (operator decision B-9 pending), so the hex codes
  are never emitted at runtime; the symbolic gate atoms above are the interim
  vocabulary, and exactness refusals ride the registered `bcr_e012` precision
  law (`AshA2A.ConsequenceKernel.RefusalCodes`).

  Refusal laws (each one witnessed through `route/2` itself):

  - a missing axis (fewer or more than 5 coordinates) or a non-list/tuple
    coordinate shape -> `{:error, %{code: :bcr_e012, detail:
    :fm_lattice_not_five_axes}}`;
  - a float or other non-integer axis value -> `{:error, %{code: :bcr_e012,
    detail: :fm_lattice_axis_not_exact_integer, axis: ..., value: ...}}`
    naming the first offending axis;
  - an out-of-range integer axis (outside 1..5) -> `{:error, %{code:
    <axis gate atom>, detail: :fm_lattice_axis_out_of_range, axis: ...,
    value: ...}}` — the governed axis' own gate atom is the code, so each of
    the five interim FM atoms is a refusal code of this router;
  - a non-keyword-list `opts` -> `{:error, %{code: :bcr_e012, detail:
    :fm_lattice_opts_invalid}}`.

  Purity contract: a pure function of its arguments; no process state, no
  clock, no I/O, exact integers only (a float is a typed refusal, never a
  value). Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  alias AshA2A.Genesis.DigestCanon

  @axis_min 1
  @axis_max 5
  @digest_domain "fm-lattice-v1"

  @axes [:amplitude, :stations, :custom, :horizon, :settlement]

  @axis_gates %{
    amplitude: :fm_clip,
    stations: :station_floor,
    custom: :zero_custom,
    horizon: :horizon_trap,
    settlement: :custody_breach
  }

  @typedoc "One exact-integer lattice coordinate: five axes, each enumerated 1..5."
  @type axis_tuple :: {1..5, 1..5, 1..5, 1..5, 1..5}

  @typedoc "A governed axis of the lattice."
  @type axis :: :amplitude | :stations | :custom | :horizon | :settlement

  @typedoc """
  Symbolic interim FM gate atom (ARD-INV-03..07). The 0xE541-0xE545 hex band
  is collided and never emitted; these atoms are the interim vocabulary.
  """
  @type gate_atom ::
          :fm_clip | :station_floor | :zero_custom | :horizon_trap | :custody_breach

  @typedoc "One Gate-2 dossier row: the governed axis, its routed value, its gate."
  @type gate_row :: %{
          required(:axis) => axis(),
          required(:value) => 1..5,
          required(:gate) => gate_atom()
        }

  @typedoc "Flat non-custodial P28-SIL lease terms compiled from the settlement axis."
  @type lease_terms :: %{
          required(:p28_sil) => true,
          required(:custody_cents) => 0,
          required(:settlement_axis) => 1..5,
          required(:flat_fee_bps) => 100..500
        }

  @typedoc "Compiled vertical dossier, content-addressed by a canonical ni digest."
  @type dossier :: %{
          required(:vertical) => axis_tuple(),
          required(:gates) => [gate_row(), ...],
          required(:lease_terms) => lease_terms(),
          required(:digest) => String.t()
        }

  @typedoc "Typed refusal carrying a registered or interim code atom plus a detail atom."
  @type refusal ::
          {:error,
           %{
             required(:code) => atom(),
             required(:detail) => atom(),
             optional(atom()) => term()
           }}

  @doc """
  Routes an exact-integer 5-axis coordinate through the Cartesian lattice and
  compiles the read-only vertical dossier for the routed cell.

  `coords` is a 5-tuple or 5-element list of exact integers, each 1..5;
  `opts` is reserved for callers and must be a keyword list. Deterministic:
  the same coordinate compiles the same dossier (the list and tuple forms of
  one coordinate are the same dossier). Content-addressed: `:digest` is the
  canonical `ni:///sha-512;` form of the serialized dossier content, so a
  single-axis perturbation always moves the digest.

      iex> {:ok, d} = AshA2A.FM.Lattice.route({1, 2, 3, 4, 5})
      iex> d.vertical
      {1, 2, 3, 4, 5}

      iex> {:ok, d} = AshA2A.FM.Lattice.route({1, 2, 3, 4, 5})
      iex> Enum.map(d.gates, & &1.gate)
      [:fm_clip, :station_floor, :zero_custom, :horizon_trap, :custody_breach]

      iex> {:ok, d} = AshA2A.FM.Lattice.route({1, 2, 3, 4, 5})
      iex> d.lease_terms.custody_cents
      0

      iex> {:ok, d} = AshA2A.FM.Lattice.route({1, 2, 3, 4, 5})
      iex> String.starts_with?(d.digest, "ni:///sha-512;")
      true

      iex> AshA2A.FM.Lattice.route({1, 2, 3, 4, 6})
      {:error, %{axis: :settlement, code: :custody_breach, detail: :fm_lattice_axis_out_of_range, value: 6}}

      iex> AshA2A.FM.Lattice.route({1.0, 2, 3, 4, 5})
      {:error, %{axis: :amplitude, code: :bcr_e012, detail: :fm_lattice_axis_not_exact_integer, value: 1.0}}

      iex> AshA2A.FM.Lattice.route({1, 2, 3, 4})
      {:error, %{code: :bcr_e012, detail: :fm_lattice_not_five_axes}}

  """
  @doc since: "26.12.15"
  @spec route(term(), keyword()) :: {:ok, dossier()} | refusal()
  def route(coords, opts \\ [])

  def route(coords, opts) when is_list(opts) do
    with {:ok, tuple} <- five_axes(coords),
         :ok <- exact_axes(tuple),
         :ok <- ranged_axes(tuple) do
      {:ok, dossier(tuple)}
    end
  end

  def route(_coords, _opts) do
    {:error, %{code: :bcr_e012, detail: :fm_lattice_opts_invalid}}
  end

  # ---- internal helpers ----------------------------------------------------

  defp five_axes(coords) when is_tuple(coords) and tuple_size(coords) == 5, do: {:ok, coords}

  defp five_axes(coords) when is_list(coords), do: five_axes(List.to_tuple(coords))

  defp five_axes(_other), do: {:error, %{code: :bcr_e012, detail: :fm_lattice_not_five_axes}}

  defp exact_axes(tuple) do
    values = Tuple.to_list(tuple)

    case Enum.find_index(values, &(not is_integer(&1))) do
      nil ->
        :ok

      idx ->
        {:error,
         %{
           code: :bcr_e012,
           detail: :fm_lattice_axis_not_exact_integer,
           axis: axis_at(idx),
           value: Enum.fetch!(values, idx)
         }}
    end
  end

  defp ranged_axes(tuple) do
    values = Tuple.to_list(tuple)

    case Enum.find_index(values, fn v -> v < @axis_min or v > @axis_max end) do
      nil ->
        :ok

      idx ->
        axis = axis_at(idx)

        {:error,
         %{
           code: axis_gate(axis),
           detail: :fm_lattice_axis_out_of_range,
           axis: axis,
           value: Enum.fetch!(values, idx)
         }}
    end
  end

  defp axis_at(idx), do: Enum.fetch!(@axes, idx)

  defp axis_gate(axis), do: Map.fetch!(@axis_gates, axis)

  defp dossier(tuple) do
    gates =
      @axes
      |> Enum.with_index()
      |> Enum.map(fn {axis, idx} ->
        %{axis: axis, value: elem(tuple, idx), gate: axis_gate(axis)}
      end)

    settlement = elem(tuple, 4)

    lease_terms = %{
      p28_sil: true,
      custody_cents: 0,
      settlement_axis: settlement,
      flat_fee_bps: settlement * 100
    }

    dossier = %{vertical: tuple, gates: gates, lease_terms: lease_terms}
    Map.put(dossier, :digest, dossier_digest(dossier))
  end

  defp dossier_digest(%{gates: gates, lease_terms: lease_terms}) do
    gate_rows =
      Enum.map(gates, fn %{axis: axis, value: value, gate: gate} ->
        ["|", Atom.to_string(axis), "=", Integer.to_string(value), ":", Atom.to_string(gate)]
      end)

    lease = [
      "|p28_sil=",
      Atom.to_string(lease_terms.p28_sil),
      "|custody_cents=",
      Integer.to_string(lease_terms.custody_cents),
      "|settlement_axis=",
      Integer.to_string(lease_terms.settlement_axis),
      "|flat_fee_bps=",
      Integer.to_string(lease_terms.flat_fee_bps)
    ]

    bytes = IO.iodata_to_binary([@digest_domain, gate_rows, lease])

    {:ok, ni} = DigestCanon.encode_canon(:crypto.hash(:sha512, bytes))
    ni
  end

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

  @doc "Resolves an FM lattice gate atom to its ratified `{hex_code, ratified_symbol}`."
  @spec ratified_hex(atom()) :: {:ok, {atom(), atom()}} | :error
  def ratified_hex(code) when is_atom(code), do: Map.fetch(@fm_hex_binding, code)
  def ratified_hex(_), do: :error

  @doc """
  Routes via `route/2` and enriches FM out-of-range refusals with ratified X07
  `:hex_code` (`:"0xE561"`..`:"0xE565"`) and `:ratified_symbol` while preserving
  backwards-readable `:code`.
  """
  @spec route_ratified(term(), keyword()) :: {:ok, dossier()} | {:error, map()}
  def route_ratified(coords, opts \\ []) do
    case route(coords, opts) do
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
