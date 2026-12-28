# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Execution.PPlan do
  @moduledoc """
  ash_pplan-backed execution adapter for async A2A task dispatch, mirroring
  `AshA2A.Execution.FLAME`'s adapter shape: probe-first `available?/0`
  (`Code.ensure_loaded?/1` — `:ash_pplan` is an optional `only: :test`
  dependency, so this module compiles and loads without it), provider modules
  held as atoms and invoked through `apply/3`, and observed provider evidence
  via `AshA2A.RuntimeReceipt` only.

  FLAME chooses *where* a closure runs; this adapter chooses *what* runs: the
  async skill dispatch's execution record is a durable ash_pplan run keyed by
  the A2A task id, not a node-local handler. The A2A task-id ↔ run binding
  survives by construction — the run id IS the task id:

    * a fresh task id starts (or adopts) the run and attempts it once;
    * a follow-up message with the same task id resumes the SAME run (its
      payload delivered as the parked Await step's consume-once signal);
    * a still-working (deadline-parked) run is passed through untouched —
      never re-attempted through a message, never reported `:input_required`.

  Selection: `execution: [adapter: :pplan, pplan: [...]]` in `use AshA2A.Agent`
  opts (or the app-env `:execution` config). `AshA2A.Transport.Runtime` routes
  the task through this adapter instead of spawning the node-local handler
  worker.

  ## Configuration

      use AshA2A.Agent,
        resource_or_domain: MyDomain,
        execution: [
          adapter: :pplan,
          pplan: [
            store: ...,         # required — host-owned durable store (pid or
                                #   registered name, e.g. a started
                                #   AshPPlan.Reactor.Durable.Store.Dets).
                                #   Absent => typed {:missing_opt, :store}
                                #   from the provider (never a raise)
            model: ...,         # required — %AshPPlan.Workflow.Model{}
            bindings: ...,      # required — %{task => %AshPPlan.Realization{}}
            store_module: ...,  # optional — passthrough
            inputs: ...,        # optional — dispatch inputs; DEFAULT is the
                                #   dispatch message's own data-payload merge
            context/plan_iri/intent/signal: ...  # optional passthrough
          ]
        ]

  Every opt value may be `{:mfa, m, f, a}` (explicit tagged MFA, always
  resolved) or, for back-compat, a bare `{m, f, a}` — resolved ONLY when `m`
  is a loaded module exporting `f/length(a)`; any other 3-tuple is passed
  through as a literal value. Resolution happens on each call so a
  runtime-built store/model/bindings can be referenced from compile-time agent
  opts. A raising MFA yields typed `{:error, {:invalid_opt, {key, {:mfa_failed, _}}}}`.

  ## Boundary (named honestly, nothing faked)

    * Dispatch and resume are gated by `admit/3` (kill switch, lease,
      conservation, and — when `:finops` is configured — FinOps budget
      authorization) before any engine call. The plan steps executed inside the
      durable run are host-admitted plan bindings (`AshPPlan.Realization`), not
      Ash skills — the CommandBus receipt-store replay claim does not apply
      inside a plan run. Coordination evidence is the
      `AshA2A.RuntimeReceipt` (:observed standing only); the durable run's own
      checkpoint tape is the execution record.
    * A2A `tasks/cancel` on a task parked on this adapter transitions the A2A
      task but does NOT cancel the durable run (no cancel wiring on this
      path); cancel the run through `AshA2A.Providers.PPlan.cancel/2`.
    * A `:working` (deadline-parked) run maps to a non-terminal `:working`
      A2A task; a follow-up message on it is refused `:task_in_progress` —
      resumption of a polling run is the engine's job, not a message's.
    * `AshA2A.Providers.PPlan`'s own named gaps (no first-class
      input-required, inputs bound at start only, no `:auth_required`/
      `:rejected` counterpart) apply unchanged here.

  ## Falsifier

  Falsified if any of these hold on a real stack: a dispatch through the
  adapter executes any node-local handler (`handle_message` never runs); a
  follow-up message with the same task id starts a second run instead of
  resuming the first; the durable run's checkpoint tape is not the execution
  record (no tape entries for executed plan steps).
  """

  alias AshA2A.RuntimeReceipt

  @provider AshA2A.Providers.PPlan

  @typedoc "A2A task state returned by `AshA2A.Providers.PPlan`."
  @type state ::
          :submitted | :working | :input_required | :completed | :failed | :canceled | :rejected

  @doc """
  Whether the ash_pplan execution backend is loaded.

  `false` in envs where `:ash_pplan` is not a dependency; `AshA2A.Transport.Runtime`
  fails closed with `{:error, {:unsupported, :ash_pplan}}` rather than raising.
  """
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(@provider)

  @doc """
  Dispatch-or-resume a durable run for `task_id` (the A2A task id), keyed by
  the A2A task id.

  `execution_config` is the effective execution config (`AshA2A.Transport.Runtime.config/1`);
  the `:pplan` key carries the adapter opts (see the moduledoc). Returns
  `{:ok, %{state: state, detail: detail, placement: receipt}}` where `state`/
  `detail` are `AshA2A.Providers.PPlan`'s mapped A2A state and detail, and
  `placement` is the observed `AshA2A.RuntimeReceipt` for the provider call.
  """
  @spec run(String.t(), AshA2A.Protocol.Message.t(), keyword()) ::
          {:ok, %{state: state(), detail: term(), placement: RuntimeReceipt.t()}}
          | {:error, %{reason: term(), placement: RuntimeReceipt.t()}}
          | {:error, {:unsupported, :ash_pplan}}
  def run(task_id, %AshA2A.Protocol.Message{} = message, execution_config)
      when is_binary(task_id) do
    if available?() do
      with {:ok, opts} <- pplan_opts(execution_config) do
        result =
          case admit(task_id, message, opts) do
            :ok -> safe_dispatch_or_resume(task_id, message, opts)
            {:error, _} = refused -> refused
          end

        placement = RuntimeReceipt.new(:pplan, :call, task_id, result, metadata: metadata(opts))

        case result do
          {:ok, state, detail} ->
            {:ok, %{state: state, detail: detail, placement: placement}}

          {:error, reason} ->
            {:error, %{reason: reason, placement: placement}}
        end
      end
    else
      # typed, mirror `AshA2A.Execution.FLAME`'s fail-closed probe shape
      {:error, {:unsupported, :ash_pplan}}
    end
  end

  # -- admission ---------------------------------------------------------------

  @doc """
  Admission fence in front of every dispatch AND resume on this path.

  Delegates to `AshA2A.CommandBus.admit_gates/2`, so the kill switch, two-port
  lease and conservation gates are the same code `run/4` uses (no local copy),
  and — when `Application.get_env(:ash_a2a, :finops)` is configured (not
  `nil`/`false`) — authorizes against `AshA2A.FinOps.BudgetEnforcer.authorize/3`.
  Returns `:ok` or `{:error, {:admission_refused, code, detail}}`; on refusal no
  engine call is made.

  NOT covered: the receipt-store replay claim. Plan runs dedup by run id (the
  task id) in the engine.
  """
  @spec admit(String.t(), AshA2A.Protocol.Message.t(), keyword()) ::
          :ok | {:error, {:admission_refused, atom(), term()}}
  def admit(task_id, %AshA2A.Protocol.Message{} = message, opts) when is_binary(task_id) do
    lease = Keyword.get(opts, :lease)

    cond do
      not is_nil(lease) and not match?(%AshA2A.Authority.Lease{}, lease) ->
        refuse(:invalid_command_input, :lease)

      true ->
        command =
          case build_command(task_id, opts) do
            {:ok, command} -> command
            _ -> nil
          end

        if is_nil(command) and not is_nil(lease) do
          refuse(:invalid_command_input, :command_identity_missing)
        else
          gate_opts =
            Keyword.take(opts, [
              :kill_switch_class,
              :kill_switch,
              :lease,
              :lease_public_key,
              :rdf_state,
              :conservation,
              :alg,
              :profile,
              :refuse_replay,
              :store,
              :store_opts
            ])

          with :ok <- admit_command_gates(command, gate_opts),
               :ok <- admit_finops_gate(message, opts) do
            :ok
          end
        end
    end
  end

  defp admit_command_gates(command, gate_opts) do
    case AshA2A.CommandBus.admit_gates(command, gate_opts) do
      :ok -> :ok
      {:error, refusal} -> to_refusal(refusal)
    end
  end

  defp admit_finops_gate(%AshA2A.Protocol.Message{metadata: metadata}, opts) do
    case Application.get_env(:ash_a2a, :finops) do
      v when v in [nil, false] ->
        :ok

      conf ->
        store = finops_store(conf)
        request = metadata
        estimate = Keyword.get(opts, :estimated_tokens, 0)

        try do
          case AshA2A.FinOps.BudgetEnforcer.authorize(store, request, estimated_tokens: estimate) do
            {:ok, _chargeback_tag} -> :ok
            {:error, refusal} -> to_refusal(refusal)
          end
        catch
          :exit, reason
          when reason != :shutdown and not (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
            refuse(:missing_evidence, %{reason: :budget_store_unavailable, detail: reason})
        end
    end
  end

  defp finops_store(conf) when is_list(conf),
    do: Keyword.get(conf, :budget_store, AshA2A.FinOps.BudgetStore)

  defp finops_store(conf) when is_map(conf),
    do: Map.get(conf, :budget_store, AshA2A.FinOps.BudgetStore)

  defp finops_store(_conf), do: AshA2A.FinOps.BudgetStore

  defp to_refusal(%{code: :refused_lease, mask: mask}),
    do: refuse(:refused_lease, %{mask: mask})

  defp to_refusal(%{code: :conservation_refused, reason: reason}),
    do: refuse(:conservation_refused, reason)

  defp to_refusal(%{code: code, detail: detail}), do: refuse(code, detail)
  defp to_refusal(%{code: code}), do: refuse(code, nil)

  defp build_command(task_id, opts) do
    capability_id =
      case Keyword.get(opts, :skill) do
        %AshA2A.Skill{id: id} -> id
        _ -> Keyword.get(opts, :capability_id)
      end

    with true <- is_binary(capability_id),
         agent when not is_nil(agent) <- Keyword.get(opts, :agent_id),
         principal when not is_nil(principal) <- Keyword.get(opts, :principal_id) do
      {:ok,
       AshA2A.Command.new(capability_id,
         agent_id: agent,
         principal_id: principal,
         task_id: task_id,
         semantic_subject: Keyword.get(opts, :semantic_subject)
       )}
    else
      false -> refuse(:invalid_command_input, :command_identity_missing)
      nil -> refuse(:invalid_command_input, :command_identity_missing)
    end
  rescue
    _ -> refuse(:invalid_command_input, :command_identity_invalid)
  end

  defp refuse(code, detail), do: {:error, {:admission_refused, code, detail}}

  # A provider that raises/throws/exits (other than OTP `:shutdown`) still gets a
  # placement receipt: the failure becomes a typed `{:error, {:provider_failed, ...}}` result.
  defp safe_dispatch_or_resume(task_id, message, opts) do
    dispatch_or_resume(task_id, message, opts)
  rescue
    exception ->
      {:error,
       {:provider_failed, {:exception, exception.__struct__, Exception.message(exception)}}}
  catch
    :exit, reason
    when reason != :shutdown and not (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
      {:error, {:provider_failed, {:exit, reason}}}

    :throw, value ->
      {:error, {:provider_failed, {:throw, value}}}
  end

  # The binding-survival core: probe the run for this task id, then either
  # adopt+attempt a fresh run, resume a parked one, or pass a still-running /
  # sealed one through untouched.
  defp dispatch_or_resume(task_id, message, opts) do
    payload = message_payload(message)

    case @provider.status(task_id, opts) do
      # no run yet (or a pending record never attempted): start-or-adopt, then
      # one attempt. Dispatch inputs default to the dispatch message's payload.
      probe
      when probe == {:error, :no_such_run} or
             (tuple_size(probe) == 3 and elem(probe, 0) == :ok and elem(probe, 1) == :submitted) ->
        with {:ok, model} <- required_opt(opts, :model),
             {:ok, bindings} <- required_opt(opts, :bindings),
             :ok <- check_input_required(model, opts) do
          inputs = Keyword.get(opts, :inputs, payload)

          task_id
          |> @provider.dispatch(model, bindings, Keyword.put(opts, :inputs, inputs))
          |> prompt_result(task_id, opts)
        end

      # parked on an Await step: the follow-up payload IS the resume signal.
      # An ambiguous waiter set is refused by the provider ({:ambiguous_waiters, names}).
      {:ok, :input_required, _waiters} ->
        task_id
        |> @provider.resume(payload, opts)
        |> prompt_result(task_id, opts)

      # deadline-parked (polling): a message cannot resume it (the provider
      # would refuse :no_signal_waiter); pass through untouched.
      {:ok, :working, _detail} = working ->
        working

      # terminal: the sealed state is the standing goal state — return it
      # unchanged, never re-dispatch (idempotence across the binding).
      {:ok, _terminal_state, _detail} = sealed ->
        sealed

      # typed provider-level failure on the status probe (missing :store,
      # unmapped status, ...): propagate, never a CaseClauseError
      {:error, _reason} = error ->
        error
    end
  end

  # -- input-required ---------------------------------------------------------

  # A plan containing an Await step parks; refuse before dispatch when the
  # skill (`:skill` opt) or explicit `:supports_input_required?` opt does not
  # support input-required.
  defp check_input_required(model, opts) do
    if has_await?(model) and not supports_input_required?(model, opts),
      do: {:error, :input_required_unsupported},
      else: :ok
  end

  defp supports_input_required?(model, opts) do
    Keyword.get(opts, :supports_input_required?, false) == true or
      AshA2A.Execution.InputRequired.supports?(Keyword.get(opts, :skill), model)
  end

  @doc false
  defdelegate has_await?(model), to: AshA2A.Execution.InputRequired, as: :plan_has_await?

  # Parked waiter -> `[%Part.Text{}]` prompt, never a bare waiter name.
  defp prompt_result({:ok, :input_required, waiters}, task_id, opts) do
    plan_text =
      case @provider.status(task_id, opts) do
        {:ok, _state, %{result: result}} -> plan_text(result)
        _ -> nil
      end

    {:ok, :input_required, [prompt_part(waiters, plan_text)]}
  end

  defp prompt_result(other, _task_id, _opts), do: other

  defp plan_text(text) when is_binary(text) and text != "", do: text

  defp plan_text(%{} = m) do
    Enum.find_value([:plan_text, "plan_text", :plan, "plan"], fn k ->
      case Map.get(m, k) do
        t when is_binary(t) and t != "" -> t
        _ -> nil
      end
    end)
  end

  defp plan_text(_), do: nil

  defp prompt_part(waiters, plan_text) do
    names = if is_list(waiters), do: Enum.join(waiters, ", "), else: "unknown"
    generic = "confirmation required: #{names}"
    text = if plan_text, do: plan_text <> "\n\n" <> generic, else: generic
    %AshA2A.Protocol.Part.Text{text: text}
  end

  # -- internals --------------------------------------------------------------

  defp pplan_opts(execution_config) do
    case Keyword.get(execution_config, :pplan) do
      opts when is_list(opts) ->
        if Enum.all?(opts, &match?({key, _} when is_atom(key), &1)) do
          resolve_opts(opts)
        else
          {:error, {:invalid_opt, {:pplan, :non_keyword_entries}}}
        end

      nil ->
        {:error, {:missing_opt, :pplan}}

      other ->
        {:error, {:invalid_opt, {:pplan, other}}}
    end
  end

  # every opt value may be an MFA, resolved here so a runtime-built
  # store/model/bindings is reachable from compile-time agent opts
  defp resolve_opts(opts) do
    Enum.reduce_while(opts, {:ok, []}, fn {key, value}, {:ok, acc} ->
      case resolve_value(value) do
        {:ok, resolved} -> {:cont, {:ok, [{key, resolved} | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_opt, {key, reason}}}}
      end
    end)
    |> case do
      # last duplicate key wins (Keyword.new/2 semantics, relied on by callers
      # that append overrides)
      {:ok, acc} ->
        {:ok,
         acc
         |> Enum.reverse()
         |> Enum.reduce(%{}, fn {k, v}, m -> Map.put(m, k, v) end)
         |> Map.to_list()}

      error ->
        error
    end
  end

  defp resolve_value({:mfa, m, f, a}) when is_atom(m) and is_atom(f) and is_list(a),
    do: call_mfa(m, f, a)

  defp resolve_value({m, f, a} = value) when is_atom(m) and is_atom(f) and is_list(a) do
    if Code.ensure_loaded?(m) and function_exported?(m, f, length(a)),
      do: call_mfa(m, f, a),
      else: {:ok, value}
  end

  defp resolve_value(value), do: {:ok, value}

  defp call_mfa(m, f, a) do
    {:ok, apply(m, f, a)}
  rescue
    exception ->
      {:error, {:mfa_failed, {exception.__struct__, Exception.message(exception)}}}
  catch
    :exit, reason
    when reason != :shutdown and not (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
      {:error, {:mfa_failed, {:exit, reason}}}

    :throw, value ->
      {:error, {:mfa_failed, {:throw, value}}}
  end

  defp required_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        {:error, {:missing_opt, key}}
    end
  end

  # Same data-payload merge `AshA2A.Agent` performs for dispatch input.
  defp message_payload(%AshA2A.Protocol.Message{parts: parts}) do
    Enum.reduce(parts, %{}, fn
      %AshA2A.Protocol.Part.Data{data: data}, acc when is_map(data) -> Map.merge(acc, data)
      _other, acc -> acc
    end)
  end

  defp metadata(opts) do
    case opts[:store] do
      nil -> %{}
      store -> %{store: inspect(store)}
    end
  end
end
