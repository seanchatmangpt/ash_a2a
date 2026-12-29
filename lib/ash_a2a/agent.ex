# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Agent do
  @moduledoc """
  Generates a real, runnable `AshA2A.Protocol.Agent` GenServer for an `AshA2A`-extended
  resource or domain, so a compiled capability index has an actual supervised
  process a caller can send an `AshA2A.Protocol.Message` to -- not just a synchronous
  `AshA2A.Dispatcher.dispatch/6` function call.

      defmodule MyApp.EchoAgent do
        use AshA2A.Agent, resource_or_domain: MyApp.Echo
      end

      # under a supervisor:
      children = [
        {AshA2A.Protocol.AgentSupervisor, agents: [MyApp.EchoAgent]}
      ]

  The generated `agent_card/0` is built from the real, persisted, verified
  capability index (`AshA2A.Info.agent_card/2`, PRD §3.2) -- never
  hand-written -- so the agent process can never advertise a skill dispatch
  can't serve.

  `handle_message/2` reads the target skill name from the inbound
  `AshA2A.Protocol.Message`'s `metadata[:skill]` (or `"skill"` string key, matching
  `AshA2A.ContextResolver`'s own atom-then-string metadata lookup
  convention). A resource/domain with exactly one compiled skill lets the
  caller omit `:skill` metadata entirely -- that single skill is dispatched
  by default. Either way, dispatch runs through the real
  `AshA2A.Dispatcher.dispatch/6` path (PRD §3.2/§3.5), so an agent process
  built with this macro can never diverge from what `AshA2A.Info.agent_card/2`
  advertises.

  The full `AshA2A.Protocol.Agent.context()` (`task_id`, `context_id`, `history`,
  `metadata`) that `handle_message/2` receives is never discarded: `history`
  -- the accumulated multi-turn transcript `Protocol.Agent.Runtime` builds for a
  continued (`task_id:`) task (`~/xaas/deps/a2a/lib/a2a/agent.ex:69-90,
  130-135`) -- is threaded straight through to
  `AshA2A.Dispatcher.dispatch/6`, which folds it into the Ash `context:` opt
  as `:a2a_history` (see `__dispatch__/3` and `task_history/1` below).

  ## Concurrency, ownership and admission

  The generated GenServer no longer runs handlers inside its own mailbox.
  `AshA2A.Transport.Runtime` replaces `AshA2A.Protocol.Agent`'s `{:message, ...}` clause:
  by default (`execution: [mode: :async]`) each message runs in a monitored
  worker, so a slow Ash action or LLM compile does not block `tasks/get`,
  `tasks/list`, `tasks/cancel` or other callers, and a crashing handler
  fails only its own task. A global `max_in_flight` cap (default 256) and an
  optional per-principal `rate_limit: {count, per_ms}` refuse excess load
  with typed `:server_busy`/`:rate_limited` errors. `mode: :inline` restores
  the old serialized behavior. `tasks/cancel` on a task whose worker is still
  running interrupts it: the worker is killed, the pending send replies with
  the `:canceled` task and a late worker result is dropped
  (`execution: [cancel_in_flight: :refuse]` restores the `:not_cancelable`
  refusal). Inline mode and `adapter: :pplan` can only be cancelled after the
  run finished.

  Tasks are owned by the verified principal that created them: a different
  principal continuing a task gets `{:error, :not_found}`, and a continuation
  always runs under the *current* call's verified auth. Serve agents over
  HTTP with `AshA2A.Transport.Plug` (owner-scoped `tasks/*`, no credential
  echo, truthful AgentCard capabilities), not the raw `AshA2A.Protocol.Plug`.

  ## Reply mode: task or bare Message

  Every skill answers with a task unless it is declared `reply :message` in
  the `a2a` DSL. A message-only skill answers `message/send` with a bare
  Message carrying the action's result; nothing is stored, and a stream of it
  is exactly one Message frame (A2A v1.1 3.1.2, the message-only pattern).
  For every other skill a stream is admitted first: the Task is stored and
  sent before the action runs, then one event per mutation follows. The
  generated `reply_mode/1` (`c:AshA2A.Protocol.Agent.reply_mode/1`) reads the
  declaration through `AshA2A.Info.skill/2`; override it to decide another
  way.

  ## Send options (parity with the bare protocol agent)

  `AshA2A.Protocol.Agent.call` options honoured here: `:return_immediately`
  (reply with the stored `:submitted`/`:working` task, run the handler in a
  worker, fold the result in without overwriting a terminal state),
  `:accepted_output_modes` (applied to the final task's artifacts),
  `:validate_input_modes` (default `true`; `false` opts out; also settable in
  `execution:`). A `task_id` whose `contextId` differs from the stored task's
  answers `{:error, :context_mismatch}` (wire requests keep `:not_found`);
  `referenceTaskIds` must be visible to the caller (else `{:error,
  :not_found}`) and supply the context when the message has none.

  ## Authentication (fail closed)

  `config :ash_a2a, :require_authenticated_caller` defaults to `true`: an
  unauthenticated caller cannot run `:observe` skills or semantic
  compilation. Per agent: `use AshA2A.Agent, resource_or_domain: R,
  require_authenticated_caller: false` or `public_skills: [:greet]`.
  """

  # Per-agent dispatch options (never forwarded to the AgentCard builder):
  #   * `:require_authenticated_caller` -- overrides
  #     `config :ash_a2a, :require_authenticated_caller` (default `true`).
  #   * `:public_skills` -- skill names/ids an unauthenticated caller may
  #     still invoke when authentication is required.
  #   * `:observe_generic_actions` -- RFC-SA2A-004 S21: skill names whose
  #     author-declared `consequence: :observe` on a generic `:action` (whose
  #     body Ash cannot prove side-effect-free) is explicitly accepted for
  #     direct, unreceipted dispatch. Without listing here (or in
  #     `:public_skills`) such a skill is refused `:consequence_unclassified`.
  @dispatch_opt_keys [
    :require_authenticated_caller,
    :public_skills,
    :observe_generic_actions,
    :strict_observe_generic_actions,
    :kill_switch_class,
    :kill_switch,
    :estimated_tokens
  ]

  # Bound on the caller-supplied `metadata["context"]` map (SEC-11), measured
  # as its external term size.
  @max_client_context_bytes 8192

  @doc false
  defmacro __using__(opts) do
    {resource_or_domain_ast, agent_opts_ast} = Keyword.pop!(opts, :resource_or_domain)

    # `use AshA2A.Protocol.Agent, card_opts` (below) expands `AshA2A.Protocol.Agent.__using__/1` at
    # *this* macro-expansion time, and that macro reads `card_opts` with
    # `Keyword.has_key?/2` directly on the AST it's given -- it cannot accept
    # a runtime function-call expression. `resource_or_domain` and the rest
    # of `opts` are always literal (a module alias, literal strings/atoms),
    # so both are resolved for real right here at compile time --
    # `Macro.expand/2` for the module alias, `Code.eval_quoted/3` for the
    # rest -- and the resulting card is embedded as a literal keyword list
    # via `bind_quoted`, exactly what `AshA2A.Protocol.Agent.__using__/1` requires.
    resource_or_domain = Macro.expand(resource_or_domain_ast, __CALLER__)
    {agent_opts, _bindings} = Code.eval_quoted(agent_opts_ast, [], __CALLER__)
    {execution_opts, agent_opts} = Keyword.pop(agent_opts, :execution, [])
    AshA2A.Domain.Verifiers.VerifyExecution.validate!(execution_opts, __CALLER__.module)
    {dispatch_opts, agent_opts} = Keyword.split(agent_opts, @dispatch_opt_keys)
    card_opts = __card_opts__(resource_or_domain, agent_opts)

    # `unquote(Macro.escape(card_opts))` (not `bind_quoted`) splices the
    # already-computed literal keyword list directly into the AST this
    # macro returns -- so when the caller's `use AshA2A.Protocol.Agent, <that literal>`
    # expands, `AshA2A.Protocol.Agent.__using__/1` receives the real keyword list AST,
    # not a runtime variable reference it can't inspect at macro-expansion
    # time (which is what `bind_quoted` would produce here).
    quote do
      use AshA2A.Protocol.Agent, unquote(Macro.escape(card_opts))

      @ash_a2a_resource_or_domain unquote(resource_or_domain)

      # Accessor so `Transport.Runtime` can resolve the dispatched skill against the bound
      # resource or domain (needed to resolve `supports_input_required?: :auto`).
      @doc false
      def __ash_a2a_resource_or_domain__, do: @ash_a2a_resource_or_domain

      @ash_a2a_execution unquote(Macro.escape(execution_opts))
      @ash_a2a_dispatch_opts unquote(Macro.escape(dispatch_opts))

      # SEC-01/SEC-03: `AshA2A.Protocol.Agent`'s own `{:message, ...}` clause runs the
      # handler inside this GenServer and continues a task under its STORED
      # auth. `AshA2A.Transport.Runtime` replaces that clause (owner check,
      # auth rebinding, CSPRNG task ids, admission limits, off-mailbox
      # execution) and adds the owner-scoped reads `AshA2A.Transport.Plug`
      # uses. Every other call falls through to `AshA2A.Protocol.Agent` unchanged.
      defoverridable handle_call: 3

      @impl GenServer
      def handle_call({:message, message, opts}, from, state) do
        AshA2A.Transport.Runtime.handle_message_call(
          __MODULE__,
          @ash_a2a_execution,
          message,
          opts,
          from,
          state
        )
      end

      def handle_call({:ash_a2a_get_task, principal, task_id}, _from, state) do
        {:reply, AshA2A.Transport.Runtime.get_task_for(state, principal, task_id), state}
      end

      # v1.1 `tasks/get` options: `timeline_length:`, `current_generation:`
      # (long-poll; parks the caller until the generation advances or the
      # `:long_poll_timeout_ms` deadline).
      def handle_call({:ash_a2a_get_task, principal, task_id, opts}, from, state)
          when is_list(opts) do
        AshA2A.Transport.Runtime.get_task_call(state, principal, task_id, opts, from)
      end

      def handle_call({:ash_a2a_list_tasks, principal, params}, _from, state) do
        {:reply, AshA2A.Transport.Runtime.list_tasks_for(state, principal, params), state}
      end

      # A cancel racing a running handler interrupts the worker (default,
      # `AshA2A.Transport.Runtime.cancel_in_flight/3`); the opt-in
      # `cancel_in_flight: :refuse` restores the `:not_cancelable` refusal.
      def handle_call({:cancel, task_id} = request, from, state) do
        cond do
          not AshA2A.Transport.Runtime.in_flight?(task_id) ->
            AshA2A.Transport.Runtime.wake_reply(super(request, from, state))

          Keyword.get(
            AshA2A.Transport.Runtime.config(@ash_a2a_execution),
            :cancel_in_flight,
            :interrupt
          ) == :refuse ->
            {:reply, {:error, :not_cancelable}, state}

          true ->
            case AshA2A.Transport.Runtime.cancel_in_flight(__MODULE__, state, task_id) do
              :not_in_flight -> super(request, from, state)
              reply -> reply
            end
        end
      end

      # Every other call (e.g. `:apply_artifact_updates`) may advance a task's
      # generation: release any long-poll `tasks/get` it satisfies.
      def handle_call(request, from, state),
        do: AshA2A.Transport.Runtime.wake_reply(super(request, from, state))

      # Casts (`:stream_done` folds the final artifact + status) advance the
      # generation too.
      defoverridable handle_cast: 2

      @impl GenServer
      def handle_cast(msg, state),
        do: AshA2A.Transport.Runtime.wake_reply(super(msg, state))

      # Generated catch-all: every `handle_info` clause the ported
      # `AshA2A.Protocol.Agent` defines (task_done, DOWN/subscriber cleanup)
      # precedes this wrapper in clause order, so only messages NONE of those
      # clauses match land here. In particular every `{:DOWN, ...}` message is
      # consumed by the ported agent's DOWN clause (which also drops a
      # subscriber's monitor when it is not a task worker), so none reaches
      # this clause. The runtime recognizes `:ash_a2a_task_done` and its own
      # (watcher-era, backup) DOWN shape; anything else unhandled falls
      # through to `unexpected_info/3`.
      @impl GenServer
      def handle_info(msg, state) do
        case AshA2A.Transport.Runtime.handle_info(msg, state) do
          :unhandled -> AshA2A.Transport.Runtime.unexpected_info(__MODULE__, msg, state)
          reply -> reply
        end
      end

      defoverridable handle_call: 3, handle_info: 2

      @impl AshA2A.Protocol.Agent
      def handle_message(message, context) do
        reply =
          AshA2A.Agent.__dispatch__(
            @ash_a2a_resource_or_domain,
            message,
            context,
            @ash_a2a_dispatch_opts
          )

        AshA2A.Agent.__shape_reply__(@ash_a2a_resource_or_domain, message, reply)
      end

      defoverridable handle_message: 2

      # A skill declared `reply: :message` answers with a bare Message and no
      # task; every other message is answered with a task, admitted first on a
      # stream (`c:AshA2A.Protocol.Agent.reply_mode/1`).
      @impl AshA2A.Protocol.Agent
      def reply_mode(message),
        do: AshA2A.Agent.__reply_mode__(@ash_a2a_resource_or_domain, message)

      defoverridable reply_mode: 1

      # `AshA2A.Protocol.Agent.__using__/1` (`~/xaas/deps/a2a/lib/a2a/agent.ex:192-195`)
      # already `defoverridable`s its own `handle_cancel(_context), do: :ok`
      # default, so this real override -- rather than the inherited no-op --
      # is what actually runs from `handle_call({:cancel, task_id}, ...)`
      # (`~/xaas/deps/a2a/lib/a2a/agent.ex:305-343`) once the state machine
      # has already confirmed the task is cancelable (not terminal).
      @impl AshA2A.Protocol.Agent
      def handle_cancel(context) do
        AshA2A.Agent.__cancel__(@ash_a2a_resource_or_domain, context)
      end

      defoverridable handle_cancel: 1
    end
  end

  @doc false
  @spec __card_opts__(module(), keyword()) :: keyword()
  def __card_opts__(resource_or_domain, opts) do
    agent_card = AshA2A.Info.agent_card(resource_or_domain, opts)

    [
      name: agent_card.name,
      description: agent_card.description,
      version: agent_card.version,
      skills: agent_card.skills,
      capabilities: agent_card.capabilities,
      default_input_modes: agent_card.default_input_modes,
      default_output_modes: agent_card.default_output_modes,
      supported_interfaces: agent_card.supported_interfaces,
      security_schemes: agent_card.security_schemes,
      security: agent_card.security,
      signatures: agent_card.signatures
    ]
  end

  # `AshA2A.CommandBus.run/4` is the canonical receipted route to
  # `AshA2A.Dispatcher.dispatch/6` -- it calls `dispatch/6` internally with
  # this exact same `skill_name`/`message`/`resource_or_domain`/`history`/
  # `auth_identity` shape (`command_bus.ex:32-38`), so routing every real
  # dispatch through it here does not change what actually executes or how
  # its reply is shaped; it wraps that unchanged execution with admission
  # (capability/action resolution), a claim against the configured
  # `ReceiptStore` (real replay/conflict detection for a caller-supplied
  # stable `command_id`), and a committed `AshA2A.Receipt` for every real
  # outcome. Before this change, the default `AshA2A.Protocol.Agent` path -- the only
  # path any deployed agent actually uses -- called `Dispatcher.dispatch/6`
  # directly and left `CommandBus` reachable only from the parallel,
  # opt-in `Reactor.ExecuteCommand`/`Delivery.Durable`/`Execution.FLAME` routes,
  # so no default-path invocation ever left a receipt and `CommandBus` was
  # not, in fact, the sole DO path its own moduledoc claims to be.
  #
  # `command_id` is the real, canonical, protocol-native
  # `AshA2A.Protocol.Message.message_id` (see `build_command/4` below for the full
  # rationale), not a fresh id generated per call -- so a genuine client
  # retry (same `message_id`) engages `CommandBus`'s real replay/conflict
  # detection through this default path too, the same as it always did for
  # `Reactor.ExecuteCommand`/`Delivery.Durable` callers that already construct
  # a `Command` with a stable, caller-chosen id. The gains for every
  # default-path dispatch here are: (1) a persisted `AshA2A.Receipt` for
  # every consequence-bearing outcome, where none existed before; (2) a
  # real, fail-closed `AshA2A.Authority` admission gate ahead of `:change`/
  # `:external_do` consequences -- decided from the already-verified
  # `auth_identity` by `AshA2A.Authority.Grant.authorize/3` (`nil` for an
  # unauthenticated caller, AND `nil` for an authenticated caller holding no
  # real capability grant, so either is refused with `:authority_required`
  # before ever reaching the Ash action, matching this module's existing
  # fail-closed convention elsewhere). Authentication alone does NOT confer
  # this authority -- see `build_command/4` below and
  # `AshA2A.Authority.Grant` for the RFC-SA2A-001 S29 escalation that
  # behavior was. This gate does not replace or tighten Ash's own
  # actor/policy authorization, which still runs exactly as before inside
  # the wrapped `Dispatcher.dispatch/6` call; it only adds a receipted
  # admission gate ahead of it.
  #
  # Routing is by `skill.consequence` -- real capability truth computed once
  # at compile time (`AshA2A.CapabilityIndex.Compiler`, `AshA2A.Skill`'s
  # @moduledoc) -- never by re-deriving a binary "read or not" judgment from
  # `action.type` here. Four branches:
  #
  #   * `:observe` -- direct `Dispatcher.dispatch/6`, no `CommandBus`. This
  #     also covers a streaming `:read` (PRD §3.7,
  #     `Dispatcher.run_read_stream/4`) correctly: `AshA2A.Receipt.
  #     from_reply/4`'s `summarize/1` would otherwise collapse a real
  #     `{:stream, enumerable}` reply into the placeholder
  #     `{:stream, :enumerable}` before a caller could ever consume it.
  #   * `:change` / `:external_do` -- routed through `AshA2A.CommandBus.run/4`
  #     for real admission/authority/receipt.
  #   * `:unknown` -- an unclassified generic `:action` skill. Refused
  #     closed with a typed `:consequence_unclassified` code *before* any
  #     dispatch attempt at all -- never executed, on the theory that a
  #     capability nobody has yet declared safe must not be reachable
  #     through the default agent path merely because no one classified it.
  #     (`CommandBus.admit/2` also refuses `:unknown` independently, for any
  #     caller reaching it directly -- this is defense in depth, not the
  #     only enforcement point.)
  #   * A skill lookup failure returns `{:error, {:skill_lookup, reason}}`
  #     directly (with `route: :refused`, after preserving `:unauthenticated`
  #     precedence via `authenticated/3`) rather than routing through
  #     `:observe` / `AshA2A.Dispatcher.dispatch_observe/6`.
  # v26.9.14: the explicit semantic-compilation A2A surface. Two independent
  # gates, both real capability truth or real caller-supplied signal --
  # never a content sniff of unstructured text, never a fallback for an
  # unrecognized skill name: (1) the target resource/domain declared
  # `a2a do semantic_requests true end` (`AshA2A.Info.
  # semantic_requests_enabled?/1`, compiled DSL truth); (2) the caller's own
  # inbound message sets `:semantic_request`/`"semantic_request"` metadata
  # to `true` (`AshA2A.MetadataKey`'s existing atom-then-string convention,
  # the same one `:skill` metadata already uses). A message missing either
  # gate falls straight through to the ordinary skill-resolution path below
  # exactly as before this feature existed -- this branch adds a new,
  # explicit route, it does not change the meaning of any existing message.
  #
  # SEC-02: the whole dispatch is shape-checked first and wrapped in
  # rescue/catch, so one malformed request or handler bug fails only its own
  # task with a typed error (`AshA2A.Transport.SafeError`, opaque `ref`, full
  # detail logged server-side) -- it never crashes the shared agent process.
  #
  # SEC-05: when authentication is required (the default, see
  # `authentication_required?/1`), an unauthenticated caller is refused with
  # `%{code: :unauthenticated}` before any `:observe` skill or semantic
  # compilation runs, unless the skill is listed in `:public_skills`.
  @doc false
  @spec __dispatch__(
          module(),
          AshA2A.Protocol.Message.t(),
          AshA2A.Protocol.Agent.context() | map(),
          keyword()
        ) ::
          AshA2A.Dispatcher.reply()
  def __dispatch__(resource_or_domain, message, context, opts \\ [])

  def __dispatch__(resource_or_domain, %AshA2A.Protocol.Message{} = message, context, opts) do
    with :ok <- validate_message(message) do
      history = task_history(context)
      auth_identity = verified_auth_identity(context)

      if semantic_request?(resource_or_domain, message) do
        emit_route(resource_or_domain, %{route: :semantic})

        with :ok <- authenticated(auth_identity, nil, opts),
             :ok <- check_kill_switch(opts),
             {:ok, finops_ctx} <- finops_gate(message, opts) do
          reply =
            dispatch_semantic(resource_or_domain, message, continuation_principal(auth_identity))

          case settle_finops(finops_ctx, reply) do
            :ok -> reply
            {:error, _refusal} = refusal -> refusal
          end
        end
      else
        message = merge_turn_history(message, history)
        dispatch_skill(resource_or_domain, message, history, auth_identity, opts)
      end
    end
  rescue
    error -> {:error, AshA2A.Transport.SafeError.internal(:internal_error, error, __STACKTRACE__)}
  catch
    kind, reason ->
      {:error,
       AshA2A.Transport.SafeError.internal(:internal_error, {kind, reason}, __STACKTRACE__)}
  end

  def __dispatch__(_resource_or_domain, _message, _context, _opts) do
    {:error, %{code: :invalid_message}}
  end

  @doc false
  # `:message` when the message names a skill declared `reply: :message`
  # (`AshA2A.Info.skill/2`), else `:task`.
  @spec __reply_mode__(module(), term()) :: :task | :message
  def __reply_mode__(resource_or_domain, %AshA2A.Protocol.Message{} = message) do
    with {:ok, skill_name} <- resolve_skill_name(resource_or_domain, message),
         {:ok, %AshA2A.Skill{reply: :message}} <-
           AshA2A.Info.skill(resource_or_domain, skill_name) do
      :message
    else
      {:ok, %AshA2A.Skill{}} -> :task
      {:error, _reason} -> :task
    end
  rescue
    _ -> :task
  end

  def __reply_mode__(_resource_or_domain, _message), do: :task

  @doc false
  # The result of a `reply: :message` skill is the Message itself. A refusal,
  # an input request or a stream is not a result and keeps its own shape (the
  # runtime then answers with a task after all).
  def __shape_reply__(resource_or_domain, message, {:reply, parts} = reply) do
    if __reply_mode__(resource_or_domain, message) == :message,
      do: {:message, parts},
      else: reply
  end

  def __shape_reply__(resource_or_domain, message, {:stream, enum} = reply) do
    # A message-only skill has no task to append chunks to: its parts are one
    # Message.
    if __reply_mode__(resource_or_domain, message) == :message,
      do: {:message, Enum.to_list(enum)},
      else: reply
  end

  def __shape_reply__(_resource_or_domain, _message, reply), do: reply

  @doc """
  Typed refusal codes this module (and the dispatch surface it guards)
  returns, classified for S42 totality.
  """
  @spec __sa2a_refusal_codes__() :: %{atom() => atom()}
  def __sa2a_refusal_codes__ do
    %{
      invalid_message: :refused_structure,
      invalid_metadata: :refused_structure,
      invalid_context: :refused_structure,
      invalid_input: :refused_structure,
      context_too_large: :refused_bounds,
      unauthenticated: :refused_identity,
      internal_error: :blocked_unknown
    }
  end

  # Shape checks on the untrusted wire message: `metadata` must be a map,
  # `metadata["context"]` absent or a bounded map, and every Data part's
  # `data` a map. Each failure is a typed refusal, never an exception.
  defp validate_message(%AshA2A.Protocol.Message{metadata: metadata, parts: parts}) do
    cond do
      not (is_nil(metadata) or is_map(metadata)) ->
        {:error, %{code: :invalid_metadata}}

      not valid_context?(metadata || %{}) ->
        {:error, %{code: :invalid_context}}

      context_too_large?(metadata || %{}) ->
        {:error, %{code: :context_too_large, max_bytes: @max_client_context_bytes}}

      not (is_list(parts) and Enum.all?(parts, &valid_part?/1)) ->
        {:error, %{code: :invalid_input}}

      true ->
        :ok
    end
  end

  defp valid_context?(metadata) do
    case AshA2A.MetadataKey.fetch(metadata, :context) do
      {:ok, context} -> is_nil(context) or is_map(context)
      :error -> true
    end
  end

  defp context_too_large?(metadata) do
    case AshA2A.MetadataKey.get(metadata, :context) do
      %{} = context -> :erlang.external_size(context) > @max_client_context_bytes
      _ -> false
    end
  end

  defp valid_part?(%AshA2A.Protocol.Part.Data{data: data}), do: is_map(data)
  defp valid_part?(_part), do: true

  defp authenticated(auth_identity, skill_name, opts) do
    cond do
      not is_nil(auth_identity) -> :ok
      not authentication_required?(opts) -> :ok
      public_skill?(skill_name, opts) -> :ok
      true -> {:error, %{code: :unauthenticated}}
    end
  end

  defp authentication_required?(opts) do
    case Keyword.fetch(opts, :require_authenticated_caller) do
      {:ok, value} -> value != false
      :error -> Application.get_env(:ash_a2a, :require_authenticated_caller, true) != false
    end
  end

  defp public_skill?(nil, _opts), do: false

  defp public_skill?(skill_name, opts) do
    opts
    |> Keyword.get(:public_skills, [])
    |> Enum.any?(&(to_string(&1) == to_string(skill_name)))
  end

  # A2A's `:input_required` continuation calls `handle_message/2` with only the
  # follow-up message; the first turn's `AshA2A.Protocol.Part.Data` arguments live solely in
  # `context.history`. Fold every prior `:user` turn's Data, oldest to newest,
  # under the current message's Data (current turn wins on key collision), so a
  # follow-up that supplies only the missing field completes the action.
  # Only argument *data* is folded -- metadata is never merged across turns, so
  # skill/actor/context metadata stays exactly what the current caller sent.
  # (Carried from preserve/v26.9.22/stash-4 `merge_turn_history/2`, minus its
  # cross-turn metadata merge.)
  defp merge_turn_history(%AshA2A.Protocol.Message{} = message, [_ | _] = history) do
    prior =
      history
      |> Enum.filter(&match?(%AshA2A.Protocol.Message{role: :user}, &1))
      |> Enum.reject(&(&1.message_id == message.message_id))
      |> Enum.reduce(%{}, fn %AshA2A.Protocol.Message{parts: parts}, acc ->
        Enum.reduce(parts, acc, fn
          %AshA2A.Protocol.Part.Data{data: data}, acc when is_map(data) -> Map.merge(acc, data)
          _other, acc -> acc
        end)
      end)

    if prior == %{} do
      message
    else
      {data_parts, other_parts} =
        Enum.split_with(message.parts, &match?(%AshA2A.Protocol.Part.Data{}, &1))

      current =
        Enum.reduce(data_parts, %{}, fn %AshA2A.Protocol.Part.Data{data: data}, acc ->
          Map.merge(acc, data)
        end)

      %{message | parts: [AshA2A.Protocol.Part.Data.new(Map.merge(prior, current)) | other_parts]}
    end
  end

  defp merge_turn_history(message, _history), do: message

  defp semantic_request?(resource_or_domain, %AshA2A.Protocol.Message{metadata: metadata}) do
    AshA2A.Info.semantic_requests_enabled?(resource_or_domain) and
      AshA2A.MetadataKey.get(metadata || %{}, :semantic_request) == true
  end

  # GAP B: receipt -> feedback -> replan closure. A `:semantic_request`
  # message that ALSO carries `:continuation_fingerprint`/
  # `"continuation_fingerprint"` metadata (same `AshA2A.MetadataKey`
  # atom-then-string convention as `:skill`/`:semantic_request`) names a
  # PRIOR `AshA2A.Semantic.ExecutionPackage`'s own
  # `"execution_package_fingerprint"` (the fingerprint that package's own
  # `to_reply/1` handed back to whichever caller compiled or last replanned
  # it) that the caller wants a NEW candidate replanned from -- real
  # observation folded in, never a fresh, context-blind `Compiler.compile/3`.
  # Replanning is automatic ONLY for a fingerprint that resolves to BOTH a
  # real, previously-stored `ExecutionPackage` (`AshA2A.Semantic.
  # PackageStore.fetch/2`) AND a real, previously-committed `AshA2A.Receipt`
  # correlated to it (`build_command/4` below records exactly how a Command
  # continues a package) -- see `dispatch_semantic_replan/2`. A missing
  # `:continuation_fingerprint` no longer jumps straight to a fresh compile
  # -- as of v26.9.16 (`docs/archive/jira/v26.9.16/PRFAQ.md` item 1) it falls
  # through to `dispatch_semantic_route/2` below, which decides for real,
  # per-message, whether a fresh compile is even the right tier. Every
  # existing caller's *behavior* is still unchanged: a message with no
  # `goal_facts` still ends up at the exact same `dispatch_semantic_compile/2`
  # call it always did (see that function's own routing below), just via
  # one extra real dispatch hop instead of a direct call.
  defp dispatch_semantic(
         resource_or_domain,
         %AshA2A.Protocol.Message{metadata: metadata} = message,
         principal
       ) do
    case AshA2A.MetadataKey.get(metadata || %{}, :continuation_fingerprint) do
      nil ->
        dispatch_semantic_route(resource_or_domain, message, principal)

      fingerprint when is_binary(fingerprint) and fingerprint != "" ->
        dispatch_semantic_replan(resource_or_domain, fingerprint, principal)

      _invalid ->
        {:error, %{code: :continuation_fingerprint_invalid}}
    end
  end

  # NEW in v26.9.16 (`docs/archive/jira/v26.9.16/PRFAQ.md` item 1): the real,
  # production call site for `AshA2A.Planning.RequestRouter` -- previously
  # a fully built, 39-test-covered, adversarially-verified module with zero
  # callers anywhere in this library's own real dispatch surface
  # (`git diff` against this module was empty before this release).
  # `RequestRouter.detect_tier/1` inspects the message's real input
  # (`AshA2A.Dispatcher.fetch_input/1` under the hood, so it sees a
  # `goal_facts` key on a `Data` part, not just top-level `metadata`) and
  # classifies it into exactly one of four real outcomes:
  #
  #   * `{:facts, _envelope}` -- a real, well-formed `goal_facts` map is
  #     present. Routed to the new `dispatch_semantic_goal_facts/2` below,
  #     which reaches the zero-LLM deterministic solver tier
  #     (`HddlDeterministicSynthesis.synthesize/3` via `RequestRouter.route/3`)
  #     instead of the LLM compiler.
  #   * `:invalid_goal_facts` -- a `goal_facts` key is present but its value
  #     is not a map (a real caller error: a malformed structured payload),
  #     fails closed immediately with a typed error rather than silently
  #     downgrading to the LLM tier.
  #   * `:ambiguous_goal_facts_shape` -- no top-level `goal_facts` key, but
  #     the real structured Data-part payload has one nested under some
  #     wrapper key (a real, adversarially-found caller-shape footgun: a
  #     caller sending `{"payload" => {"goal_facts" => ...}}` alongside
  #     real text was previously silently downgraded to the LLM tier
  #     instead of refused). Fails closed immediately, same treatment as
  #     `:invalid_goal_facts` above -- see `RequestRouter.detect_tier/1`'s
  #     own doc for the exact, bounded nested-scan condition.
  #   * `{:text, _text}` -- no `goal_facts` anywhere in the structured
  #     payload, but the message carries real text. Falls through to
  #     `dispatch_semantic_compile/2` UNCHANGED -- the exact same
  #     LLM-compilation call every text-only caller reached before this
  #     release existed.
  #   * `:error` -- neither a `goal_facts` map nor real text. Also falls
  #     through to `dispatch_semantic_compile/2` UNCHANGED, which is what
  #     produces the pre-existing, still-real
  #     `{:error, %{code: :semantic_request_missing_text}}` refusal for a
  #     flagged message with no usable input -- this router-wiring diff
  #     does not touch that refusal's code path or its typed reason.
  #
  # `detect_tier/1` itself is never modified by this wiring -- it is called
  # exactly as it already existed and is already tested.
  # 3rd arg is the transport-verified principal, threaded as the
  # `AshA2A.Identity` struct produced by `continuation_principal/1` (see
  # `__bind_package__/2` below), not a bare string -- a stale post-v1.0
  # retyping spec that dialyzer correctly refused.
  @spec dispatch_semantic_route(module(), AshA2A.Protocol.Message.t(), AshA2A.Identity.t()) ::
          AshA2A.Dispatcher.reply()
  defp dispatch_semantic_route(
         resource_or_domain,
         %AshA2A.Protocol.Message{} = message,
         principal
       ) do
    case AshA2A.Planning.RequestRouter.detect_tier(message) do
      {:facts, _envelope} ->
        dispatch_semantic_goal_facts(resource_or_domain, message, principal)

      :invalid_goal_facts ->
        {:error, %{code: :invalid_goal_facts}}

      :ambiguous_goal_facts_shape ->
        {:error, %{code: :ambiguous_goal_facts_shape}}

      {:text, _text} ->
        dispatch_semantic_compile(resource_or_domain, message, principal)

      :error ->
        dispatch_semantic_compile(resource_or_domain, message, principal)
    end
  end

  # NEW in v26.9.16, the deterministic-tier sibling of
  # `dispatch_semantic_compile/2` below: reached only when
  # `dispatch_semantic_route/2` above has already confirmed (via
  # `RequestRouter.detect_tier/1`) that this message carries a real,
  # well-formed `goal_facts` envelope. `RequestRouter.route/3` re-derives
  # the same tier internally (it is the router's own single real entry
  # point, never re-implemented here) and, for a facts-tier message,
  # dispatches straight to `HddlDeterministicSynthesis.synthesize/3` --
  # `AshA2A.Semantic.Compiler`/`ReqLLM.generate_object/4` is never on this
  # call path, structurally, not just by convention (see
  # `test/ash_a2a/planning/request_router_llm_never_called_test.exs` and
  # this task's own agent-level mirror of that same falsifier).
  #
  # On success, the resulting `AshA2A.Semantic.ExecutionPackage` is stored
  # in `AshA2A.Semantic.PackageStore` and replied via `to_reply/1` -- the
  # identical pattern `dispatch_semantic_compile/2` already uses for its
  # own freshly compiled packages, so a goal-facts-routed package is just
  # as replan-able later (`dispatch_semantic_replan/2` above) as an
  # LLM-compiled one; the two tiers converge on one real, shared package
  # lifecycle from this point on.
  @spec dispatch_semantic_goal_facts(module(), AshA2A.Protocol.Message.t(), AshA2A.Identity.t()) ::
          AshA2A.Dispatcher.reply()
  defp dispatch_semantic_goal_facts(
         resource_or_domain,
         %AshA2A.Protocol.Message{} = message,
         principal
       ) do
    case AshA2A.Planning.RequestRouter.route(resource_or_domain, message) do
      {:ok, package} ->
        package = bind_package_principal(package, principal)
        :ok = AshA2A.Semantic.PackageStore.put(package)
        AshA2A.Semantic.ExecutionPackage.to_reply(package)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `AshA2A.Protocol.Message.text/1` returns the first real `AshA2A.Protocol.Part.Text` part's
  # string, or `nil` if the message carries none (~/xaas/deps/a2a/lib/
  # a2a/message.ex) -- a caller opting into this explicit surface must
  # actually send text to compile; a flagged message with no text is a real
  # caller error, refused closed rather than compiling an empty string.
  #
  # Wrapped in `rescue`: `AshA2A.Semantic.Compiler.compile/3` calls
  # `AshA2A.LLMProfiles.model_spec!/1`, which genuinely `raise`s
  # `ArgumentError` when the required LLM role is unconfigured (a real,
  # deliberate fail-closed design in that module) -- every OTHER dispatch
  # path in this codebase (`AshA2A.Dispatcher`) is careful to never raise,
  # resolving each step through a non-bang API specifically so one caller's
  # malformed/misconfigured request can never crash the real, shared
  # `AshA2A.Protocol.Agent` GenServer process (which would terminate every other
  # in-flight task that process happens to be managing, not just this
  # request). This branch is held to the identical contract: a
  # misconfigured LLM profile becomes a real, typed `{:error, ...}` reply,
  # never an uncaught exception reaching the caller's mailbox.
  #
  # A freshly compiled package is stored in `AshA2A.Semantic.PackageStore`,
  # keyed by its own real `fingerprint`, before its reply is returned -- the
  # same real store `dispatch_semantic_replan/2` below reads from, so a
  # caller that later presents this package's `"execution_package_fingerprint"`
  # back as a `:continuation_fingerprint` can resolve it for real.
  defp dispatch_semantic_compile(
         resource_or_domain,
         %AshA2A.Protocol.Message{} = message,
         principal
       ) do
    case AshA2A.Protocol.Message.text(message) do
      nil ->
        {:error, %{code: :semantic_request_missing_text}}

      text ->
        try do
          case AshA2A.Semantic.Compiler.compile(resource_or_domain, text) do
            {:ok, package} ->
              package = bind_package_principal(package, principal)
              :ok = AshA2A.Semantic.PackageStore.put(package)
              AshA2A.Semantic.ExecutionPackage.to_reply(package)

            {:error, reason} ->
              {:error, reason}
          end
        rescue
          error ->
            {:error,
             AshA2A.Transport.SafeError.internal(
               :semantic_compilation_failed,
               error,
               __STACKTRACE__
             )}
        end
    end
  end

  # Real, concrete GAP B correlation mechanism: `AshA2A.ReceiptStore`
  # (`receipt_store.ex`) only supports lookup by `command_id`, not by an
  # arbitrary correlation field, so `build_command/4` below deliberately uses
  # the caller-supplied `continuation_fingerprint` itself AS the closing
  # command's `command_id` whenever one is present -- no second, parallel
  # index is invented; the EXISTING command_id-keyed `ReceiptStore.fetch/2`
  # does the whole job once the correlation key is chosen this way. Fetching
  # `AshA2A.Identity.command(fingerprint)` here is therefore the real,
  # already-existing lookup path every other receipt retrieval in this
  # codebase uses, not a new one.
  #
  # Two real, independent lookups gate replanning, both fail closed with a
  # distinct typed code rather than ever falling back to a fresh compile:
  # (1) a receipt must have actually been committed under this fingerprint
  # (a REFUSED closing dispatch -- `CommandBus.admit/2` failing -- never
  # reaches `store.claim`/`store.commit`, so no receipt exists to find, and
  # this real absence IS the refusal signal, not a special case); (2) the
  # real `ExecutionPackage` this fingerprint names must still be resolvable
  # in `AshA2A.Semantic.PackageStore`.
  #
  # RFC-SA2A-004 S21 (cross-principal continuation lookup): both lookups are
  # scoped to the verified `principal`. A receipt or package that belongs to
  # a different principal (or a package with no principal binding at all) is
  # answered with the exact same typed not-found error as an absent one, so
  # a foreign caller cannot distinguish "exists for someone else" from
  # "never existed".
  defp dispatch_semantic_replan(resource_or_domain, fingerprint, principal) do
    case resolve_continuation(fingerprint, principal) do
      {:ok, receipt, package} -> replan(resource_or_domain, package, receipt, principal)
      {:error, _reason} = error -> error
    end
  end

  # Principal-scoped continuation resolution (receipt first, then package),
  # shared by the real replan dispatch and `__resolve_continuation__/2`.
  defp resolve_continuation(fingerprint, principal) do
    with {:ok, receipt} <- fetch_continuation_receipt(fingerprint, principal) do
      case fetch_continuation_package(fingerprint, principal) do
        :error ->
          {:error,
           %{code: :continuation_package_not_found, execution_package_fingerprint: fingerprint}}

        {:ok, package} ->
          {:ok, receipt, package}
      end
    end
  end

  @doc false
  # Test/support seam: the exact principal-scoped lookup a real semantic
  # continuation performs before re-synthesis (no LLM call), for the verified
  # `auth_identity`.
  @spec __resolve_continuation__(String.t(), term()) ::
          {:ok, AshA2A.Receipt.t(), struct()} | {:error, map()}
  def __resolve_continuation__(fingerprint, auth_identity),
    do: resolve_continuation(fingerprint, continuation_principal(auth_identity))

  defp fetch_continuation_package(fingerprint, principal) do
    case AshA2A.Semantic.PackageStore.fetch(fingerprint) do
      {:ok, package} ->
        if package_principal(package) == principal, do: {:ok, package}, else: :error

      :error ->
        :error
    end
  end

  # The verified principal a stored package belongs to, bound at write time
  # into the package's own `source.provenance` (no fingerprint input, so the
  # content-addressed identity is unchanged). `nil` = unbound.
  defp package_principal(%{source: %{provenance: %{bound_principal: principal}}}),
    do: principal

  defp package_principal(_package), do: nil

  defp bind_package_principal(%{source: %{provenance: provenance} = source} = package, principal)
       when is_map(provenance) do
    %{
      package
      | source: %{source | provenance: Map.put(provenance, :bound_principal, principal)}
    }
  end

  @doc false
  # Test/support seam: binds `package` to `auth_identity`'s principal exactly
  # as a real agent dispatch does before `PackageStore.put/2`.
  @spec __bind_package__(struct(), term()) :: struct()
  def __bind_package__(package, auth_identity),
    do: bind_package_principal(package, continuation_principal(auth_identity))

  defp continuation_principal(auth_identity),
    do: AshA2A.Identity.principal(auth_identity || "anonymous")

  defp fetch_continuation_receipt(fingerprint, principal) do
    store = AshA2A.CommandBus.default_store()

    case store.fetch(AshA2A.Identity.command(fingerprint), []) do
      {:ok, %AshA2A.Receipt{principal_id: ^principal} = receipt} ->
        {:ok, receipt}

      _other_or_foreign ->
        {:error,
         %{code: :continuation_receipt_not_found, execution_package_fingerprint: fingerprint}}
    end
  end

  # Real re-synthesis, never a fresh `Compiler.compile/3`: `Compiler.
  # replan/4` internally runs `Feedback.from_receipt/2` (projects the real
  # committed receipt into typed, authority-`:none` observation evidence)
  # -> `PlanningIR.with_observation/2` (folds that observation into the
  # PRIOR admitted planning IR, not a blank one) -> real re-synthesis against
  # the resource/domain's real canonical capability index. The resulting
  # `next` package is fenced by `ExecutionPackage.new/6` exactly like a fresh
  # compile's package -- `standing: :candidate, authority: :none` always,
  # structurally, never overridable via any opt this function passes -- so a
  # replanned candidate can no more auto-DO than a first-compile candidate
  # can. `next` is stored under its own fingerprint the same way a fresh
  # compile's package is, so a caller may chain a further real closing
  # dispatch -> receipt -> replan indefinitely.
  #
  # Held to the identical no-raise contract as `dispatch_semantic_compile/2`
  # above, for the identical reason (a misconfigured/failing LLM role must
  # become a typed reply, never crash the shared `AshA2A.Protocol.Agent` process).
  defp replan(resource_or_domain, package, receipt, principal) do
    try do
      case AshA2A.Semantic.Compiler.replan(resource_or_domain, package, receipt) do
        {:ok, next, _feedback} ->
          next = bind_package_principal(next, principal)
          :ok = AshA2A.Semantic.PackageStore.put(next)
          AshA2A.Semantic.ExecutionPackage.to_reply(next)

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      error ->
        {:error,
         AshA2A.Transport.SafeError.internal(:semantic_replan_failed, error, __STACKTRACE__)}
    end
  end

  defp dispatch_skill(resource_or_domain, message, history, auth_identity, opts) do
    case resolve_skill_name(resource_or_domain, message) do
      {:ok, skill_name} ->
        consequence = consequence(resource_or_domain, skill_name)

        emit_route(resource_or_domain, %{
          skill_name: skill_name,
          consequence: consequence,
          route: route_for(consequence)
        })

        forwarded_opts =
          Keyword.take(opts, [:kill_switch_class, :kill_switch, :estimated_tokens])

        case consequence do
          :observe ->
            with :ok <- authenticated(auth_identity, skill_name, opts),
                 :ok <- observe_declaration_admitted(resource_or_domain, skill_name, opts),
                 :ok <- check_kill_switch(opts) do
              AshA2A.Dispatcher.dispatch_observe(
                skill_name,
                message,
                resource_or_domain,
                history,
                auth_identity,
                forwarded_opts
              )
            end

          consequence when consequence in [:change, :external_do] ->
            command = build_command(resource_or_domain, skill_name, message, auth_identity)

            case AshA2A.CommandBus.run(
                   command,
                   message,
                   resource_or_domain,
                   [history: history, auth_identity: auth_identity] ++ forwarded_opts
                 ) do
              {:ok, %AshA2A.Receipt{reply: reply}} -> reply
              {:error, reason} -> {:error, reason}
            end

          :unknown ->
            {:error, %{code: :consequence_unclassified, capability_id: to_string(skill_name)}}

          {:error, {:skill_lookup, _reason}} = lookup_error ->
            with :ok <- authenticated(auth_identity, skill_name, opts) do
              lookup_error
            end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_kill_switch(opts) do
    gate_opts = Keyword.take(opts, [:kill_switch_class, :kill_switch])

    case AshA2A.CommandBus.admit_gates(nil, gate_opts) do
      :ok -> :ok
      {:error, _} = err -> err
    end
  end

  defp finops_gate(%AshA2A.Protocol.Message{metadata: metadata}, opts) do
    case Application.get_env(:ash_a2a, :finops) do
      v when v in [nil, false] ->
        {:ok, nil}

      conf ->
        store = finops_store(conf)
        estimate = Keyword.get(opts, :estimated_tokens, 0)

        case AshA2A.FinOps.BudgetEnforcer.authorize(store, metadata, estimated_tokens: estimate) do
          {:ok, chargeback_tag} -> {:ok, {store, chargeback_tag}}
          {:error, _refusal} = refusal -> refusal
        end
    end
  end

  defp settle_finops(nil, _reply), do: :ok

  defp settle_finops({store, tag}, reply) do
    actual_tokens =
      case extract_actual_tokens(reply) do
        n when is_integer(n) and n >= 0 -> n
        nil -> fallback_tokens(tag)
      end

    case AshA2A.FinOps.BudgetEnforcer.settle(store, tag, actual_tokens) do
      :ok -> :ok
      {:ok, _reservation} -> :ok
      {:error, _refusal} = refusal -> refusal
    end
  end

  defp fallback_tokens(%{requested: requested}) when is_integer(requested) and requested >= 0,
    do: requested

  defp fallback_tokens(_tag), do: 0

  defp extract_actual_tokens({:reply, parts}) when is_list(parts) do
    Enum.find_value(parts, &part_actual_tokens/1)
  end

  defp extract_actual_tokens(_reply), do: nil

  defp part_actual_tokens(%AshA2A.Protocol.Part.Data{data: data, metadata: meta}) do
    map_actual_tokens(data) || map_actual_tokens(meta)
  end

  defp part_actual_tokens(%{metadata: meta}), do: map_actual_tokens(meta)
  defp part_actual_tokens(_part), do: nil

  defp map_actual_tokens(map) when is_map(map) do
    case AshA2A.MetadataKey.fetch(map, :actual_tokens) do
      {:ok, n} when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  defp map_actual_tokens(_other), do: nil

  defp finops_store(conf) when is_list(conf),
    do: Keyword.get(conf, :budget_store, AshA2A.FinOps.BudgetStore)

  defp finops_store(conf) when is_map(conf),
    do: Map.get(conf, :budget_store, AshA2A.FinOps.BudgetStore)

  defp finops_store(_conf), do: AshA2A.FinOps.BudgetStore

  # `[:ash_a2a, :agent, :dispatch]`: the A2A task handler's routing decision,
  # emitted at the handler boundary itself (RFC-SA2A-002 §12 attempt evidence
  # for the CHI-BRCE A2A-handler and generated-artifact falsifiers).
  defp emit_route(resource_or_domain, meta) do
    :telemetry.execute(
      [:ash_a2a, :agent, :dispatch],
      %{system_time: System.system_time()},
      Map.put(meta, :resource_or_domain, resource_or_domain)
    )
  end

  defp route_for(:observe), do: :dispatcher
  defp route_for(consequence) when consequence in [:change, :external_do], do: :command_bus
  defp route_for(_consequence), do: :refused

  # RFC-SA2A-004 S21: a generic `:action` declared `consequence: :observe` is
  # an author assertion Ash cannot verify (its body may have side effects), so
  # it is not silently dispatched as side-effect-free: it must be named in
  # `:observe_generic_actions` (or `:public_skills`) on the agent.
  defp observe_declaration_admitted(resource_or_domain, skill_name, opts) do
    with {:ok, %AshA2A.Skill{resource: resource, action: action}} when not is_nil(resource) <-
           AshA2A.Info.skill(resource_or_domain, skill_name),
         %{type: :action} <- Ash.Resource.Info.action(resource, action),
         false <- explicit_observe_action?(skill_name, opts) do
      {:error, %{code: :consequence_unclassified}}
    else
      {:ok, %AshA2A.Skill{}} -> :ok
      {:error, _reason} -> :ok
      nil -> :ok
      %{type: type} when type != :action -> :ok
      true -> :ok
    end
  end

  # The gate is the strict profile (RFC-SA2A-004 S9/S21). Until the fixture
  # and adapter contracts declare their generic :observe actions it is opt-in
  # (`config :ash_a2a, :strict_observe_generic_actions, true` or the per-agent
  # `strict_observe_generic_actions: true` opt); the default keeps the
  # documented legacy behavior and RFC-SA2A-004 delta records the gap.
  defp explicit_observe_action?(skill_name, opts) do
    strict? =
      Keyword.get(
        opts,
        :strict_observe_generic_actions,
        Application.get_env(:ash_a2a, :strict_observe_generic_actions, false)
      )

    not strict? or public_skill?(skill_name, opts) or
      opts
      |> Keyword.get(:observe_generic_actions, [])
      |> Enum.any?(&(to_string(&1) == to_string(skill_name)))
  end

  @spec consequence(module(), AshA2A.Dispatcher.skill_name()) ::
          AshA2A.Skill.consequence() | {:error, {:skill_lookup, term()}}
  defp consequence(resource_or_domain, skill_name) do
    case AshA2A.Info.skill(resource_or_domain, skill_name) do
      {:ok, %AshA2A.Skill{consequence: consequence}} when not is_nil(consequence) -> consequence
      # SEC-05: a resolved skill with no consequence is unclassified and
      # refused closed, never treated as a read.
      {:ok, %AshA2A.Skill{}} -> :unknown
      # Lookup failure: refused directly without routing through `:observe` /
      # `Dispatcher.dispatch_observe/6`.
      {:error, reason} -> {:error, {:skill_lookup, reason}}
    end
  end

  # Builds the real `AshA2A.Command` `CommandBus.run/4` admits. `principal`
  # is derived once and reused for both `principal_id` and the synthesized
  # `Authority`'s `subject`, since `Authority.admits?/2` requires
  # `authority.subject == command.principal_id` to match exactly --
  # `AshA2A.Identity.principal/1` normalizes any given value the same way on
  # every call, so two separate calls with the same `auth_identity` value
  # produce equal identities. An unauthenticated caller (`auth_identity` is
  # `nil`) still gets a `:principal` identity for the command (`"anonymous"`,
  # matching the literal value real `CommandBus` tests already use for an
  # unauthenticated `:read` command) but no `Authority` --
  # `Authority.Grant.authorize/3` returns `nil` for `nil`, which fails
  # `:change` admission closed as intended.
  #
  # AUTHORITY, NOT MERELY AUTHENTICATION (RFC-SA2A-001 S29). `capability_id`
  # below is CALLER-SUPPLIED IN ORIGIN -- it starts as the inbound message's
  # own `skill` metadata -- but `resolve_capability_id/2` (SA2A-AUTH-017,
  # RFC-SA2A-002 S66) resolves it against `resource_or_domain` through
  # `AshA2A.Info.skill/2` into the canonical, resource-qualified capability
  # id before it reaches here, so it is never handed to authority as a bare,
  # cross-resource-ambiguous selector. It is therefore routed through
  # `AshA2A.Authority.Grant.authorize/3`, which consults the configured
  # `AshA2A.Authority.Broker` for a real standing grant of THIS capability to
  # THIS principal, and NOT through `Authority.from_verified_identity/2`
  # directly. That function is a pure constructor: handed a caller-supplied
  # capability id it mints authority for exactly that capability, so
  # `CommandBus.admit/2`'s `Authority.admits?/2` check passed by
  # construction and every authenticated caller held authority for every
  # consequential skill on the agent card. `Grant.authorize/3` returns `nil`
  # when no grant stands, and `CommandBus.admit/2`'s existing
  # `:authority_required` refusal then fails the dispatch closed before any
  # actuation. `:observe` skills are unaffected (`admit/2` returns `:ok` for
  # them regardless of authority), and replay is unaffected: `authorize/3`
  # still builds the authority through `from_verified_identity/2`, whose
  # token id is the deterministic `Authority.grant_token_id/2` that
  # `Command.fingerprint/1` depends on.
  #
  # `command_id` is the real, canonical, protocol-native `AshA2A.Protocol.Message.
  # message_id` (`~/xaas/deps/a2a/lib/a2a/message.ex:10-22,41,57` --
  # `AshA2A.Protocol.ID.generate("msg")` when the caller supplies none, but a caller
  # retrying the same logical request after a dropped response is expected
  # to resend the SAME `message_id`, the same way any idempotency-key
  # convention works) rather than a fresh UUID generated here on every call.
  # This is what actually lets `CommandBus`'s existing replay/conflict
  # detection (`ReceiptStore.claim/2`, keyed on `command_id`, comparing
  # `command.fingerprint` against what a prior claim under that same id
  # recorded) engage for a real client retry arriving through the default
  # agent path: same `message_id` + same semantic command content (same
  # `capability_id`/`agent_id`/`principal_id`/`input`/authority token, all
  # of which `Command.fingerprint/1` hashes) replays the original receipt
  # instead of re-executing; same `message_id` with different semantic
  # content is a real `:command_conflict` refusal, never a silent
  # double-execution or a silently accepted divergent retry.
  #
  # GAP B real linkage: a caller may mark this dispatch as the real,
  # consequence-bearing "closing" command for a prior `AshA2A.Semantic.
  # ExecutionPackage` by ALSO setting `:continuation_fingerprint`/
  # `"continuation_fingerprint"` metadata (same `AshA2A.MetadataKey`
  # atom-then-string convention as `:skill`/`:semantic_request`) on this
  # ordinary skill-dispatch message, to that package's own
  # `"execution_package_fingerprint"`. When present, THAT fingerprint --
  # not `message.message_id` -- becomes this command's `command_id`, and is
  # also recorded in `Command.metadata["execution_package_fingerprint"]` for
  # auditability. This is the whole real correlation mechanism `AshA2A.Agent.
  # dispatch_semantic_replan/2` depends on: `AshA2A.ReceiptStore` only
  # supports lookup by `command_id` (`receipt_store.ex`), so choosing the
  # command_id to equal the fingerprint lets the EXISTING command_id-keyed
  # `store.fetch/2` resolve "the receipt for this execution package" with no
  # second, parallel index. `Command.fingerprint/1` (the real replay/conflict
  # digest) is computed from `agent_id`/`principal_id`/`task_id`/
  # `capability_id`/`input`/`authority_token` only -- never from
  # `command_id` -- so this override changes nothing about what counts as
  # "the same real command" for replay/conflict purposes; it only changes
  # WHERE that command's eventual receipt is filed. A real consequence falls
  # out of this for free, correctly: two genuinely different real closing
  # commands sent under the same `continuation_fingerprint` collide on this
  # same `command_id` and hit `CommandBus`'s existing same-id/different-
  # fingerprint `:command_conflict` refusal above -- only one real closing
  # dispatch may claim a given execution package this way, exactly the
  # single-writer semantics the correlation depends on.
  @spec build_command(
          module(),
          AshA2A.Dispatcher.skill_name(),
          AshA2A.Protocol.Message.t(),
          term()
        ) ::
          AshA2A.Command.t()
  defp build_command(resource_or_domain, skill_name, message, auth_identity) do
    # Both the command's own `capability_id` (its DO/receipt/OCEL/fingerprint
    # identity) and the id `Grant.authorize/3` looks the grant up under are
    # the SAME canonical, resource-qualified id (SA2A-AUTH-017 below) -- so
    # `AshA2A.CommandBus.admit/2`'s existing `Authority.admits?/2` comparison
    # (`authority.capability_id == command.capability_id`) needs no change of
    # its own: both sides of that comparison are canonical by construction.
    capability_id = resolve_capability_id(resource_or_domain, skill_name)
    principal = AshA2A.Identity.principal(auth_identity || "anonymous")
    {:ok, input} = AshA2A.Dispatcher.fetch_input(message)

    AshA2A.Command.new(capability_id,
      command_id: command_id(message),
      agent_id: to_string(resource_or_domain),
      principal_id: principal,
      authority: AshA2A.Authority.Grant.authorize(auth_identity, capability_id),
      input: input,
      metadata: command_metadata(message)
    )
  end

  # SA2A-AUTH-017 (RFC-SA2A-002 S66, capability substitution). `skill_name`
  # is the CALLER-SUPPLIED selector off the inbound message ("actuate") --
  # ambiguous across resources, since more than one resource/agent may
  # expose a same-named skill (`AshA2A.Chicago.Fixtures.Authority.Probe` and
  # `.Vault` both declare `:actuate`). Resolving it here, against the REAL
  # `resource_or_domain` this command is about to dispatch to, through
  # `AshA2A.Info.skill/2` (the same canonical-id source
  # `AshA2A.CapabilityIndex.Compiler.capability_id/2` derives from
  # `Ash.Resource.Info.public_actions/1`) turns it into the one globally
  # unique id for the capability ACTUALLY being exercised
  # (`"#{inspect(resource)}.#{action}"`) before it ever reaches
  # `AshA2A.Authority.Grant.authorize/3` or `AshA2A.Command.new/2`.
  #
  # This is what closes the substitution: `authorize/3` mints (and the
  # broker looks up) authority for the resolved canonical id, and
  # `AshA2A.Command.new/2` stamps the SAME canonical id as `capability_id`
  # -- so `AshA2A.Authority.admits?/2`'s existing `authority.capability_id
  # == command.capability_id` comparison at the `AshA2A.CommandBus.admit/2`
  # boundary now discriminates by resource, not merely by selector name. A
  # standing grant issued for `Probe.actuate` no longer satisfies a dispatch
  # whose real target is `Vault.actuate`, even though both were requested
  # under the identical wire selector "actuate".
  #
  # `AshA2A.Info.skill/2` accepts EITHER form as `selector` (`skill.id ==
  # selector || skill.name == selector`), so this is transparent to every
  # existing caller that already dispatches by canonical id (`AshA2A.Chicago.
  # Courts.AuthorityNonImplication`'s `@probe_actuate`, SA2A-AUTH-010's
  # agent-card-declared id) -- only the caller-supplied bare selector case
  # changes, and only by becoming precise. An unresolvable selector falls
  # back to its own string unchanged: `consequence/2` (called earlier in
  # `dispatch_skill/5`, from the identical `AshA2A.Info.skill/2` lookup)
  # already refuses a truly unknown skill before reaching here, so this
  # branch is a defensive mirror of that lookup, never the live path for a
  # genuinely unknown capability reaching a `:change`/`:external_do` dispatch.
  @spec resolve_capability_id(module(), AshA2A.Dispatcher.skill_name()) :: String.t()
  defp resolve_capability_id(resource_or_domain, skill_name) do
    case AshA2A.Info.skill(resource_or_domain, skill_name) do
      {:ok, %{id: id}} -> id
      {:error, :skill_not_found} -> to_string(skill_name)
    end
  end

  defp command_id(%AshA2A.Protocol.Message{metadata: metadata} = message) do
    case continuation_fingerprint(metadata) do
      nil -> message.message_id
      fingerprint -> fingerprint
    end
  end

  defp command_metadata(%AshA2A.Protocol.Message{metadata: metadata}) do
    case continuation_fingerprint(metadata) do
      nil -> %{}
      fingerprint -> %{"execution_package_fingerprint" => fingerprint}
    end
  end

  defp continuation_fingerprint(metadata) do
    # `metadata` comes from `%AshA2A.Protocol.Message{metadata: metadata}` and
    # is typed `map()` (never nil), so the old `|| %{}` fallback was dead.
    case AshA2A.MetadataKey.get(metadata, :continuation_fingerprint) do
      fingerprint when is_binary(fingerprint) and fingerprint != "" -> fingerprint
      _other -> nil
    end
  end

  # Extracts the transport-verified caller identity from
  # `AshA2A.Protocol.Agent.context().metadata["a2a.auth"]` -- the key `AshA2A.Protocol.Plug` populates
  # exclusively from `AshA2A.Protocol.Plug.Auth`'s real credential-verification result
  # (`~/xaas/deps/a2a/lib/a2a/plug.ex:159`,
  # `Map.put(metadata, "a2a.auth", auth)`, reached only after
  # `evaluate_alternatives/2` -> `opts.verify.(scheme, credential, conn)`
  # actually succeeds, `~/xaas/deps/a2a/lib/a2a/plug/auth.ex:175-176,226-242`)
  # -- and threads only its `:identity` field (the verified identity map a
  # resource author's own `verify` callback returned) into
  # `AshA2A.Dispatcher.dispatch/6` as `auth_identity`. This is the ONLY path
  # `actor`/`tenant` ever reach `AshA2A.ContextResolver.from_a2a_message/4`
  # from -- `message.metadata` (the inbound `AshA2A.Protocol.Message`'s own,
  # unauthenticated, remote-caller-controlled field) is never consulted for
  # either, per the PRD §3.5 trust boundary documented on
  # `AshA2A.ContextResolver`.
  #
  # `context.metadata` is absent/`nil` for a direct unit-test call to
  # `handle_message/2` (bypassing `AshA2A.Protocol.Plug` entirely) or for a deployment
  # that hasn't wired `AshA2A.Protocol.Plug.Auth` at all -- both fall through to `nil`,
  # so dispatch fails closed (unauthenticated: no actor, no tenant) instead
  # of fabricating an identity out of unverified input.
  #
  # ATOM KEY ONLY: the `%{scheme: _, identity: _}` shape
  # `AshA2A.Protocol.Plug.Auth.build_identity/2` produces is the one accepted. `AshA2A.Protocol.Plug`
  # merges the caller's own JSON-RPC `params.metadata` OVER the plug metadata
  # (later wins), so a remote caller can overwrite `"a2a.auth"` with any JSON
  # map, e.g. `{"identity": "<any principal>"}` -- JSON decoding can only ever
  # yield that string-keyed shape, so the atom-keyed shape is the one a remote
  # caller cannot forge. Accepting a string-keyed `%{"identity" => _}` let a
  # caller with a valid bearer token rebind it to another principal (an
  # authenticated, ungranted caller impersonating a granted principal and
  # actuating), or a caller with no credential at all name any principal, and
  # act with that principal's grants. One fix, two courts: RFC-SA2A-002
  # SA2A-TRANSPORT-004 (reproduced over a real Bandit listener) and §66
  # SA2A-AUTH-014/-015 (real `AshA2A.Protocol.Plug.Auth` + `AshA2A.Protocol.Plug` pipeline). An
  # overwritten `"a2a.auth"` now yields no identity: unauthenticated, fail
  # closed.
  @spec verified_auth_identity(AshA2A.Protocol.Agent.context() | map()) :: term()
  defp verified_auth_identity(%{metadata: metadata}) when is_map(metadata) do
    case Map.get(metadata, "a2a.auth") do
      # In-process calls pass atom-keyed maps; the wire JSON-RPC round trip
      # stringifies keys, so the wire shape must resolve to
      # the SAME verified identity or every wire caller lands :unauthenticated.
      %{identity: identity} -> identity
      %{"identity" => identity} -> identity
      _other -> nil
    end
  end

  defp verified_auth_identity(_context), do: nil

  # `AshA2A.Protocol.Agent.context().history` (`~/xaas/deps/a2a/lib/a2a/agent.ex:130-135`)
  # is the accumulated multi-turn transcript the runtime builds when a caller
  # continues a paused (`:input_required`) task by passing `task_id:` on the
  # next call (`continue_task/4` -> `run_task/4`,
  # `~/xaas/deps/a2a/lib/a2a/agent/runtime.ex:34-44,62-79`). Before this
  # function existed, `handle_message/2` bound this second argument to
  # `_context` and never read it (ash_a2a task #8), so a resource action had
  # no way to see prior turns on a continued task -- the second dispatch of a
  # multi-turn conversation looked identical to a fresh one. Threaded here
  # into `AshA2A.Dispatcher.dispatch/6` -> `AshA2A.ContextResolver.
  # from_a2a_message/4` -> `AshA2A.ExecutionContext.history` -> the Ash
  # `context:` opt (`AshA2A.Dispatcher.build_opts/2`), so a resource action
  # can read it via `context[:a2a_history]`. `context` may be a plain map
  # lacking `:history` (a direct unit-test call, or a first turn with no
  # prior history) -- both fall back to `[]`.
  defp task_history(%{history: history}) when is_list(history), do: history
  defp task_history(_context), do: []

  # `handle_cancel/1` (`AshA2A.Protocol.Agent.context()`,
  # `~/xaas/deps/a2a/lib/a2a/agent.ex:148-153`) is called by the real state
  # machine's `handle_call({:cancel, task_id}, ...)`
  # (`~/xaas/deps/a2a/lib/a2a/agent.ex:305-343`) only after it has already
  # confirmed the task is *not* terminal (`:completed`/`:canceled`/`:failed`
  # short-circuit to `{:error, :not_cancelable}` before this ever runs,
  # agent.ex:308-309) -- so the real-world windows this fires in are a task
  # parked in `:input_required` awaiting a follow-up message (ash_a2a task
  # #13) and, via `AshA2A.Transport.Runtime.cancel_in_flight/3`, a task whose
  # async worker is interrupted mid-handler. Unlike `handle_message/2`, the `context()` passed here
  # (`%{task_id, context_id, history, metadata}`) is not wrapped in an
  # `AshA2A.Protocol.Message` -- a synthetic, never-dispatched `AshA2A.Protocol.Message` is built
  # here purely to reuse `AshA2A.ContextResolver.from_a2a_message/4`'s
  # `:context` extraction (atom-or-string `metadata[:context]`) rather than
  # re-implementing it a second time. `actor`/`tenant` are NOT read from
  # this synthetic message's metadata either (same PRD §3.5 trust boundary
  # as `__dispatch__/3`) -- they come from the same
  # `metadata["a2a.auth"][:identity]` extraction via `verified_auth_identity/1`,
  # so a cancel telemetry event reports the real verified caller, never a
  # value an unauthenticated remote caller could spoof through cancel-request
  # metadata.
  #
  # This function provides two real, observable things on cancel:
  #
  #   1. A `:telemetry.execute/3` event (`:telemetry` is a real transitive
  #      dep already used the identical way by `AshA2A.Protocol.Agent` itself for
  #      `[:a2a, :agent, :cancel]`, `~/xaas/deps/a2a/lib/a2a/agent.ex:290-294`)
  #      carrying the resolved `AshA2A.ExecutionContext` (actor/tenant/domain)
  #      plus `task_id`/`context_id` -- a real, attachable hook a resource
  #      author can subscribe to (`:telemetry.attach/4`) to run Ash-side
  #      cleanup on cancellation, instead of the prior silent, unobservable
  #      inherited `:ok` no-op.
  #   2. Since the `on_cancel` skill option (`AshA2A.Dsl`, `AshA2A.OnCancel`)
  #      was added, a real, first-class DSL-level compensation call: if the
  #      real caller message's `:skill` metadata (see `run_on_cancel_hook/5`
  #      below for exactly where that message comes from) resolves to a
  #      compiled skill (`AshA2A.Info.skill/2`, the same lookup
  #      `fetch_skill/2` in `AshA2A.Dispatcher` performs for the
  #      message-dispatch path) that declares `on_cancel:`, it is invoked
  #      with the same resolved `exec_context` plus `task_id`/`context_id`
  #      -- real Ash-side compensation, not just an attachable
  #      side-channel. A missing/ambiguous skill resolution, or a skill
  #      with no `on_cancel:` declared, silently falls back to
  #      telemetry-only, exactly the prior behavior -- this is purely
  #      additive.
  @doc false
  @spec __cancel__(module(), AshA2A.Protocol.Agent.context()) :: :ok
  def __cancel__(resource_or_domain, %{metadata: metadata} = context) do
    metadata = metadata || %{}

    exec_context =
      AshA2A.ContextResolver.from_a2a_message(
        %AshA2A.Protocol.Message{
          role: :user,
          parts: [],
          metadata: metadata,
          # `AshA2A.Protocol.Message.t()` declares `message_id: String.t()`;
          # leaving it nil here made dialyzer prove this whole call path
          # (`__cancel__` -> `from_a2a_message/4`) to have no local return.
          message_id: AshA2A.Protocol.ID.generate("msg")
        },
        resource_or_domain,
        [],
        verified_auth_identity(context)
      )

    task_id = Map.get(context, :task_id)
    context_id = Map.get(context, :context_id)

    :telemetry.execute(
      [:ash_a2a, :agent, :cancel],
      %{},
      %{
        resource_or_domain: resource_or_domain,
        task_id: task_id,
        context_id: context_id,
        actor: exec_context.actor,
        tenant: exec_context.tenant,
        context: exec_context.context,
        domain: exec_context.domain
      }
    )

    run_on_cancel_hook(resource_or_domain, context, exec_context, task_id, context_id)

    :ok
  end

  # Resolves the canceled task's skill and, only if that skill declares
  # `on_cancel:`, invokes it. Any exception/exit the hook raises, or a
  # non-`:ok` return, is caught here and reported via
  # `[:ash_a2a, :agent, :cancel_hook_error]` telemetry rather than
  # propagated -- `handle_cancel/1`'s `:ok` contract with `AshA2A.Protocol.Agent`'s own
  # state machine must never break because a resource author's hook
  # misbehaves (see `AshA2A.OnCancel`'s @moduledoc, "Failure handling").
  #
  # Skill resolution here reads `:skill` metadata from the real inbound
  # caller message via `context.history` -- NOT `context.metadata`, unlike
  # the `exec_context` telemetry above. `AshA2A.Protocol.Agent.Runtime.run_task/4` sets
  # a cancel/message context's `metadata` field to the real *task's own*
  # runtime metadata (`task.metadata`, e.g. `%{stream: fun}` for an
  # in-flight streaming task -- `~/xaas/deps/a2a/lib/a2a/agent/
  # runtime.ex:63-71`), which is a distinct map from the caller-supplied
  # `AshA2A.Protocol.Message.metadata` that actually carries `:skill`/`"skill"`
  # (confirmed: `process_message/5`, runtime.ex:22-26, only ever populates
  # `task.metadata` from a separate `opts[:metadata]` GenServer-call
  # option, which `AshA2A.Agent`'s own `handle_message/2`/`handle_cancel/1`
  # overrides never pass -- so `task.metadata` starts, and for every
  # real caller in this library, stays `%{}` aside from the `:stream` key).
  # `context.history` (`task.history`, runtime.ex:23-24,40-41), by
  # contrast, always includes the real caller-constructed `AshA2A.Protocol.Message`
  # (`role: :user`) that started or continued the task -- the same message
  # a live `handle_message/2` dispatch would have resolved `:skill` from --
  # so the *last* such message in history (a continued multi-turn task can
  # switch skills on a later turn; the first message is not necessarily the
  # current one) is the correct, real source for cancel-time skill
  # resolution.
  defp run_on_cancel_hook(resource_or_domain, context, exec_context, task_id, context_id) do
    with {:ok, skill_name} <-
           resolve_skill_name(resource_or_domain, last_user_message(context)),
         {:ok, %{on_cancel: on_cancel}} when not is_nil(on_cancel) <-
           AshA2A.Info.skill(resource_or_domain, skill_name) do
      invoke_on_cancel_hook(on_cancel, resource_or_domain, exec_context, task_id, context_id)
    else
      {:ok, %{}} -> :ok
      {:error, _reason} -> :ok
    end
  end

  @empty_user_message %AshA2A.Protocol.Message{role: :user, parts: [], metadata: %{}}

  defp last_user_message(%{history: history}) when is_list(history) do
    history
    |> Enum.reverse()
    |> Enum.find(&match?(%AshA2A.Protocol.Message{role: :user}, &1))
    |> case do
      nil -> @empty_user_message
      message -> message
    end
  end

  defp last_user_message(_context), do: @empty_user_message

  defp invoke_on_cancel_hook(on_cancel, resource_or_domain, exec_context, task_id, context_id) do
    {module, function, extra_args} =
      case on_cancel do
        {module, function, extra_args} when is_atom(module) and is_atom(function) ->
          {module, function, extra_args}

        module when is_atom(module) ->
          {module, :on_cancel, []}
      end

    apply(module, function, [exec_context, task_id, context_id | extra_args])
  rescue
    error ->
      emit_cancel_hook_error(resource_or_domain, exec_context, task_id, context_id, %{
        kind: :error,
        reason: Exception.message(error)
      })
  catch
    kind, reason ->
      emit_cancel_hook_error(resource_or_domain, exec_context, task_id, context_id, %{
        kind: kind,
        reason: inspect(reason)
      })
  else
    :ok ->
      :ok

    other ->
      emit_cancel_hook_error(resource_or_domain, exec_context, task_id, context_id, %{
        kind: :bad_return,
        reason: inspect(other)
      })
  end

  defp emit_cancel_hook_error(resource_or_domain, exec_context, task_id, context_id, error) do
    :telemetry.execute(
      [:ash_a2a, :agent, :cancel_hook_error],
      %{},
      %{
        resource_or_domain: resource_or_domain,
        task_id: task_id,
        context_id: context_id,
        actor: exec_context.actor,
        tenant: exec_context.tenant,
        domain: exec_context.domain,
        error: error
      }
    )

    :ok
  end

  defp resolve_skill_name(resource_or_domain, %AshA2A.Protocol.Message{metadata: metadata}) do
    metadata = if is_map(metadata), do: metadata, else: %{}

    case AshA2A.MetadataKey.get(metadata, :skill) do
      nil -> default_skill_name(resource_or_domain)
      name -> {:ok, name}
    end
  end

  defp default_skill_name(resource_or_domain) do
    case AshA2A.Info.capability_index(resource_or_domain) do
      [%AshA2A.Skill{name: name}] -> {:ok, name}
      [] -> {:error, {:no_skill, resource_or_domain}}
      _many -> {:error, {:ambiguous_skill, resource_or_domain}}
    end
  end
end
