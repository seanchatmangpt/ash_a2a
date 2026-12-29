# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.CapabilityIndex.Compiler do
  @moduledoc """
  Derives the A2A capability index from canonical Ash introspection.

  The compiler never creates business semantics. Its input set is exactly
  `Ash.Resource.Info.public_actions/1`; optional `a2a skill` declarations are
  residual projection overrides keyed by `{resource, action}`.
  """

  alias AshA2A.Argument
  alias AshA2A.Info
  alias AshA2A.Skill

  @spec compile(module(), :resource | :domain, [Skill.t()]) :: [Skill.t()]
  def compile(subject, :resource, overrides) when is_list(overrides) do
    compile_resource(subject, overrides, nil)
  end

  def compile(subject, :domain, domain_overrides) when is_list(domain_overrides) do
    subject
    |> Ash.Domain.Info.resources()
    |> Enum.flat_map(fn resource ->
      compile_resource(resource, Info.skill_overrides(resource) ++ domain_overrides, subject)
    end)
    |> Enum.sort_by(& &1.id)
  end

  @doc "Stable default A2A capability id for a canonical Ash action."
  @spec capability_id(module(), atom()) :: String.t()
  def capability_id(resource, action) do
    "#{inspect(resource)}.#{action}"
  end

  defp compile_resource(resource, overrides, domain) do
    override_by_action =
      overrides
      |> Enum.filter(&(&1.resource == resource))
      |> Enum.reduce(%{}, fn override, acc ->
        case Map.fetch(acc, override.action) do
          {:ok, existing} -> Map.put(acc, override.action, merge_overrides(existing, override))
          :error -> Map.put(acc, override.action, override)
        end
      end)

    resource
    |> Ash.Resource.Info.public_actions()
    |> Enum.reduce([], fn action, skills ->
      override = Map.get(override_by_action, action.name)

      if override && override.expose? == false do
        skills
      else
        [project(resource, action, override, domain) | skills]
      end
    end)
    |> Enum.sort_by(& &1.id)
  end

  @mutating_action_types [:create, :update, :destroy]

  defp project(resource, action, override, domain) do
    consequence = resolve_consequence(action.type, override)

    %Skill{
      id: capability_id(resource, action.name),
      name: override_value(override, :name, action.name),
      resource: resource,
      domain: domain || Ash.Resource.Info.domain(resource),
      action: action.name,
      description: override_value(override, :description, nil),
      tags: override_value(override, :tags, nil),
      expose?: true,
      consequence: consequence,
      arguments: derive_arguments(resource, action),
      hddl_operators: override_value(override, :hddl_operators, []),
      on_cancel: override_value(override, :on_cancel, nil),
      argument_mapping: override_field(override, :argument_mapping, %{}),
      get?: override_field(override, :get?, false),
      lease_required?: override_field(override, :lease_required?, false),
      examples: override_value(override, :examples, nil),
      input_modes: override_value(override, :input_modes, nil),
      output_modes: override_value(override, :output_modes, nil),
      security_requirements: override_value(override, :security_requirements, nil),
      streaming?: override_field(override, :streaming?, false),
      idempotent?: override_field(override, :idempotent?, false),
      supports_input_required?: override_field(override, :supports_input_required?, :auto),
      untrusted_content?:
        override_field(
          override,
          :untrusted_content?,
          AshA2A.ConsequenceClass.default_untrusted(
            AshA2A.ConsequenceClass.normalize(consequence)
          )
        ),
      reply: override_value(override, :reply, :task)
    }
  end

  defp resolve_consequence(action_type, override) do
    candidate = override_value(override, :consequence, default_consequence(action_type))
    enforce_consequence_floor(action_type, candidate)
  end

  # SEC-04 floor: mutating Ash actions (:create/:update/:destroy) must never
  # project with :observe, which bypasses authority, CommandBus admission, and receipts.
  defp enforce_consequence_floor(action_type, :observe)
       when action_type in @mutating_action_types do
    default_consequence(action_type)
  end

  defp enforce_consequence_floor(_action_type, consequence), do: consequence

  # Derives real per-skill argument type data from canonical Ash
  # introspection. `AshA2A.Skill`'s own @moduledoc states the intent ("Action
  # arguments are always derived from Ash introspection"); this is where
  # that intent is actually implemented -- previously this field was
  # hardcoded to `[]` regardless of what the real action declared.
  #
  # Two real Ash introspection surfaces feed this list:
  #
  #   1. `action.arguments` -- real `Ash.Resource.Actions.Argument.t()`
  #      structs declared directly on the action
  #      (`deps/ash/lib/ash/resource/actions/argument.ex`: `name`, `type`,
  #      `public?`, among others). Only `public?: true` arguments are
  #      included -- the same filter
  #      `AshA2A.CapabilityIndex.AgentCardBuilder.input_names/1` already
  #      applies to the wire-facing tags/description text, so a non-public
  #      argument is treated the same way on both the wire projection and
  #      this in-process one: not a real callable input for an external
  #      caller.
  #
  #   2. `action.accept` -- for `:create`/`:update` actions, the list of
  #      directly-accepted attribute names
  #      (`deps/ash/lib/ash/resource/actions/create.ex`/`update.ex`:
  #      `accept: nil | list(atom)`).
  #
  #      Design decision, stated explicitly rather than silently picked:
  #      accepted attributes ARE represented as `AshA2A.Argument` entries
  #      here, not omitted. Rationale --
  #      `AshA2A.CapabilityIndex.AgentCardBuilder.input_names/1` already
  #      folds `accept` names into the same "inputs" list as real action
  #      arguments for the wire card's tags/description
  #      (`argument_names ++ accept_names`), i.e. this codebase already
  #      treats an accepted attribute as an equally real callable input to
  #      an action argument. An in-process composer calling
  #      `AshA2A.Info.skill/2` needs the same completeness the wire
  #      projection's prose already implies: it cannot tell "declared
  #      argument" from "accepted attribute" apart from the outside (both
  #      are just named, typed inputs it may supply), so hiding accepted
  #      attributes from `arguments` here would make this the *less*
  #      complete of the two projections despite being the one meant to
  #      carry real typed argument data. Each accepted attribute's real
  #      type comes from `Ash.Resource.Info.attribute(resource,
  #      name).type` (the real `Ash.Resource.Attribute.t()`), never
  #      guessed or left untyped.
  #
  #      If `action.accept` names an attribute introspection cannot find
  #      (should not happen on a resource that compiled successfully, but
  #      Ash does not make this statically impossible -- e.g. a stale
  #      `accept` list after an attribute rename), that name is silently
  #      skipped rather than raising: a capability index deriving step must
  #      never crash resource compilation over a residual accept-list
  #      mismatch.
  #
  # Declared arguments are listed before accept-derived entries, and the
  # combined list is de-duplicated by name (first occurrence wins) in case
  # a declared argument and an accepted attribute ever share a name.
  @spec derive_arguments(module(), Ash.Resource.Actions.action()) :: [Argument.t()]
  defp derive_arguments(resource, action) do
    argument_entries =
      action
      |> Map.get(:arguments, [])
      |> Enum.filter(&Map.get(&1, :public?, true))
      |> Enum.map(&%Argument{name: &1.name, type: &1.type})

    accept_entries =
      action
      |> Map.get(:accept)
      |> List.wrap()
      |> Enum.map(&accepted_attribute_argument(resource, &1))
      |> Enum.reject(&is_nil/1)

    (argument_entries ++ accept_entries)
    |> Enum.uniq_by(& &1.name)
  end

  defp accepted_attribute_argument(resource, attribute_name) do
    case Ash.Resource.Info.attribute(resource, attribute_name) do
      nil -> nil
      attribute -> %Argument{name: attribute.name, type: attribute.type}
    end
  end

  # Repository-native default consequence per real Ash action type
  # (`AshA2A.Skill`'s own @moduledoc documents the full rationale): `:read`
  # is unambiguously non-consequence-bearing;
  # `:create`/`:update`/`:destroy` are unambiguously consequence-bearing via
  # the canonical Ash data layer. A generic `:action` has no safe default --
  # `action.type` alone cannot tell a pure calculation from a real
  # mutating/externally-effecting operation -- so it defaults to `:unknown`
  # and stays there (fail-closed for `CommandBus`/`AshA2A.Agent` admission)
  # until a resource author explicitly declares `consequence:` on its
  # `a2a do skill ... end` entry.
  @doc false
  def default_consequence(:read), do: :observe
  def default_consequence(:create), do: :change
  def default_consequence(:update), do: :change
  def default_consequence(:destroy), do: :change
  def default_consequence(_generic_action), do: :unknown

  # Nil-defaulted struct fields (name/description/tags/consequence/on_cancel):
  # a nil value means "unset", so the derived default applies.
  defp override_value(nil, _field, default), do: default

  defp override_value(override, field, default) do
    case Map.fetch(override, field) do
      {:ok, value} when not is_nil(value) -> value
      _ -> default
    end
  end

  # Fields where `false`/`%{}` is a meaningful explicit value: presence in the
  # override map wins (never `||`, which would let `false` fall through).
  defp override_field(nil, _field, default), do: default

  defp override_field(override, field, default) do
    if Map.has_key?(override, field) do
      case Map.fetch!(override, field) do
        nil -> default
        value -> value
      end
    else
      default
    end
  end

  defp merge_overrides(%Skill{} = base, incoming) do
    %Skill{
      base
      | name: override_value(incoming, :name, base.name),
        description: override_value(incoming, :description, base.description),
        tags: override_value(incoming, :tags, base.tags),
        expose?: if(incoming.expose? == false, do: false, else: base.expose?),
        consequence: merge_consequence(base.consequence, Map.get(incoming, :consequence)),
        hddl_operators:
          if(incoming.hddl_operators != [],
            do: incoming.hddl_operators,
            else: base.hddl_operators
          ),
        on_cancel: override_value(incoming, :on_cancel, base.on_cancel),
        argument_mapping:
          Map.merge(base.argument_mapping || %{}, incoming.argument_mapping || %{}),
        get?: incoming.get? || base.get?,
        lease_required?: incoming.lease_required? || base.lease_required?,
        examples: override_value(incoming, :examples, base.examples),
        input_modes: override_value(incoming, :input_modes, base.input_modes),
        output_modes: override_value(incoming, :output_modes, base.output_modes),
        security_requirements:
          override_value(incoming, :security_requirements, base.security_requirements),
        streaming?: incoming.streaming? || base.streaming?,
        # nil-aware, but Skill's struct default is `false`, so an unset incoming
        # entry is indistinguishable from an explicit false until that default
        # becomes nil (skill.ex); `||` is kept so unset never unsets a true.
        idempotent?: incoming.idempotent? || base.idempotent?,
        supports_input_required?:
          if(incoming.supports_input_required? in [true, false],
            do: incoming.supports_input_required?,
            else: base.supports_input_required?
          ),
        untrusted_content?:
          if(is_nil(incoming.untrusted_content?),
            do: base.untrusted_content?,
            else: incoming.untrusted_content?
          ),
        reply: if(incoming.reply not in [nil, :task], do: incoming.reply, else: base.reply)
    }
  end

  defp merge_consequence(base_consequence, incoming_consequence) do
    if consequence_rank(incoming_consequence) >= consequence_rank(base_consequence) do
      incoming_consequence
    else
      base_consequence
    end
  end

  defp consequence_rank(nil), do: 0
  defp consequence_rank(:observe), do: 1
  defp consequence_rank(:change), do: 2
  defp consequence_rank(:external_do), do: 3
  defp consequence_rank(:external), do: 3
  defp consequence_rank(:unknown), do: 4
  defp consequence_rank(_other), do: 4
end
