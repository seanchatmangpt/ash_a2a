defmodule AshA2A.Execution.InputRequired do
  @moduledoc """
  Whether a skill supports the A2A `input-required` state.

  The skill field `:supports_input_required?` is `true | false | :auto`:

    * `true` -- always supported.
    * `false` -- unsupported; an Await step fails closed
      (`:input_required_unsupported`).
    * `:auto` -- supported iff the bound PPlan statically contains a parking
      step. Parking capabilities, decided from ash_pplan's durable adapter
      table: `Event.Await` and `Actuation.Publish` (-> `Steps.Await`).
      `State.Await` (-> `Steps.Poll`) does not park.

  ## When `:auto` resolves

  A skill carries no static PPlan binding: the plan model lives in the agent's
  `execution: [adapter: :pplan, pplan: [model: ...]]` config, which the
  capability compiler cannot see. `:auto` is therefore resolved **lazily** by
  `supports?/2` against the model at dispatch time, not in
  `AshA2A.CapabilityIndex.Compiler.project`. The compiler keeps `:auto`.

  A map without the field (or `nil`) does not support input-required.

  ## Examples

      iex> AshA2A.Execution.InputRequired.supports?(%{supports_input_required?: true})
      true

      iex> AshA2A.Execution.InputRequired.supports?(%{})
      false

      iex> AshA2A.Execution.InputRequired.supports?(nil)
      false

      iex> AshA2A.Execution.InputRequired.supports?(%{supports_input_required?: :auto})
      false

      iex> model = %{tasks: [[id: :a, capability: "Event.Await"]]}
      iex> AshA2A.Execution.InputRequired.supports?(%{supports_input_required?: :auto}, model)
      true
  """

  # Capabilities the durable adapter maps to `Durable.Steps.Await` (park until
  # a signal): `Event.Await` -> `:event_await`, `Actuation.Publish` ->
  # `:actuation_publish` (ash_pplan durable.ex:26-31, providers/event_state.ex,
  # providers/gcp_pubsub.ex). `State.Await` maps to `Steps.Poll` (deadline
  # polling, reported `:working`, never input-required) and is NOT parking;
  # `human_approve` has no capability-catalog entry.
  # Compared case-insensitively: ash_pplan canonicalizes ids ("Event.Await" ->
  # "event.Await"), so a normalized model never carries the catalog spelling.
  @awaits ["event.await", "actuation.publish"]

  @doc """
  Resolve support for a skill, optionally against a plan (`:auto` only).
  """
  @spec supports?(term(), term()) :: boolean()
  def supports?(skill, plan \\ nil)

  def supports?(%{} = skill, plan) do
    case Map.get(skill, :supports_input_required?, false) do
      true -> true
      :auto -> plan_has_await?(plan)
      _ -> false
    end
  end

  def supports?(_other, _plan), do: false

  @doc """
  Whether a plan statically contains a parking step: `Event.Await` or
  `Actuation.Publish` (both `Durable.Steps.Await` in the durable adapter).
  `State.Await` is a poll, not a park, and does not count.

  Accepts an ash_pplan workflow model (or any map/struct with a `:tasks`
  list), or a module exporting `model/0` returning one. Returns `false` for
  anything not statically inspectable (dynamic plans, `nil`, unloaded
  modules): such skills must set `supports_input_required?` explicitly.
  """
  @spec plan_has_await?(term()) :: boolean()
  def plan_has_await?(%{tasks: tasks}) when is_list(tasks) do
    Enum.any?(tasks, fn t ->
      cap = if is_map(t), do: Map.get(t, :capability), else: kw_capability(t)
      case capability_name(cap) do
        name when is_binary(name) -> String.downcase(name) in @awaits
        _ -> false
      end
    end)
  end

  def plan_has_await?(mod) when is_atom(mod) and not is_nil(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :model, 0) do
      case mod.model() do
        {:ok, model} -> plan_has_await?(model)
        model -> plan_has_await?(model)
      end
    else
      false
    end
  rescue
    _ -> false
  end

  def plan_has_await?(_), do: false

  defp kw_capability(t) when is_list(t) do
    if Keyword.keyword?(t), do: Keyword.get(t, :capability), else: nil
  end

  defp kw_capability(_), do: nil

  defp capability_name(cap) when is_binary(cap), do: cap
  defp capability_name(cap) when is_atom(cap) and not is_nil(cap), do: Atom.to_string(cap)
  defp capability_name(%{id: id}), do: capability_name(id)
  defp capability_name(_), do: nil
end
