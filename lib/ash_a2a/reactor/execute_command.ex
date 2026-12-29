# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Reactor.ExecuteCommand do
  @moduledoc """
  Reactor step adapter for the receipted AshA2A command boundary.

  Reactor coordinates the step; it does not gain independent authority or
  call `AshA2A.Dispatcher` directly. All command execution remains routed
  through `AshA2A.CommandBus`.
  """

  use Reactor.Step

  require Logger

  alias AshA2A.{CommandBus, Identity, Receipt}

  # Pre-DO refusal codes produced before crossing the consequence boundary.
  # Only failures positively proven to be pre-DO refusals are valid no-ops in
  # `compensate/4`; post-DO, unknown-outcome, and unclassified errors fail
  # honestly with `:compensation_unavailable`.
  @pre_do_noop_codes [
    :invalid_command_input,
    :capability_not_found,
    :ambiguous_skill,
    :action_not_found,
    :capability_release_refused,
    :authority_required,
    :authority_mismatch,
    :authority_expired,
    :authority_revoked,
    :authority_constraint_mismatch,
    :model_authority_refused,
    :consequence_unclassified,
    :admission_adapter_refused,
    :admission_adapter_failed,
    :graphlaw_unavailable,
    :shacl_nonconformant,
    :kill_switch_tripped,
    :kill_switch_unavailable,
    :refused_lease,
    :conservation_refused,
    :in_flight,
    :command_conflict,
    :receipt_store_unavailable,
    :stale_execution,
    :actuation_in_flight,
    :actuation_conflict,
    :actuation_store_unavailable,
    :receipt_anchor_unavailable,
    :stale_task_identity,
    :stale_candidate_identity,
    :stale_subject_identity,
    :stale_work_order_identity,
    :stale_graph_identity,
    :graph_digest_missing,
    :stale_capability_identity,
    :authority_ceiling_exceeded,
    :preflight_required,
    :preflight_plan_missing,
    :preflight_identity_mismatch,
    :preflight_authority_ceiling_violated,
    :preflight_plan_unverifiable,
    :preflight_production_bounds_missing,
    :preflight_bound_missing,
    :preflight_bound_exceeded,
    :preflight_step_not_in_plan,
    :preflight_authority_requirement_missing,
    :preflight_semantic_subject_mismatch,
    :preflight_work_order_mismatch
  ]

  @doc false
  def __sa2a_refusal_codes__ do
    %{
      compensation_unavailable: :refused_consequence
    }
  end

  @impl true
  def run(arguments, context, options) do
    with {:ok, command} <- fetch_arg(arguments, :command),
         {:ok, message} <- fetch_arg(arguments, :message),
         {:ok, resource_or_domain} <- fetch_arg(arguments, :resource_or_domain) do
      bus_opts =
        options
        |> Keyword.get(:command_bus_opts, [])
        |> Keyword.put_new(:history, Map.get(context, :a2a_history, []))
        |> Keyword.put_new(:auth_identity, Map.get(context, :a2a_auth_identity))

      CommandBus.run(command, message, resource_or_domain, bus_opts)
    end
  end

  defp fetch_arg(arguments, key) do
    case Map.fetch(arguments, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, %{code: :invalid_command_input, detail: "missing argument #{key}"}}
    end
  end

  @doc """
  Reactor `compensate/4` callback.

  `ExecuteCommand` routes forward execution through `AshA2A.CommandBus.run/4` and
  cannot invent an implicit external rollback. It returns `:ok` only when the
  failure is positively classified as a pre-DO no-op refusal (no consequence
  occurred); for post-DO, unknown-outcome, or unclassified failures it emits
  structured telemetry and logs a warning, then fails honestly with
  `{:error, %{code: :compensation_unavailable, ...}}`.
  """
  @impl true
  @spec compensate(term(), map(), map(), keyword()) :: :ok | {:error, map()}
  def compensate(reason, arguments, _context, options) do
    command = extract_command(arguments)
    command_id = extract_command_id(command)
    receipt = extract_receipt(reason)
    receipt_id = extract_receipt_id(receipt)
    terminal_status = receipt && receipt.terminal_status
    code = reason_code(reason)
    outcome = classify_compensation(reason, receipt)

    :telemetry.execute(
      [:ash_a2a, :reactor, :compensate],
      %{count: 1},
      %{
        command_id: command_id,
        receipt_id: receipt_id,
        terminal_status: terminal_status,
        code: code,
        outcome: outcome,
        reason: reason,
        options: options
      }
    )

    case outcome do
      :noop ->
        :ok

      :compensation_unavailable ->
        Logger.warning(
          "AshA2A.Reactor.ExecuteCommand.compensate/4 cannot unwind non-refused outcome " <>
            "command_id=#{inspect(command_id)} receipt_id=#{inspect(receipt_id)} " <>
            "terminal_status=#{inspect(terminal_status)} code=#{inspect(code)}"
        )

        {:error,
         %{
           code: :compensation_unavailable,
           detail:
             "ExecuteCommand cannot implicitly compensate a consequence or unknown-outcome failure; reconcile explicitly via AshA2A.Reconciliation",
           command_id: command_id,
           receipt_id: receipt_id,
           terminal_status: terminal_status,
           reason: reason
         }}
    end
  end

  defp classify_compensation(_reason, %Receipt{terminal_status: :refused}), do: :noop
  defp classify_compensation(_reason, %Receipt{}), do: :compensation_unavailable

  defp classify_compensation(%{code: code}, nil) when code in @pre_do_noop_codes, do: :noop
  defp classify_compensation(_reason, _receipt), do: :compensation_unavailable

  defp extract_command(arguments) when is_map(arguments), do: Map.get(arguments, :command)
  defp extract_command(_arguments), do: nil

  defp extract_command_id(%{command_id: %Identity{value: value}}), do: value
  defp extract_command_id(%{command_id: value}) when is_binary(value), do: value
  defp extract_command_id(%{id: %Identity{value: value}}), do: value
  defp extract_command_id(%{id: value}) when is_binary(value), do: value
  defp extract_command_id(_command), do: nil

  defp extract_receipt(%{receipt: %Receipt{} = receipt}), do: receipt
  defp extract_receipt(_reason), do: nil

  defp extract_receipt_id(%Receipt{receipt_id: %Identity{value: value}}), do: value
  defp extract_receipt_id(%Receipt{receipt_id: value}) when is_binary(value), do: value
  defp extract_receipt_id(_receipt), do: nil

  defp reason_code(%{code: code}) when is_atom(code), do: code
  defp reason_code(_reason), do: nil
end
