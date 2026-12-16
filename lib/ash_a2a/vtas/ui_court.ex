# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Vtas.UiCourt do
  @moduledoc """
  `RFC-BCR-0001` Amendment A1 T6 SHACL UI layout court over plain sandbox UI
  maps (`W-C3` lane L3-UI-COURT; §13.17 `t6_ui_shapes.ttl` semantics, court
  rules G1-G4 plus the ergonomics and V-TAS grammar locks of the
  `InteractiveControlShape`).

  Pure exact-integer geometry (zero floats, zero clocks, zero I/O). The
  subject of every check is a plain screen map mirroring the pinned opaque
  OID registry (`urn:oid:2.999.ui.*` / `urn:oid:2.999.sec.*`) of §13.17 --
  never a private HTTP namespace. Every ill-formed input is a typed refusal,
  never an exception and never a silent pass:

  - any float anywhere in the geometry -> `{:error, %{code: :bcr_e012, ...}}`
    (BCR-E012 precision law);
  - viewport safe-area overflow (G1), same-zLayer overlap or `minGapPx`
    violation (G2), duplicate `tabOrder` (G4), a touch target below the
    48px floor, a lockout control below the 56px gloved floor, a screen
    `minGapPx` below 8px, or any malformed screen/widget shape ->
    `{:error, %{code: :bcr_e018, ...}}` (BCR-E018 layout family);
  - widget `clearance_rank` above the screen `max_session_clearance_rank`
    (G3) -> `{:error, %{code: :bcr_e021, ...}}` (STANAG clearance dominance,
    0xE703 semantics);
  - an `InteractiveControl` whose `binds_vtas_verb` is missing or outside
    the pinned 16-verb admissible grammar (which subsumes the permanently
    masked 0xF0-0xFF human-escalation band) ->
    `{:error, %{code: :bcr_e016, ...}}` (out-of-grammar /
    HumanEscalationVerb).

  `evaluate/2` judges one screen and returns `{:ok, summary}` or
  `{:error, first_violation}` naming the rule and widget;
  `screen_court/2` aggregates many screens into one summary or the first
  violation, carrying the failing screen's identity.
  """

  @moduledoc since: "26.12.15"

  # -- Pinned vocabulary ---------------------------------------------------

  # The pinned admissible V-TAS grammar (§13.8 table, opcodes 0x00-0x0F),
  # held as snake-case strings so verb normalization never mints runtime
  # atoms from untrusted input.
  @admissible_verbs [
    "arm_edit",
    "set_margin_floor_bps",
    "set_sla_window_min",
    "set_sla_penalty_bps",
    "set_crew_wip_cap",
    "set_shift_ceiling_min",
    "set_cooldown_min",
    "add_field_step",
    "remove_field_step",
    "set_billing_rate_cents",
    "run_parity_check",
    "simulate_dispatch",
    "compile_sandbox_ui",
    "commit_sandbox_epoch",
    "rollback_sandbox",
    "request_cutover"
  ]

  # Permanently masked 0xF0-0xFF escalation band (§13.8): documentation of
  # the refusal semantics, never admissible. The grammar check itself is
  # membership in @admissible_verbs only -- fail closed on everything else.
  @escalation_verbs [
    "call_founder",
    "message_founder",
    "schedule_founder",
    "request_scope_exception",
    "override_margin_floor",
    "suppress_burnout_ceiling",
    "disable_petri_checks",
    "invoke_unconstrained_llm_edit"
  ]

  @touch_target_floor 48
  @lockout_touch_target_floor 56
  @min_gap_floor 8
  @viewport_width_range 320..4096
  @viewport_height_range 568..4096

  @viewport_keys [
    :width_px,
    :height_px,
    :safe_inset_top_px,
    :safe_inset_bottom_px,
    :safe_inset_left_px,
    :safe_inset_right_px
  ]
  @box_keys [:x_px, :y_px, :width_px, :height_px, :z_layer]

  @typedoc "Typed violation naming the refusing rule, widget and screen."
  @type violation :: %{
          required(:code) => atom(),
          required(:detail) => atom(),
          required(:rule) => atom(),
          required(:widget) => term() | {term(), term()} | nil,
          required(:screen) => term() | nil
        }

  @typedoc "Typed refusal carrying a violation map."
  @type refusal :: {:error, violation()}

  @typedoc "Exact-integer summary of a passing screen (or screen set)."
  @type summary :: %{
          required(:screens) => non_neg_integer(),
          required(:widgets_checked) => non_neg_integer(),
          required(:interactive_controls) => non_neg_integer()
        }

  # -- Public API ----------------------------------------------------------

  @doc """
  Judges ONE sandbox UI screen against court rules G1-G4, the 48px/56px
  ergonomics floors and the V-TAS grammar lock. Returns `{:ok, summary}`
  or `{:error, first_violation}` with the deterministic rule order:
  structure/precision, G1 containment, G2 overlap/gap, G3 clearance, G4 tab
  order, ergonomics, V-TAS grammar. Any float anywhere is a `BCR-E012`
  precision refusal before any geometric rule runs.

      iex> {:ok, summary} = AshA2A.Vtas.UiCourt.evaluate(AshA2A.Vtas.UiCourt.compliant_example())
      {:ok, %{interactive_controls: 2, screens: 1, widgets_checked: 2}}
      iex> summary.widgets_checked
      2
      iex> AshA2A.Vtas.UiCourt.compliant_example()
      ...> |> put_in([:widgets, Access.at(0), :box, :width_px], 47)
      ...> |> AshA2A.Vtas.UiCourt.evaluate()
      ...> |> elem(1)
      ...> |> Map.take([:code, :detail])
      %{code: :bcr_e018, detail: :touch_target_below_48px_floor}
  """
  @doc since: "26.12.15"
  @spec evaluate(term(), keyword()) :: {:ok, summary()} | refusal()
  def evaluate(screen, opts \\ [])

  def evaluate(screen, _opts) when is_map(screen) do
    screen_id = Map.get(screen, :id)

    with :ok <- viewport_ok?(Map.get(screen, :viewport), screen_id),
         :ok <- min_gap_ok?(Map.get(screen, :min_gap_px), screen_id),
         :ok <- max_rank_ok?(Map.get(screen, :max_session_clearance_rank), screen_id),
         :ok <- widgets_present?(Map.get(screen, :widgets), screen_id) do
      run_rules(screen, screen_id)
    end
  end

  def evaluate(_screen, _opts),
    do: {:error, %{code: :bcr_e018, detail: :screen_not_a_map, rule: :structure, widget: nil, screen: nil}}

  @doc """
  Aggregates many screens through `evaluate/2`. `{:ok, summary}` sums the
  per-screen counts; the first violation halts the court and carries the
  failing screen's identity (the screen map's `:id`).

      iex> {:ok, %{screens: 1, widgets_checked: 2, interactive_controls: 2}} =
      ...>   AshA2A.Vtas.UiCourt.screen_court([AshA2A.Vtas.UiCourt.compliant_example()])
      {:ok, %{interactive_controls: 2, screens: 1, widgets_checked: 2}}
  """
  @doc since: "26.12.15"
  @spec screen_court(term(), keyword()) :: {:ok, summary()} | refusal()
  def screen_court(screens, opts \\ [])

  def screen_court(screens, _opts) when is_list(screens) do
    empty = %{screens: 0, widgets_checked: 0, interactive_controls: 0}

    Enum.reduce_while(screens, {:ok, empty}, fn screen, {:ok, acc} ->
      case evaluate(screen) do
        {:ok, s} ->
          {:cont,
           {:ok,
            %{
              screens: acc.screens + 1,
              widgets_checked: acc.widgets_checked + s.widgets_checked,
              interactive_controls: acc.interactive_controls + s.interactive_controls
            }}}

        {:error, v} ->
          {:halt, {:error, v}}
      end
    end)
  end

  def screen_court(_screens, _opts),
    do:
      {:error,
       %{code: :bcr_e018, detail: :screens_not_a_list, rule: :structure, widget: nil, screen: nil}}

  @doc """
  A compliant two-control sandbox screen (the positive leg of the T6 court),
  exposed for doctests, parity checks and caller fixtures.

      iex> {:ok, %{screens: 1, widgets_checked: 2, interactive_controls: 2}} =
      ...>   AshA2A.Vtas.UiCourt.screen_court([AshA2A.Vtas.UiCourt.compliant_example()])
      {:ok, %{interactive_controls: 2, screens: 1, widgets_checked: 2}}
  """
  @doc since: "26.12.15"
  @spec compliant_example() :: map()
  def compliant_example do
    %{
      id: :compliant_screen,
      viewport: %{
        width_px: 390,
        height_px: 844,
        safe_inset_top_px: 47,
        safe_inset_bottom_px: 34,
        safe_inset_left_px: 0,
        safe_inset_right_px: 0
      },
      min_gap_px: 8,
      max_session_clearance_rank: 1,
      widgets: [
        %{
          id: :w1,
          kind: :interactive_control,
          name: "Set Margin Floor",
          box: %{x_px: 16, y_px: 100, width_px: 120, height_px: 48, z_layer: 0},
          clearance_rank: 1,
          tab_order: 1,
          binds_vtas_verb: :set_margin_floor_bps
        },
        %{
          id: :w2,
          kind: :interactive_control,
          name: "Safety Lockout Release",
          box: %{x_px: 16, y_px: 200, width_px: 56, height_px: 56, z_layer: 0},
          clearance_rank: 1,
          tab_order: 2,
          binds_vtas_verb: :arm_edit
        }
      ]
    }
  end

  # -- Screen-shape validation (structure laws, BCR-E018 / BCR-E012) -------

  defp viewport_ok?(viewport, screen_id) when is_map(viewport) do
    cond do
      not Enum.all?(@viewport_keys, &is_map_key(viewport, &1)) ->
        violation(:bcr_e018, :viewport_shape_invalid, :structure, nil, screen_id)

      not exact_ints?(@viewport_keys, viewport) ->
        violation(:bcr_e012, :viewport_not_exact_integers, :structure, nil, screen_id)

      Map.fetch!(viewport, :width_px) not in @viewport_width_range or
          Map.fetch!(viewport, :height_px) not in @viewport_height_range ->
        violation(:bcr_e018, :viewport_dimensions_out_of_range, :structure, nil, screen_id)

      true ->
        :ok
    end
  end

  defp viewport_ok?(_other, screen_id),
    do: violation(:bcr_e018, :viewport_shape_invalid, :structure, nil, screen_id)

  defp min_gap_ok?(gap, screen_id) when is_float(gap),
    do: violation(:bcr_e012, :min_gap_px_not_exact_integer, :structure, nil, screen_id)

  defp min_gap_ok?(gap, _screen_id) when is_integer(gap) and gap >= @min_gap_floor, do: :ok

  defp min_gap_ok?(_gap, screen_id),
    do: violation(:bcr_e018, :screen_min_gap_px_below_8, :structure, nil, screen_id)

  defp max_rank_ok?(rank, screen_id) when is_float(rank),
    do: violation(:bcr_e012, :max_session_clearance_rank_not_exact_integer, :structure, nil, screen_id)

  defp max_rank_ok?(rank, _screen_id) when is_integer(rank) and rank >= 0, do: :ok

  defp max_rank_ok?(_rank, screen_id),
    do: violation(:bcr_e018, :max_session_clearance_rank_invalid, :structure, nil, screen_id)

  defp widgets_present?([], screen_id),
    do: violation(:bcr_e018, :screen_has_no_widgets, :structure, nil, screen_id)

  defp widgets_present?(widgets, _screen_id) when is_list(widgets), do: :ok

  defp widgets_present?(_other, screen_id),
    do: violation(:bcr_e018, :screen_widgets_not_a_list, :structure, nil, screen_id)

  # -- Rule walk (deterministic first-violation order) ---------------------

  defp run_rules(screen, screen_id) do
    widgets = Map.fetch!(screen, :widgets)

    with :ok <- widget_structure_ok?(widgets, screen_id),
         :ok <- g1_containment_ok?(screen, widgets, screen_id),
         :ok <- g2_overlap_ok?(screen, widgets, screen_id),
         :ok <- g3_clearance_ok?(screen, widgets, screen_id),
         :ok <- g4_tab_order_ok?(widgets, screen_id),
         :ok <- ergonomics_ok?(widgets, screen_id),
         :ok <- vtas_grammar_ok?(widgets, screen_id) do
      controls = Enum.count(widgets, &interactive_control?/1)

      {:ok,
       %{
         screens: 1,
         widgets_checked: length(widgets),
         interactive_controls: controls
       }}
    end
  end

  defp interactive_control?(widget),
    do: Map.get(widget, :kind, :ui_widget) == :interactive_control

  # Structural: every widget is a map whose bounding box carries the five
  # required exact-integer keys (width/height strictly positive);
  # interactive controls additionally carry a positive-integer tab_order.
  defp widget_structure_ok?(widgets, screen_id) do
    Enum.reduce_while(widgets, :ok, fn widget, :ok ->
      cond do
        not is_map(widget) ->
          {:halt, violation(:bcr_e018, :widget_not_a_map, :structure, nil, screen_id)}

        not is_map(Map.get(widget, :box)) ->
          {:halt,
           violation(:bcr_e018, :bounding_box_invalid, :structure, Map.get(widget, :id), screen_id)}

        true ->
          case box_ok?(Map.fetch!(widget, :box)) do
            :ok -> tab_order_ok?(widget, screen_id) |> halt_or_cont()
            {:error, v} -> {:halt, {:error, %{v | widget: Map.get(widget, :id)}}}
          end
      end
    end)
  end

  defp halt_or_cont(:ok), do: {:cont, :ok}
  defp halt_or_cont({:error, _} = refusal), do: {:halt, refusal}

  defp box_ok?(box) do
    cond do
      not Enum.all?(@box_keys, &is_map_key(box, &1)) ->
        violation(:bcr_e018, :bounding_box_invalid, :structure, nil, nil)

      not exact_ints?(@box_keys, box) ->
        violation(:bcr_e012, :bounding_box_not_exact_integers, :structure, nil, nil)

      Map.fetch!(box, :width_px) <= 0 or Map.fetch!(box, :height_px) <= 0 ->
        violation(:bcr_e018, :bounding_box_invalid, :structure, nil, nil)

      true ->
        :ok
    end
  end

  defp tab_order_ok?(widget, screen_id) do
    id = Map.get(widget, :id)

    case Map.fetch(widget, :tab_order) do
      {:ok, tab} when is_float(tab) ->
        violation(:bcr_e012, :tab_order_not_exact_integer, :structure, id, screen_id)

      {:ok, tab} when is_integer(tab) and tab > 0 ->
        :ok

      _ ->
        violation(:bcr_e018, :tab_order_invalid, :structure, id, screen_id)
    end
  end

  # G1: viewport safe-area containment (§13.17 UiScreenBaseShape, rule G1):
  # x >= insetL, y >= insetT, x+w <= vw-insetR, y+h <= vh-insetB.
  defp g1_containment_ok?(screen, widgets, screen_id) do
    vp = Map.fetch!(screen, :viewport)
    vw = Map.fetch!(vp, :width_px)
    vh = Map.fetch!(vp, :height_px)
    in_t = Map.fetch!(vp, :safe_inset_top_px)
    in_b = Map.fetch!(vp, :safe_inset_bottom_px)
    in_l = Map.fetch!(vp, :safe_inset_left_px)
    in_r = Map.fetch!(vp, :safe_inset_right_px)

    Enum.reduce_while(widgets, :ok, fn widget, :ok ->
      box = Map.fetch!(widget, :box)

      contained? =
        Map.fetch!(box, :x_px) >= in_l and Map.fetch!(box, :y_px) >= in_t and
          Map.fetch!(box, :x_px) + Map.fetch!(box, :width_px) <= vw - in_r and
          Map.fetch!(box, :y_px) + Map.fetch!(box, :height_px) <= vh - in_b

      if contained? do
        {:cont, :ok}
      else
        {:halt,
         violation(:bcr_e018, :viewport_safe_area_overflow, :g1, Map.get(widget, :id), screen_id)}
      end
    end)
  end

  # G2: pairwise non-overlap and minGapPx separation on the same zLayer
  # (§13.17 rule G2; the four-sided guard mirrors the SHACL-SPARQL FILTER
  # exactly, so a widget fully contained in another is also a violation).
  defp g2_overlap_ok?(screen, widgets, screen_id) do
    gap = Map.fetch!(screen, :min_gap_px)

    Enum.reduce_while(same_z_pairs(widgets), :ok, fn {a, b}, :ok ->
      ba = Map.fetch!(a, :box)
      bb = Map.fetch!(b, :box)

      separated? =
        Map.fetch!(ba, :x_px) + Map.fetch!(ba, :width_px) + gap <= Map.fetch!(bb, :x_px) or
          Map.fetch!(bb, :x_px) + Map.fetch!(bb, :width_px) + gap <= Map.fetch!(ba, :x_px) or
          Map.fetch!(ba, :y_px) + Map.fetch!(ba, :height_px) + gap <= Map.fetch!(bb, :y_px) or
          Map.fetch!(bb, :y_px) + Map.fetch!(bb, :height_px) + gap <= Map.fetch!(ba, :y_px)

      if separated? do
        {:cont, :ok}
      else
        {:halt,
         violation(
           :bcr_e018,
           :z_layer_overlap_or_gap_violation,
           :g2,
           {Map.get(a, :id), Map.get(b, :id)},
           screen_id
         )}
      end
    end)
  end

  # G3: STANAG clearance dominance (§13.17 rule G3; BCR-E021 / 0xE703).
  # Widgets without a clearanceRank predicate are outside G3's scope,
  # exactly as in the SHACL shape.
  defp g3_clearance_ok?(screen, widgets, screen_id) do
    max_rank = Map.fetch!(screen, :max_session_clearance_rank)

    Enum.reduce_while(widgets, :ok, fn widget, :ok ->
      case Map.fetch(widget, :clearance_rank) do
        {:ok, rank} when is_float(rank) ->
          {:halt,
           violation(
             :bcr_e012,
             :clearance_rank_not_exact_integer,
             :structure,
             Map.get(widget, :id),
             screen_id
           )}

        {:ok, rank} when is_integer(rank) and rank > max_rank ->
          {:halt,
           violation(
             :bcr_e021,
             :clearance_rank_dominance_violation,
             :g3,
             Map.get(widget, :id),
             screen_id
           )}

        _ ->
          {:cont, :ok}
      end
    end)
  end

  # G4: distinct tabOrder across InteractiveControls (§13.17 rule G4).
  defp g4_tab_order_ok?(widgets, screen_id) do
    controls = Enum.filter(widgets, &interactive_control?/1)

    duplicate =
      Enum.find_value(Enum.with_index(controls), fn {a, i} ->
        case Enum.find(Enum.drop(controls, i + 1), &(Map.fetch!(&1, :tab_order) == Map.fetch!(a, :tab_order))) do
          nil -> nil
          b -> {a, b}
        end
      end)

    case duplicate do
      {a, b} ->
        # violation/5 already returns the typed {:error, %{...}} refusal;
        # wrapping it again would double-nest the verdict surfacing through
        # run_rules' `with`.
        violation(
          :bcr_e018,
          :duplicate_tab_order,
          :g4,
          {Map.get(a, :id), Map.get(b, :id)},
          screen_id
        )

      nil ->
        :ok
    end
  end

  # Ergonomics: 48px touch-target floor for every InteractiveControl, and
  # the 56px gloved-use floor for any control whose name names a lockout
  # (the SafetyLockoutPointShape floor of §13.17).
  defp ergonomics_ok?(widgets, screen_id) do
    widgets
    |> Enum.filter(&interactive_control?/1)
    |> Enum.reduce_while(:ok, fn widget, :ok ->
      box = Map.fetch!(widget, :box)
      w = Map.fetch!(box, :width_px)
      h = Map.fetch!(box, :height_px)
      lockout? = widget |> Map.get(:name) |> lockout_name?()
      floor = if lockout?, do: @lockout_touch_target_floor, else: @touch_target_floor
      id = Map.get(widget, :id)

      cond do
        w < @touch_target_floor or h < @touch_target_floor ->
          {:halt,
           violation(:bcr_e018, :touch_target_below_48px_floor, :ergonomics, id, screen_id)}

        w < floor or h < floor ->
          {:halt,
           violation(:bcr_e018, :lockout_touch_target_below_56px_floor, :ergonomics, id, screen_id)}

        true ->
          {:cont, :ok}
      end
    end)
  end

  # V-TAS grammar lock (InteractiveControlShape SPARQL constraint): the
  # bind must resolve into the pinned admissible grammar. Out-of-grammar AND
  # forbidden HumanEscalationVerb binds are one single BCR-E016 rule,
  # exactly as the shape carries one message for its one SPARQL constraint.
  # A MISSING bind is the shape's sh:minCount property refusal, also
  # BCR-E016 (the shape's own message for that property).
  defp vtas_grammar_ok?(widgets, screen_id) do
    widgets
    |> Enum.filter(&interactive_control?/1)
    |> Enum.reduce_while(:ok, fn widget, :ok ->
      case Map.fetch(widget, :binds_vtas_verb) do
        {:ok, verb} ->
          if verb_admissible?(verb) do
            {:cont, :ok}
          else
            {:halt,
             violation(
               :bcr_e016,
               :escalation_or_out_of_grammar_verb,
               :vtas_grammar,
               Map.get(widget, :id),
               screen_id
             )}
          end

        :error ->
          {:halt,
           violation(
             :bcr_e016,
             :vtas_verb_bind_missing,
             :vtas_grammar,
             Map.get(widget, :id),
             screen_id
           )}
      end
    end)
  end

  @doc """
  The permanently masked 0xF0-0xFF human-escalation band of §13.8, as
  snake-case names (documentation/parity surface for courts). These verbs
  are never admissible; the grammar check fails closed on everything
  outside `@admissible_verbs`, so this list carries the refusal semantics,
  not a second membership test.
  """
  @doc since: "26.12.15"
  @spec escalation_verbs() :: [String.t()]
  def escalation_verbs, do: @escalation_verbs

  # -- Shared helpers ------------------------------------------------------

  defp exact_ints?(keys, map) do
    Enum.all?(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, v} when is_integer(v) -> true
        _ -> false
      end
    end)
  end

  defp same_z_pairs(widgets) do
    for {a, i} <- Enum.with_index(widgets),
        b <- Enum.drop(widgets, i + 1),
        Map.fetch!(a, :box) |> Map.fetch!(:z_layer) ==
          Map.fetch!(b, :box) |> Map.fetch!(:z_layer) do
      {a, b}
    end
  end

  # A control whose name names a lockout carries the 56px gloved-use floor
  # (case-insensitive "lockout" substring, mirroring SafetyLockoutScreen).
  defp lockout_name?(name) when is_binary(name),
    do: String.contains?(String.downcase(name), "lockout")

  defp lockout_name?(_other), do: false

  # Verb binds arrive either as snake-case atoms or as pinned OID strings
  # ("urn:oid:2.999.vtas.verb.SetMarginFloorBps"); normalization takes the
  # last dot-segment, splits camelCase into snake_case, and NEVER mints a
  # runtime atom -- the admissible/escalation sets are string sets.
  defp verb_admissible?(verb) when is_atom(verb),
    do: Atom.to_string(verb) in @admissible_verbs

  defp verb_admissible?(verb) when is_binary(verb) do
    verb
    |> String.split(".")
    |> List.last()
    |> camelize_to_snake()
    |> then(&(&1 in @admissible_verbs))
  end

  defp verb_admissible?(_other), do: false

  defp camelize_to_snake(segment) do
    segment
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.downcase()
  end

  defp violation(code, detail, rule, widget, screen_id),
    do: {:error, %{code: code, detail: detail, rule: rule, widget: widget, screen: screen_id}}
end
