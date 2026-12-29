defmodule AshA2A.Protocol.Agent do
  @moduledoc """
  Behaviour for defining A2A agents.

  Agents are the primary abstraction in the A2A library. Each agent declares
  its identity and capabilities via `agent_card/0` and implements message
  handling via `handle_message/2`.

  ## Usage

      defmodule MyApp.GreeterAgent do
        use AshA2A.Protocol.Agent,
          name: "greeter",
          description: "Greets users",
          skills: [
            %{id: "greet", name: "Greet", description: "Says hello", tags: []}
          ]

        @impl AshA2A.Protocol.Agent
        def handle_message(message, _context) do
          text = AshA2A.Protocol.Message.text(message)
          {:reply, [AshA2A.Protocol.Part.Text.new("Hello, \#{text}!")]}
        end
      end

  The `use` macro accepts shorthand options for `agent_card/0`:

  - `:name` — agent name (required unless `agent_card/0` is defined manually)
  - `:description` — agent description (default: `""`)
  - `:version` — agent version (default: `"0.1.0"`)
  - `:skills` — list of skill maps (default: `[]`)
  - `:opts` — additional keyword options (default: `[]`)

  ## Architecture

  `use AshA2A.Protocol.Agent` generates a full GenServer. The agent author only implements
  the behaviour callbacks — the runtime manages task lifecycle, state
  transitions, history accumulation, and persistence.

  Internally, three modules collaborate:

  - **`AshA2A.Protocol.Agent`** (this module) — the behaviour definition and the `use`
    macro that generates GenServer client API and callbacks.
  - **Agent.Runtime** (internal) — pure functions for message processing.
    Creates tasks, calls `handle_message/2`, maps reply tuples to state
    transitions. Also handles task continuation (multi-turn) and stream
    wrapping.
  - **Agent.State** (internal) — the internal GenServer state struct. Holds
    the task map, context index, and optional task store reference. Provides
    helpers for task storage, retrieval, and state transitions.

  ## Task Lifecycle

  The runtime manages a task state machine so agent implementations don't
  have to. Each message creates (or continues) a task — except
  `{:message, parts}`, which answers without one — that progresses through:

      :submitted → :working → :completed
                            → :failed
                            → :input_required → (new message) → :working → ...
                            → :canceled

  The reply from `handle_message/2` determines the transition:

  - `{:reply, parts}` — creates an artifact, transitions to `:completed`
  - `{:message, parts}` — answers with a bare `AshA2A.Protocol.Message` and **no task**
    (see below)
  - `{:input_required, parts}` — transitions to `:input_required`, caller
    can continue the same task by passing `task_id:` to the next call
  - `{:stream, enumerable}` — stays `:working`, transitions to `:completed`
    when the caller fully consumes the stream
  - `{:error, reason}` — transitions to `:failed`

  ## Bare Message Replies

  `{:message, parts}` is the other half of the A2A spec's
  `SendMessageResponse` oneof: the agent answers out-of-band and no task is
  created. The task the runtime built for the turn is discarded — nothing is
  persisted, `tasks/get` will not find it, and `AshA2A.Protocol.call/3` returns
  `{:ok, %AshA2A.Protocol.Message{}}` instead of a task. On the wire the JSON-RPC result
  is `{"message": …}` rather than `{"task": …}`.

  The message inherits the request's `context_id` and carries no `task_id`,
  since there is no task for it to reference.

  Prefer it over `{:reply, parts}` for answers with nothing to track — a
  lookup, an acknowledgement, a rejected request. Anything a caller might
  later poll, cancel, or continue needs a task.

  Returning it while continuing an existing task is rejected with
  `{:error, :message_on_task}` (`-32006` on the wire): the caller is holding a
  task id, so a bare Message would strand that task and drop the turn from its
  history.

  ## Reply Parts and Status

  The parts returned from `handle_message/2` serve double duty: they are
  appended to the task's `history` (as an agent message) **and**, for
  `{:input_required, parts}`, set as the task's `status.message`.

  These two fields have different audiences:

  - **`history`** — the full conversation transcript, used by agent logic
    for context on subsequent turns.
  - **`status.message`** — a short prompt surfaced to the client UI,
    explaining why the task is paused and what input is needed.

  Because both are populated from the same parts, keep
  `{:input_required, parts}` **concise and actionable**:

      # Good — short prompt that works as both history entry and status
      {:input_required, [Part.Text.new("What size pizza?")]}

      # Avoid — long explanation duplicated into status.message
      {:input_required, [Part.Text.new("Here's our full menu... What size?")]}

  For `{:reply, parts}` and `{:stream, enumerable}`, the parts only go
  into `history` and `artifacts` — `status.message` is left empty.
  `{:message, parts}` populates neither, since it produces no task.

  ## Multi-Turn Conversations

  When an agent returns `{:input_required, parts}`, the task pauses. The
  caller continues it by passing `task_id:` with the next message:

      {:ok, task} = AshA2A.Protocol.call(agent, "order pizza")
      # task.status.state == :input_required
      {:ok, task} = AshA2A.Protocol.call(agent, "large", task_id: task.id)
      # task.status.state may be :completed or :input_required again

  The runtime appends each message to the task's history, so the agent
  receives the full conversation in `context.history`.

  ## Streaming

  When an agent returns `{:stream, enumerable}`, the runtime wraps the
  stream so that consuming it automatically finalizes the task:

      {:ok, task, stream} = AshA2A.Protocol.stream(agent, "count to 5")
      Enum.each(stream, &IO.inspect/1)
      # task is now :completed with an artifact containing all streamed parts

  ## Persistence

  By default, tasks live in the GenServer's process state (in-memory map).
  For external persistence, pass a task store at startup:

      MyAgent.start_link(task_store: {AshA2A.Protocol.TaskStore.ETS, :my_table})

  The runtime writes every task update to both the internal map and the
  external store. See `AshA2A.Protocol.TaskStore` for the behaviour interface.

  ## Shutdown and `terminate/2`

  The agent does not trap exits, so a supervisor `:shutdown` kills it without
  running `terminate/2`. Detached stream drainers do not depend on it: each
  drainer monitors the agent and exits when it goes down. The injected
  `terminate/2` (which calls `AshA2A.Protocol.Agent.__terminate__/2`) is
  best-effort cleanup only, and it is overridable: a host that overrides
  `terminate/2` should call `AshA2A.Protocol.Agent.__terminate__/2` itself, or
  accept that drainer cancellation falls back to the monitor.

  ## Remote subscribers

  A subscriber on another node has no readable mailbox length, so the
  `:subscriber_max_queue` bound does not apply to it. Instead the number of
  remote subscribers per task is capped by `config :ash_a2a,
  :max_remote_subscribers` (default 64); further remote `{:subscribe, ...}`
  calls get `{:error, :too_many_subscribers}`. Remote mailboxes are not
  bounded by queue length.

  ## Starting an Agent

      {:ok, pid} = MyAgent.start_link()
      {:ok, task} = AshA2A.Protocol.call(MyAgent, "hello")

  Or with options:

      MyAgent.start_link(name: :my_agent, task_store: {AshA2A.Protocol.TaskStore.ETS, :tasks})
  """

  @type card :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:version) => String.t(),
          required(:skills) => [skill()],
          required(:opts) => keyword(),
          optional(:capabilities) => map(),
          optional(:default_input_modes) => [String.t()],
          optional(:default_output_modes) => [String.t()],
          optional(:supported_interfaces) => [map()],
          optional(:security_schemes) => map(),
          optional(:security) => list(),
          optional(:signatures) => list()
        }

  @type skill :: %{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          tags: [term()]
        }

  @type context :: %{
          task_id: String.t(),
          context_id: String.t() | nil,
          history: [AshA2A.Protocol.Message.t()],
          metadata: map(),
          extensions: %{optional(String.t()) => AshA2A.Protocol.Extension.activation()}
        }

  @type reply ::
          {:reply, [AshA2A.Protocol.Part.t()]}
          | {:message, [AshA2A.Protocol.Part.t()]}
          | {:stream, Enumerable.t()}
          | {:input_required, [AshA2A.Protocol.Part.t()]}
          | {:error, term()}

  @doc """
  Returns the agent's identity and capabilities.
  """
  @callback agent_card() :: card()

  @doc """
  Handles an incoming message. This is the core agent logic.
  """
  @callback handle_message(AshA2A.Protocol.Message.t(), context()) :: reply()

  @doc """
  Called when a task is canceled by the caller. Optional.
  """
  @callback handle_cancel(context()) :: :ok | {:error, String.t()}

  @typedoc """
  How the agent answers a message, declared before its handler runs.

    * `:task` - with a task. A stream is admitted first: the Task is stored
      and sent as the first frame before the handler runs.
    * `:message` - with a bare `{:message, parts}` and no task. Nothing is
      admitted or stored; a stream is exactly one Message, then it closes.
    * `:undeclared` - the handler decides when it answers. The stream opens
      once the handler has returned: with the one Message for a
      `{:message, parts}` reply, with the Task otherwise.
  """
  @type reply_mode :: :task | :message | :undeclared

  @doc """
  Declares how `message` will be answered (see `t:reply_mode/0`). Optional.

  A2A v1.1 (specification 3.1.2) has two stream patterns, a message-only
  stream and a task lifecycle stream, and the first frame commits the server
  to one of them. `use AshA2A.Protocol.Agent` defines this callback from its
  `:reply` option (`:task`, `:message`; `:undeclared` when the option is not
  given, which is what an agent with a hand-written `handle_message/2` got
  before the callback existed). Override it to decide per message.
  """
  @callback reply_mode(AshA2A.Protocol.Message.t()) :: reply_mode()

  @optional_callbacks reply_mode: 1

  @doc false
  defmacro __using__(opts) do
    card_ast = build_card_ast(opts)

    reply_mode =
      case Keyword.get(opts, :reply) do
        nil -> :undeclared
        mode when mode in [:task, :message] -> mode
        other -> raise ArgumentError, "reply: must be :task or :message, got #{inspect(other)}"
      end

    quote location: :keep do
      use GenServer

      @behaviour AshA2A.Protocol.Agent

      unquote(card_ast)

      @impl AshA2A.Protocol.Agent
      def handle_cancel(_context), do: :ok

      defoverridable handle_cancel: 1

      @impl AshA2A.Protocol.Agent
      def reply_mode(_message), do: unquote(reply_mode)

      defoverridable reply_mode: 1

      # --- GenServer client API ---

      @doc """
      Starts the agent process.

      ## Options

      - `:name` — process registration name (default: module name)
      - `:task_store` — `{module, opts}` tuple for external task persistence
      - `:push_sender` — `{module, opts}` implementing
        `AshA2A.Protocol.PushNotificationSender`, used to POST task updates to registered
        webhooks. Defaults to `AshA2A.Protocol.PushNotificationSender.HTTP` when `:req`
        is available; pass `nil` to disable delivery.
      - `:reconcile_on_start` — default `true`; with a `:task_store`, tasks left
        `:submitted`/`:working` by a previous incarnation are failed with
        reason `agent_restarted` at start. `false` leaves them untouched.
      """
      @spec start_link(keyword()) :: GenServer.on_start()
      def start_link(opts \\ []) do
        {name, opts} = Keyword.pop(opts, :name, __MODULE__)
        GenServer.start_link(__MODULE__, opts, name: name)
      end

      @doc """
      Sends a message to the agent and returns the resulting task.

      ## Options

      - `:timeout` — GenServer call timeout in ms (default: `60_000`)
      - `:admit_first` — when `true`, a new (task-less) send is persisted as a
        task before its handler starts, so `tasks/get` sees it and `cancel/3`
        interrupts it by id while this call is still blocked (a handler that
        answers a bare message completes the stored task). Off by default.
      - `:return_immediately` — when `true`, the task is stored and answered
        before its handler runs; the handler's outcome folds into the stored
        task
      - `:subscribe` — with `:return_immediately`, a pid that joins the task's
        subscriber fan-out at admission and receives
        `{:a2a_task_event, task_id, task}` for every later stored mutation
      - `:notify` — with `:admit_first`, a pid sent
        `{:ash_a2a_task_admitted, task_id}` once the task is stored
      """
      @spec call(GenServer.server(), AshA2A.Protocol.Message.t(), keyword()) ::
              {:ok, AshA2A.Protocol.Task.t() | AshA2A.Protocol.Message.t()} | {:error, term()}
      def call(server \\ __MODULE__, message, opts \\ []) do
        {timeout, opts} = Keyword.pop(opts, :timeout, 60_000)
        GenServer.call(server, {:message, message, opts}, timeout)
      end

      @doc """
      Cancels a running task.

      Idempotent per A2A v1.0 §3.3.1: canceling an already-canceled task
      returns `:ok` (the same effect as the first cancel); canceling a task
      in another terminal state returns `{:error, :not_cancelable}`.

      ## Options

      - `:timeout` — GenServer call timeout in ms (default: `60_000`)
      """
      @spec cancel(GenServer.server(), String.t(), keyword()) ::
              :ok | {:error, term()}
      def cancel(server \\ __MODULE__, task_id, opts \\ []) do
        {timeout, _opts} = Keyword.pop(opts, :timeout, 60_000)
        GenServer.call(server, {:cancel, task_id}, timeout)
      end

      @doc """
      Retrieves a task by ID.

      ## Options

      - `:timeout` — GenServer call timeout in ms (default: `5_000`)
      """
      @spec get_task(GenServer.server(), String.t(), keyword()) ::
              {:ok, AshA2A.Protocol.Task.t()} | {:error, :not_found}
      def get_task(server \\ __MODULE__, task_id, opts \\ []) do
        {timeout, _opts} = Keyword.pop(opts, :timeout, 5_000)
        GenServer.call(server, {:get_task, task_id}, timeout)
      end

      # --- GenServer callbacks (delegated to AshA2A.Protocol.Agent) ---

      @impl GenServer
      def init(opts), do: AshA2A.Protocol.Agent.__init__(__MODULE__, opts)

      @impl GenServer
      def handle_continue(request, state),
        do: AshA2A.Protocol.Agent.__handle_continue__(request, state)

      @impl GenServer
      def terminate(reason, state) do
        AshA2A.Protocol.Agent.__terminate__(reason, state)
      end

      defoverridable terminate: 2

      @impl GenServer
      def handle_call(request, from, state),
        do: AshA2A.Protocol.Agent.__handle_call__(request, from, state)

      @impl GenServer
      def handle_cast(request, state),
        do: AshA2A.Protocol.Agent.__handle_cast__(request, state)

      @impl GenServer
      def handle_info({:DOWN, _mref, :process, _pid, _reason} = msg, state),
        do: AshA2A.Protocol.Agent.__handle_info__(msg, state)

      def handle_info({:ash_a2a_protocol_task_done, _token, _result} = msg, state),
        do: AshA2A.Protocol.Agent.__handle_info__(msg, state)

      @before_compile AshA2A.Protocol.Agent
    end
  end

  # A stray message must never crash the agent (and lose its state). The
  # catch-all is emitted last (after any `handle_info/2` clauses the using
  # module defines) and is `generated: true` so a module with its own
  # catch-all does not get an unreachable-clause warning.
  defmacro __before_compile__(_env) do
    quote generated: true do
      def handle_info(msg, state),
        do: AshA2A.Protocol.Agent.__handle_info__(msg, state)
    end
  end

  # ---------------------------------------------------------------------------
  # Shared GenServer callback implementations (called by agent modules)
  # ---------------------------------------------------------------------------

  # Per-agent in-flight table for default-path task workers, held in the
  # agent process dictionary under the same scheme
  # `AshA2A.Transport.Runtime` uses for its own workers.
  @task_workers_key :ash_a2a_protocol_task_workers

  # Cancels any live detached drainers so they do not outlive the agent.
  @doc false
  def __terminate__(_reason, _state) do
    for {_key, {_mref, :drainer, _task_id, pid}} <- task_workers(), is_pid(pid) do
      try do
        Task.Supervisor.terminate_child(AshA2A.Transport.Runtime.worker_supervisor(), pid)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc false
  def __init__(module, opts) do
    task_store = Keyword.get(opts, :task_store)

    push_sender =
      Keyword.get(opts, :push_sender, AshA2A.Protocol.PushNotification.default_sender())

    state = %AshA2A.Protocol.Agent.State{
      module: module,
      task_store: task_store,
      push_sender: push_sender
    }

    # A durable store may hold in-flight tasks whose worker died with the
    # previous agent incarnation; sweep them once the agent is serving.
    if task_store != nil and Keyword.get(opts, :reconcile_on_start, true) != false do
      {:ok, state, {:continue, :reconcile_on_start}}
    else
      {:ok, state}
    end
  end

  # In-flight states only (`:submitted`, `:working`): `:input_required` /
  # `:auth_required` wait on the client, not on a dead worker, so they stay
  # resumable. Candidates are collected before any write (no mutate-while-paging).
  @doc false
  def __handle_continue__(:reconcile_on_start, state) do
    require Logger

    {candidates, issues} =
      Enum.reduce([:submitted, :working], {[], []}, fn status, {cands, issues} ->
        {tasks, issue} = AshA2A.Protocol.Agent.State.list_by_status_checked(state, status)

        if issue do
          Logger.warning(
            "ash_a2a reconcile sweep incomplete for status #{status}: #{issue}; " <>
              "#{length(tasks)} task(s) collected"
          )
        end

        {cands ++ tasks, if(issue, do: [{status, issue} | issues], else: issues)}
      end)

    state =
      Enum.reduce(candidates, state, fn listed, acc ->
        # `list_all` pages are stripped (history/artifacts cleared); re-read the
        # full task so the failed write does not erase them.
        task =
          case AshA2A.Protocol.Agent.State.get_task(acc, listed.id) do
            {:ok, full} -> full
            _ -> listed
          end

        if AshA2A.Protocol.Task.terminal?(task), do: acc, else: fail_restarted(task, acc)
      end)

    # Counter (no telemetry): visible in `state.runtime.reconcile_sweep`.
    stats = %{
      incomplete: Enum.reverse(issues),
      candidates: length(candidates),
      stale_skipped: Map.get(state.runtime, :reconcile_stale_skipped, 0),
      write_errors: Map.get(state.runtime, :reconcile_write_errors, 0)
    }

    {:noreply, %{state | runtime: Map.put(state.runtime, :reconcile_sweep, stats)}}
  end

  def __handle_continue__(_other, state), do: {:noreply, state}

  defp fail_restarted(task, state) do
    msg = AshA2A.Protocol.Message.new_agent("agent_restarted")
    failed = AshA2A.Protocol.Agent.State.transition(task, :failed, msg)

    failed = %{
      failed
      | metadata: Map.put(failed.metadata || %{}, :failure_reason, "agent_restarted")
    }

    # `task` is the copy read for this sweep; the write is refused when the
    # stored task moved since (e.g. a completion landed on a shared store).
    case AshA2A.Protocol.Agent.State.put_task_if_current(state, task, failed) do
      {:ok, state} ->
        state

      {:error, :stale} ->
        require Logger
        Logger.warning("ash_a2a reconcile skipped task #{task.id}: changed since read")
        skipped = Map.get(state.runtime, :reconcile_stale_skipped, 0) + 1
        %{state | runtime: Map.put(state.runtime, :reconcile_stale_skipped, skipped)}

      {:error, reason} ->
        require Logger
        Logger.warning("ash_a2a reconcile failed to write task #{task.id}: #{inspect(reason)}")
        errors = Map.get(state.runtime, :reconcile_write_errors, 0) + 1
        %{state | runtime: Map.put(state.runtime, :reconcile_write_errors, errors)}
    end
  end

  # SEC-02/SEC-08: the handler never runs in this process. The default
  # path offloads `Runtime.process_message/6` / `Runtime.continue_task/5`
  # — the same task-lifecycle entry points as before — to a monitored
  # worker, so a raise/kill in `handle_message/2` kills only the worker:
  # its DOWN is converted to a typed, redacted internal error
  # (`AshA2A.Transport.SafeError`) and this GenServer keeps serving every
  # other caller. The success path replays exactly the reply contract this
  # clause always had.
  @doc false
  def __handle_call__({:message, message, opts}, from, state) do
    task_id = Keyword.get(opts, :task_id)
    context_id = Keyword.get(opts, :context_id)
    metadata = Keyword.get(opts, :metadata, %{})
    extensions = Keyword.get(opts, :extensions, %{})
    immediate? = Keyword.get(opts, :return_immediately, false) == true

    with :ok <- validate_message_input(state.module, message, opts) do
      if task_id do
        case AshA2A.Protocol.Agent.State.get_task(state, task_id) do
          {:ok, task} ->
            declared = message.context_id || context_id

            cond do
              # A follow-up must stay inside the stored task's context.
              declared != nil and task.context_id != nil and declared != task.context_id ->
                {:reply, {:error, :context_mismatch}, state}

              # A2A v1.1 ifGenerationMatch: optimistic concurrency on an
              # existing task (ignored for new tasks).
              AshA2A.Protocol.ClientArtifacts.check_generation(
                task,
                Keyword.get(opts, :if_generation_match)
              ) != :ok ->
                {:reply, {:error, :generation_mismatch}, state}

              immediate? and AshA2A.Protocol.Task.terminal?(task) ->
                {:reply, {:error, :not_continuable}, state}

              immediate? ->
                admit_continue_immediately(
                  message,
                  task,
                  extensions,
                  from,
                  Keyword.get(opts, :subscribe),
                  state
                )

              AshA2A.Protocol.Task.terminal?(task) ->
                {:reply, {:error, :not_continuable}, state}

              # Blocking continuation: the guard check above and the
              # generation-bumping write below happen in this one call, so a
              # second send carrying the same guard sees the new generation
              # and gets `:generation_mismatch`. The worker runs the
              # already-admitted task (the message is not appended twice).
              true ->
                admit_continue_blocking(message, task, extensions, from, state)
            end

          {:error, :not_found} ->
            {:reply, {:error, :not_found}, state}
        end
      else
        case resolve_references(message, context_id, opts, state) do
          {:ok, context_id} ->
            cond do
              # An admit-first stream (`stream_admit: true`) for a message
              # this agent has not declared a task for: the handler runs
              # first and decides. A bare Message answers the caller with
              # nothing stored; a task is stored then, with the caller as
              # its subscriber.
              immediate? and Keyword.get(opts, :stream_admit, false) == true and
                  apply(state.module, :reply_mode, [message]) != :task ->
                spawn_task_worker(
                  {:new, message, context_id, metadata, extensions},
                  {:late_admit, from, Keyword.get(opts, :subscribe)},
                  nil,
                  state
                )

              immediate? ->
                admit_new_immediately(
                  message,
                  context_id,
                  metadata,
                  extensions,
                  from,
                  Keyword.get(opts, :subscribe),
                  state
                )

              # Opt-in (`admit_first: true`): persist the task before its
              # worker starts so it can be read/canceled by id while the
              # blocking send is still pending.
              Keyword.get(opts, :admit_first, false) == true ->
                admit_new_blocking(
                  message,
                  context_id,
                  metadata,
                  extensions,
                  Keyword.get(opts, :notify),
                  from,
                  state
                )

              true ->
                spawn_task_worker(
                  {:new, message, context_id, metadata, extensions},
                  from,
                  nil,
                  state
                )
            end

          {:error, _} = error ->
            {:reply, error, state}
        end
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def __handle_call__({:cancel, task_id}, _from, state) do
    case AshA2A.Protocol.Agent.State.get_task(state, task_id) do
      {:ok, task} ->
        cond do
          # A2A v1.0 §3.3.1: cancel is idempotent — a repeated cancel of
          # an already-canceled task has the same effect as the first one
          # (success, reporting the canceled task). The cancel hook does
          # not run a second time, no push notification re-fires, and the
          # stored terminal task is returned as-is.
          task.status.state == :canceled ->
            {:reply, :ok, state}

          # Other terminal states are genuinely not cancelable.
          task.status.state in [:completed, :failed, :rejected] ->
            {:reply, {:error, :not_cancelable}, state}

          true ->
            cancel_active_task(task, state)
        end

      {:error, :not_found} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def __handle_call__({:get_task, task_id}, _from, state) do
    {:reply, AshA2A.Protocol.Agent.State.get_task(state, task_id), state}
  end

  # A2A v1.1 client-written artifacts, applied to the stored task after
  # its message was appended. `decoded` is
  # `ClientArtifacts.decode_updates/1` output; the card must declare
  # `user_artifacts`.
  def __handle_call__({:apply_artifact_updates, task_id, decoded}, from, state) do
    __handle_call__({:apply_artifact_updates, task_id, decoded, nil}, from, state)
  end

  # `if_generation_match` is rechecked here, inside the serialized
  # GenServer, so a check-then-apply race across HTTP processes cannot
  # admit two writers against one generation.
  def __handle_call__(
        {:apply_artifact_updates, task_id, decoded, if_generation_match},
        _from,
        state
      ) do
    with {:ok, card} <- isolated_card(state.module, true),
         :ok <- AshA2A.Protocol.ClientArtifacts.check_user_artifacts(card, decoded),
         {:ok, task} <- AshA2A.Protocol.Agent.State.get_task(state, task_id),
         :ok <- AshA2A.Protocol.ClientArtifacts.check_generation(task, if_generation_match) do
      task = AshA2A.Protocol.ClientArtifacts.apply_updates(task, decoded)

      case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
        {:ok, state} ->
          AshA2A.Protocol.PushNotification.deliver(state, task)
          state = notify_subscribers(state, task)
          {:reply, {:ok, task}, state}

        {:error, reason} ->
          {:reply, {:error, store_write_error(reason)}, state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def __handle_call__({:list_tasks, params}, _from, state) do
    {:reply, AshA2A.Protocol.Agent.State.list_tasks(state, params), state}
  end

  def __handle_call__(:get_agent_card, _from, state) do
    case isolated_card(state.module, false) do
      {:ok, card} -> {:reply, card, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def __handle_call__({:set_push_config, config}, _from, state) do
    {state, result} = AshA2A.Protocol.Agent.State.put_push_config(state, config)
    {:reply, result, state}
  end

  def __handle_call__({:get_push_config, task_id, config_id}, _from, state) do
    {:reply, AshA2A.Protocol.Agent.State.get_push_config(state, task_id, config_id), state}
  end

  def __handle_call__({:list_push_configs, task_id}, _from, state) do
    {:reply, AshA2A.Protocol.Agent.State.list_push_configs(state, task_id), state}
  end

  def __handle_call__({:delete_push_config, task_id, config_id}, _from, state) do
    {state, result} =
      AshA2A.Protocol.Agent.State.delete_push_config(state, task_id, config_id)

    {:reply, result, state}
  end

  # One streamed chunk, stored as its own task mutation: the artifact gains
  # the chunk's parts and the generation advances by one (A2A v1.1 3.2.7).
  # Called by the stream wrapper (`AshA2A.Protocol.Agent.Runtime.wrap_stream/4`)
  # from the process that enumerates the stream; replies `{:ok, generation}`.
  def __handle_call__({:stream_chunk, task_id, artifact_id, part}, from, state),
    do: __handle_call__({:stream_chunk, task_id, artifact_id, part, false}, from, state)

  # `last?`: the chunk completes the artifact (`end_generation` is this
  # mutation's generation), so its event carries `lastChunk: true`.
  def __handle_call__({:stream_chunk, task_id, artifact_id, part, last?}, _from, state) do
    case AshA2A.Protocol.Agent.State.get_task(state, task_id) do
      {:ok, %{status: %{state: terminal}}}
      when terminal in [:completed, :failed, :canceled, :rejected] ->
        {:reply, {:error, :terminal}, state}

      {:ok, task} ->
        chunk =
          struct(AshA2A.Protocol.Artifact, artifact_id: artifact_id, parts: List.wrap(part))

        {task, _stored} =
          AshA2A.Protocol.Task.Generation.record_artifact(task, chunk, last? == true)

        case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
          {:ok, state} ->
            state = notify_subscribers(state, task)
            {:reply, {:ok, AshA2A.Protocol.Task.Generation.generation_of(task)}, state}

          {:error, reason} ->
            {:reply, {:error, store_write_error(reason)}, state}
        end

      {:error, :not_found} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  # Whether this agent process holds the task in memory (it ran or
  # continued it), as opposed to only being able to read it from the
  # task store.
  def __handle_call__({:ash_a2a_task_local?, task_id}, _from, state) do
    {:reply, Map.has_key?(state.tasks, task_id), state}
  end

  def __handle_call__({:subscribe, task_id}, from, state),
    do: __handle_call__({:subscribe, task_id, []}, from, state)

  # `opts[:max_queue]` overrides `config :ash_a2a, :subscriber_max_queue`
  # for this subscriber's mailbox bound.
  def __handle_call__({:subscribe, task_id, opts}, {pid, _tag}, state) when is_list(opts) do
    case AshA2A.Protocol.Agent.State.get_task(state, task_id) do
      {:ok, task} ->
        cond do
          AshA2A.Protocol.Task.terminal?(task) ->
            {:reply, {:error, :terminal}, state}

          AshA2A.Protocol.Agent.State.subscriber_admission(
            state,
            task_id,
            pid,
            AshA2A.Protocol.Agent.State.max_remote_subscribers(),
            &AshA2A.Protocol.Agent.State.remote_pid?/1
          ) != :ok ->
            {:reply, {:error, :too_many_subscribers}, state}

          true ->
            # Never hand back metadata[:stream]: enumerating it replays the
            # agent's output from the start and casts a second
            # {:stream_done, …}, duplicating artifacts and history. A
            # subscriber receives pushed events instead.
            snapshot = AshA2A.Protocol.Task.strip_stream_metadata(task)

            {:reply, {:ok, snapshot},
             AshA2A.Protocol.Agent.State.add_subscriber(state, task_id, pid, opts)}
        end

      {:error, :not_found} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def __handle_call__({:subscribe, _task_id, _opts}, _from, state),
    do: {:reply, {:error, :invalid_subscribe_opts}, state}

  # Owner-scoped `tasks/list` (A2ATransport.Plug): answered through the
  # same owner gate as the full `AshA2A.Agent` surface, so a bare protocol
  # agent never enumerates another principal's tasks (anonymous callers
  # never list) and never answers a typed `:unsupported` for a capability
  # the task store provides.
  # Owner-scoped single-task read used by the HTTP+JSON binding
  # (`owned_task/3`): same owner gate as the full `AshA2A.Agent` surface.
  def __handle_call__({:ash_a2a_get_task, principal, task_id}, _from, state) do
    {:reply, AshA2A.Transport.Runtime.get_task_for(state, principal, task_id), state}
  end

  def __handle_call__({:ash_a2a_list_tasks, principal, params}, _from, state) do
    {:reply, AshA2A.Transport.Runtime.list_tasks_for(state, principal, params), state}
  end

  @doc false
  def __handle_cast__({:deliver_push, task_id}, state) do
    case AshA2A.Protocol.Agent.State.get_task(state, task_id) do
      {:ok, task} -> AshA2A.Protocol.PushNotification.deliver(state, task)
      {:error, :not_found} -> :ok
    end

    {:noreply, state}
  end

  def __handle_cast__({:stream_done, task_id, artifact_id, parts, outcome}, state) do
    case AshA2A.Protocol.Agent.State.get_task(state, task_id) do
      {:ok, %{status: %{state: terminal}}}
      when terminal in [:completed, :failed, :canceled, :rejected] ->
        # Late event after a terminal state (e.g. cancel won the race):
        # never overwrite or resurrect, only record it.
        :telemetry.execute([:a2a, :task, :late_event_dropped], %{count: 1}, %{
          task_id: task_id,
          terminal_state: terminal,
          event: :stream_done
        })

        {:noreply, state}

      {:ok, task} ->
        artifact =
          case artifact_id do
            nil -> AshA2A.Protocol.Artifact.new(parts)
            id -> struct(AshA2A.Protocol.Artifact, artifact_id: id, parts: parts)
          end

        agent_msg = AshA2A.Protocol.Message.new_agent(parts)

        # Each chunk was already stored as its own mutation by
        # `{:stream_chunk, ...}` (A2A v1.1 3.2.7: one event per mutation).
        # Only parts no chunk call stored (the stream was enumerated
        # inside this process, or a chunk call failed) are folded here.
        task = AshA2A.Protocol.Agent.Runtime.finish_stream_artifact(task, artifact)

        task = %{
          task
          | history:
              AshA2A.Protocol.Task.Generation.cap_history(
                task.history ++ [agent_msg],
                AshA2A.Protocol.Task.Generation.cap()
              )
        }

        task = %{task | metadata: Map.delete(task.metadata, :stream)}

        # A stream that raised or was abandoned did not produce the result
        # it promised. The parts it managed to emit are kept — they are
        # still the agent's output — but the state says so rather than
        # reporting success to `tasks/get`, webhooks and subscribers alike.
        final_state = if outcome == :complete, do: :completed, else: :failed

        task = AshA2A.Protocol.Agent.State.transition(task, final_state)

        # Deliver/notify only a task the store accepted: a never-stored
        # `:completed` must not be visible to webhooks/subscribers.
        case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
          {:ok, state} ->
            AshA2A.Protocol.PushNotification.deliver(state, task)
            state = notify_subscribers(state, task)
            {:noreply, state}

          {:error, reason} ->
            # No caller is waiting on a stream_done cast; log opaquely.
            _ = store_write_error(reason)
            {:noreply, state}
        end

      {:error, :not_found} ->
        {:noreply, state}
    end
  end

  # A worker's DOWN is the failure half of the isolation contract: reply
  # to the pending caller and fail the task without ever exposing the
  # worker's exit reason (`_reason` is only ever logged server-side, under
  # a fresh opaque ref, by `SafeError.internal/3`).
  @doc false
  def __handle_info__({:DOWN, mref, :process, _pid, reason}, state) do
    case Enum.find(task_workers(), fn {_token, {ref, _from, _id, _pid}} -> ref == mref end) do
      # Detached stream drainer: a normal exit is completion; any other
      # exit fails the task it was draining.
      {token, {_mref, :drainer, task_id, _pid}} ->
        Process.put(@task_workers_key, Map.delete(task_workers(), token))

        # `:noproc` is a drainer already gone when monitored: completion.
        if reason in [:normal, :noproc] do
          {:noreply, state}
        else
          {:noreply, state |> then(&fail_worker_task(task_id, :detached, reason, &1)) |> retain()}
        end

      {token, {_mref, from, task_id, _pid}} ->
        {_entry, rest} = Map.pop(task_workers(), token)
        Process.put(@task_workers_key, rest)
        {:noreply, state |> then(&fail_worker_task(task_id, from, reason, &1)) |> retain()}

      # Not a task worker — a monitored subscriber (SSE connection)
      # went away; registration goes with it.
      nil ->
        {:noreply, AshA2A.Protocol.Agent.State.drop_subscriber(state, mref)}
    end
  end

  def __handle_info__({:ash_a2a_protocol_task_done, token, result}, state) do
    case Map.pop(task_workers(), token) do
      {{mref, from, task_id, _pid}, rest} ->
        Process.demonitor(mref, [:flush])
        Process.put(@task_workers_key, rest)
        {:noreply, task_id |> apply_default_result(from, result, state) |> retain()}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  # Catch-all: unknown messages are logged at debug and ignored.
  def __handle_info__(msg, state) do
    require Logger
    Logger.debug(fn -> "ash_a2a agent ignored unexpected message: #{inspect(msg, limit: 5)}" end)
    {:noreply, state}
  end

  # J2-07: bounded in-memory task retention (`:max_tasks` under
  # `config :ash_a2a, :execution`, default 10_000; oldest terminal first).
  defp retain(state) do
    AshA2A.Transport.Runtime.enforce_retention(
      state,
      AshA2A.Transport.Runtime.current_retention_limit(state)
    )
  end

  # Input-mode admission against the agent card (opt out with
  # `validate_input_modes: false`).
  defp validate_message_input(module, message, opts) do
    card =
      if function_exported?(module, :agent_card, 0),
        do: module.agent_card(),
        else: nil

    AshA2A.Protocol.InputModeValidator.validate_input(message, card, opts)
  end

  # referenceTaskIds: each must exist (and be owned by `opts[:principal]`
  # when one is supplied); a context-less message inherits the first
  # referenced task's context.
  defp resolve_references(message, context_id, opts, state) do
    context_id = context_id || message.context_id
    principal = Keyword.get(opts, :principal)

    result =
      Enum.reduce_while(List.wrap(message.reference_task_ids), {:ok, []}, fn ref_id, {:ok, acc} ->
        case AshA2A.Protocol.Agent.State.get_task(state, ref_id) do
          {:ok, ref} ->
            if is_nil(principal) or AshA2A.Transport.Runtime.owned_by?(ref, principal) do
              {:cont, {:ok, [ref | acc]}}
            else
              {:halt, {:error, :not_found}}
            end

          {:error, :not_found} ->
            {:halt, {:error, :not_found}}

          {:error, _reason} ->
            {:halt, {:error, :not_found}}
        end
      end)

    case result do
      {:ok, refs} ->
        inherited =
          refs |> Enum.reverse() |> Enum.find_value(& &1.context_id)

        {:ok, context_id || inherited}

      {:error, _} = error ->
        error
    end
  end

  # returnImmediately: admit + persist the task, answer with it now, and
  # run the handler detached; its outcome folds into the stored task.
  defp admit_new_immediately(
         message,
         context_id,
         metadata,
         extensions,
         from,
         subscriber,
         state
       ) do
    task = AshA2A.Protocol.Task.new(context_id: context_id, metadata: metadata)
    task = AshA2A.Protocol.Task.Generation.append_message(task, message)
    admit_immediately(message, task, extensions, from, subscriber, state)
  end

  # Pre-admitted blocking send: the task (carrying the caller's metadata,
  # so owner/tenant gating applies as for any stored task) is persisted
  # `:submitted` before the worker starts, and `notify` (a pid) receives
  # `{:ash_a2a_task_admitted, task_id}` so the caller can cancel by id
  # while `call/3` is still blocked. The caller itself stays the reply
  # target: it is answered when the worker finishes or the task is
  # canceled.
  defp admit_new_blocking(message, context_id, metadata, extensions, notify, from, state) do
    task = AshA2A.Protocol.Task.new(context_id: context_id, metadata: metadata)
    task = AshA2A.Protocol.Task.Generation.append_message(task, message)

    case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
      {:ok, state} ->
        state = AshA2A.Protocol.Agent.State.track_context(state, task)
        if is_pid(notify), do: send(notify, {:ash_a2a_task_admitted, task.id})
        spawn_task_worker({:admitted, message, task, extensions}, from, task.id, state)

      {:error, reason} ->
        {:reply, {:error, store_write_error(reason)}, state}
    end
  end

  defp admit_continue_blocking(message, task, extensions, from, state) do
    task = AshA2A.Protocol.Task.Generation.append_message(task, message)
    task = AshA2A.Protocol.Agent.State.transition(task, :working)

    case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
      {:ok, state} ->
        state = AshA2A.Protocol.Agent.State.track_context(state, task)
        spawn_task_worker({:admitted, message, task, extensions}, from, task.id, state)

      {:error, reason} ->
        {:reply, {:error, store_write_error(reason)}, state}
    end
  end

  defp admit_continue_immediately(message, task, extensions, from, subscriber, state) do
    task = AshA2A.Protocol.Task.Generation.append_message(task, message)
    task = AshA2A.Protocol.Agent.State.transition(task, :working)
    admit_immediately(message, task, extensions, from, subscriber, state)
  end

  # `subscriber` (the `:subscribe` call option, a pid) joins the task's
  # subscriber fan-out in the same step that stores the task, so it is
  # shown every later mutation: nothing can land between the admission
  # and a separate `{:subscribe, id}` call.
  defp admit_immediately(message, task, extensions, from, subscriber, state) do
    case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
      {:ok, state} ->
        state = AshA2A.Protocol.Agent.State.track_context(state, task)

        state =
          if is_pid(subscriber),
            do: AshA2A.Protocol.Agent.State.add_subscriber(state, task.id, subscriber),
            else: state

        reply_to(from, {:ok, task})
        spawn_task_worker({:admitted, message, task, extensions}, :detached, task.id, state)

      {:error, reason} ->
        {:reply, {:error, store_write_error(reason)}, state}
    end
  end

  defp cancel_active_task(task, state) do
    context = %{
      task_id: task.id,
      context_id: task.context_id,
      history: task.history,
      metadata: task.metadata,
      extensions: %{}
    }

    span_meta = %{
      agent: state.module,
      task_id: task.id,
      context_id: task.context_id
    }

    result =
      :telemetry.span([:a2a, :agent, :cancel], span_meta, fn ->
        {isolated(fn -> AshA2A.Protocol.Agent.Runtime.run_cancel(state.module, context) end),
         span_meta}
      end)

    case result do
      :ok ->
        task = AshA2A.Protocol.Agent.State.transition(task, :canceled)

        case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
          {:ok, state} ->
            AshA2A.Protocol.PushNotification.deliver(state, task)
            state = notify_subscribers(state, task)
            interrupt_task_worker(task.id, task)
            {:reply, :ok, state}

          {:error, reason} ->
            {:reply, {:error, store_write_error(reason)}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}

      other ->
        {:reply,
         {:error,
          AshA2A.Transport.SafeError.internal(:internal_error, {:bad_cancel_return, other})},
         state}
    end
  end

  # Runs user callback code (`handle_cancel/1`, `agent_card/0`) in a
  # supervised, unlinked task with a bounded wait, so a raise, exit, throw
  # or hang never takes the agent down. Failures become a typed internal
  # error (opaque ref; the raw term is logged server-side only).
  # Timeout: `config :ash_a2a, :callback_timeout` (ms, default 5_000).
  defp isolated(fun) do
    timeout = Application.get_env(:ash_a2a, :callback_timeout, 5_000)

    task =
      Task.Supervisor.async_nolink(AshA2A.Transport.Runtime.worker_supervisor(), fun)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, AshA2A.Transport.SafeError.internal(:internal_error, {:callback_exit, reason})}

      nil ->
        {:error, AshA2A.Transport.SafeError.internal(:internal_error, :callback_timeout)}
    end
  catch
    kind, value ->
      {:error,
       AshA2A.Transport.SafeError.internal(:internal_error, {:callback_failed, kind, value})}
  end

  defp isolated_card(module, nil_if_absent?) do
    cond do
      function_exported?(module, :agent_card, 0) ->
        case isolated(fn -> {:ok, module.agent_card()} end) do
          {:ok, _} = ok -> ok
          {:error, _} = error -> error
        end

      nil_if_absent? ->
        {:ok, nil}

      true ->
        # Preserves the historical behaviour: an agent without a card
        # fails loudly inside the isolated call rather than the agent.
        isolated(fn -> {:ok, module.agent_card()} end)
    end
  end

  # A2A v1.0 §3.1.5 in-flight cancel: once the canceled task is
  # persisted, the still-running default-path worker for it is demonitored
  # and killed (so its effect never commits), its token is dropped (a late
  # result or DOWN is a no-op) and a pending `message/send` caller is
  # answered with the canceled task rather than left to complete.
  defp interrupt_task_worker(task_id, canceled) do
    # Cancel is best-effort for non-transactional effects: a worker that
    # already performed one cannot take it back. Every worker of the task
    # is stopped (not only the first), so none can commit afterwards.
    task_workers()
    |> Enum.filter(fn {_token, {_ref, _from, id, _pid}} -> id == task_id end)
    |> Enum.each(fn {token, {mref, from, _id, pid}} ->
      Process.demonitor(mref, [:flush])
      Process.exit(pid, :kill)
      Process.put(@task_workers_key, Map.delete(task_workers(), token))
      reply_to(from, {:ok, canceled})
    end)

    :ok
  end

  # Mirrors `AshA2A.Transport.Runtime.spawn_worker/4`: a monitored worker
  # rooted at this agent via `$callers`, a fresh token routing the result
  # back, and a per-agent in-flight table in the process dictionary.
  defp spawn_task_worker(job, from, task_id, state) do
    parent = self()
    callers = [parent | Process.get(:"$callers", [])]
    token = make_ref()
    module = state.module

    # J2-08: the worker runs under the agent's linked `Task.Supervisor`
    # (crash reports, cleanup on agent shutdown). It waits for `:go` so the
    # monitor is in place before it can exit.
    start =
      Task.Supervisor.start_child(
        AshA2A.Transport.Runtime.worker_supervisor(),
        fn ->
          # Bounded wait so a worker never blocks forever if `:go` is lost.
          receive do
            {:ash_a2a_protocol_worker_go, ^token} -> :ok
          after
            5_000 -> exit(:go_unavailable)
          end

          Process.put(:"$callers", callers)
          send(parent, {:ash_a2a_protocol_task_done, token, run_default_task(module, job)})
        end,
        restart: :temporary
      )

    case start do
      {:ok, pid} ->
        mref = Process.monitor(pid)
        send(pid, {:ash_a2a_protocol_worker_go, token})

        Process.put(
          @task_workers_key,
          Map.put(task_workers(), token, {mref, from, task_id, pid})
        )

        {:noreply, state}

      {:error, reason} ->
        error =
          AshA2A.Transport.SafeError.internal(:internal_error, {:worker_start_failed, reason})

        reply_to(from, {:error, error})
        {:noreply, state}
    end
  end

  # Runs entirely in the worker. Both Runtime entry points touch `state`
  # only through pure struct functions (`State.transition/3`,
  # `State.track_context/2`), so the worker runs against a minimal fresh
  # struct — the worker never sees the live state — and the resulting
  # task/message is folded into the server's CURRENT state afterwards.
  defp run_default_task(module, {:new, message, context_id, metadata, extensions}) do
    {:ok,
     AshA2A.Protocol.Agent.Runtime.process_message(
       module,
       message,
       context_id,
       %AshA2A.Protocol.Agent.State{module: module},
       metadata,
       extensions
     )}
  end

  defp run_default_task(module, {:admitted, message, task, extensions}) do
    AshA2A.Protocol.Agent.Runtime.run_admitted(
      module,
      message,
      task,
      %AshA2A.Protocol.Agent.State{module: module},
      extensions
    )
  end

  defp run_default_task(module, {:continue, message, task, extensions}) do
    AshA2A.Protocol.Agent.Runtime.continue_task(
      module,
      message,
      task,
      %AshA2A.Protocol.Agent.State{module: module},
      extensions
    )
  end

  # Success half of the contract — the same case split the inline path
  # always performed, but applied against the CURRENT state (the worker
  # computed `task` against a snapshot, and updates that landed while the
  # handler ran must not be clobbered by it).
  defp reply_to(:detached, _reply), do: :ok
  defp reply_to(:drainer, _reply), do: :ok
  defp reply_to({:late_admit, from, _subscriber}, reply), do: GenServer.reply(from, reply)
  defp reply_to(from, reply), do: GenServer.reply(from, reply)

  # A returnImmediately task was already answered at admission; its
  # handler outcome only folds into the stored task. A task that went
  # terminal meanwhile (cancel won the race) is never overwritten.
  defp apply_default_result(task_id, :detached, result, state) do
    stored = AshA2A.Protocol.Agent.State.get_task(state, task_id)

    case {stored, result} do
      {{:ok, %{status: %{state: s}}}, _}
      when s in [:completed, :failed, :canceled, :rejected] ->
        state

      {{:ok, task}, {:ok, {%AshA2A.Protocol.Message{} = agent_message, _snapshot}}} ->
        task = %{
          task
          | history:
              AshA2A.Protocol.Task.Generation.cap_history(
                task.history ++ [agent_message],
                AshA2A.Protocol.Task.Generation.cap()
              )
        }

        task = AshA2A.Protocol.Agent.State.transition(task, :completed, agent_message)
        persist_and_announce(state, task)

      {{:ok, _task}, {:ok, {%AshA2A.Protocol.Task{} = task, _snapshot}}} ->
        task = maybe_wrap_stream(task, :detached)
        persist_and_announce(state, task)

      {{:ok, _task}, {:error, reason}} ->
        fail_worker_task(task_id, :detached, reason, state)

      _ ->
        state
    end
  end

  # A stream whose handler ran first (`{:late_admit, from, subscriber}`):
  # a bare Message answers the caller and nothing is stored (the
  # message-only stream). A task is stored now; the caller's stream
  # process joins its subscriber fan-out in the same step, and a
  # `{:stream, enum}` reply is drained here, as for any task nobody
  # consumes inline.
  defp apply_default_result(_task_id, {:late_admit, from, subscriber}, result, state) do
    case result do
      {:ok, {%AshA2A.Protocol.Message{} = agent_message, _snapshot}} ->
        reply_to(from, {:ok, agent_message})
        state

      {:ok, {%AshA2A.Protocol.Task{} = task, _snapshot}} ->
        case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
          {:ok, state} ->
            state = AshA2A.Protocol.Agent.State.track_context(state, task)

            state =
              if is_pid(subscriber) and not AshA2A.Protocol.Task.terminal?(task),
                do: AshA2A.Protocol.Agent.State.add_subscriber(state, task.id, subscriber),
                else: state

            reply_to(from, {:ok, AshA2A.Protocol.Task.strip_stream_metadata(task)})
            task = maybe_wrap_stream(task, :detached)

            # Second write is checked too: on failure the task stays at the
            # first stored state and nothing is announced (logged only).
            case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
              {:ok, state} ->
                AshA2A.Protocol.PushNotification.deliver(state, task)
                state

              {:error, write_reason} ->
                _ = store_write_error(write_reason)
                state
            end

          {:error, reason} ->
            reply_to(from, {:error, store_write_error(reason)})
            state
        end

      {:error, reason} ->
        reply_to(from, {:error, reason})
        state
    end
  end

  defp apply_default_result(task_id, from, result, state) do
    case result do
      {:ok, {%AshA2A.Protocol.Message{} = agent_message, _snapshot}} ->
        reply_to(from, {:ok, agent_message})
        complete_admitted_with_message(task_id, agent_message, state)

      {:ok, {%AshA2A.Protocol.Task{} = task, _snapshot}} ->
        task = maybe_wrap_stream(task, from)

        case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
          {:ok, state} ->
            state = AshA2A.Protocol.Agent.State.track_context(state, task)
            AshA2A.Protocol.PushNotification.deliver(state, task)
            state = notify_subscribers(state, task)
            reply_to(from, {:ok, task})
            state

          {:error, reason} ->
            reply_to(from, {:error, store_write_error(reason)})
            state
        end

      {:error, reason} ->
        reply_to(from, {:error, reason})
        state
    end
  end

  # A pre-admitted task (`admit_first: true`) whose handler answered with a
  # bare Message must not stay stranded `:submitted`: it completes with
  # that message. No-op when there is no stored task or it is terminal.
  defp complete_admitted_with_message(nil, _message, state), do: state

  defp complete_admitted_with_message(task_id, agent_message, state) do
    case AshA2A.Protocol.Agent.State.get_task(state, task_id) do
      {:ok, task} ->
        if AshA2A.Protocol.Task.terminal?(task) do
          state
        else
          task = %{
            task
            | history:
                AshA2A.Protocol.Task.Generation.cap_history(
                  task.history ++ [agent_message],
                  AshA2A.Protocol.Task.Generation.cap()
                )
          }

          task = AshA2A.Protocol.Agent.State.transition(task, :completed, agent_message)

          # The caller was already answered with the message; a failed write
          # leaves the task at its last stored state (logged, opaque ref).
          case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
            {:ok, state} ->
              state

            {:error, reason} ->
              _ = store_write_error(reason)
              state
          end
        end

      _ ->
        state
    end
  end

  # Crash half. A continued task exists in this state, so it fails exactly
  # the way `AshA2A.Transport.Runtime.apply_reply({:error, reason}, task)`
  # fails one: `:failed` with a redacted status message, push delivered,
  # subscribers notified, caller answered `{:ok, failed_task}`. A crashed
  # new task was never observable (the default path persists a task only
  # after the handler returns), so there is no task id to hand back — the
  # caller gets the typed internal_error map, code + opaque ref only.
  defp fail_worker_task(task_id, from, reason, state) do
    error = AshA2A.Transport.SafeError.internal(:internal_error, {:worker_exit, reason})

    case task_id && AshA2A.Protocol.Agent.State.get_task(state, task_id) do
      {:ok, task} ->
        if AshA2A.Protocol.Task.terminal?(task) do
          # Defensive, mirrors `AshA2A.Transport.Runtime.finish/5`: a task
          # finalized by another path is never overwritten.
          reply_to(from, {:ok, task})
          state
        else
          error_msg =
            AshA2A.Protocol.Message.new_agent(
              "Error: #{inspect(AshA2A.Transport.SafeError.redact(error))}"
            )

          task = AshA2A.Protocol.Agent.State.transition(task, :failed, error_msg)

          # An unpersisted failure is never announced nor acknowledged as a
          # task: the task stays at its last stored state (the failed write
          # is logged under an opaque ref) and the caller gets a typed error.
          case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
            {:ok, state} ->
              AshA2A.Protocol.PushNotification.deliver(state, task)
              state = notify_subscribers(state, task)
              reply_to(from, {:ok, task})
              state

            {:error, write_reason} ->
              reply_to(from, {:error, store_write_error(write_reason)})
              state
          end
        end

      _no_task ->
        reply_to(from, {:error, error})
        state
    end
  end

  # Store first; push/subscribers only for a task the store accepted. A
  # detached task has no caller to answer, so a failed write is only logged
  # (opaque ref) and the state is left unchanged.
  defp persist_and_announce(state, task) do
    case AshA2A.Protocol.Agent.State.put_task_checked(state, task) do
      {:ok, state} ->
        AshA2A.Protocol.PushNotification.deliver(state, task)
        notify_subscribers(state, task)

      {:error, reason} ->
        _ = store_write_error(reason)
        state
    end
  end

  # Typed internal error for a failed task write; the raw store term is
  # logged server-side under an opaque ref and never returned.
  defp store_write_error(reason),
    do: AshA2A.Transport.SafeError.internal(:internal_error, {:task_store_write_failed, reason})

  defp task_workers, do: Process.get(@task_workers_key, %{})

  # Public so `AshA2A.Transport.Runtime.finish_persisted/6` fans out through
  # the same bounded path (queue-length check, `:overflow` drop + notice)
  # instead of an unbounded raw `send/2`. Returns the updated state; a
  # terminal task also drops its registrations.
  @doc false
  @spec notify_subscribers(AshA2A.Protocol.Agent.State.t(), AshA2A.Protocol.Task.t()) ::
          AshA2A.Protocol.Agent.State.t()
  def notify_subscribers(state, task) do
    snapshot = AshA2A.Protocol.Task.strip_stream_metadata(task)

    state =
      Enum.reduce(
        AshA2A.Protocol.Agent.State.subscriber_entries(state, task.id),
        state,
        fn {pid, ref}, acc ->
          limit = AshA2A.Protocol.Agent.State.subscriber_limit(acc, ref)

          case queue_len(pid) do
            {:message_queue_len, len} when len > limit ->
              require Logger

              Logger.warning(
                "ash_a2a dropping stalled subscriber for task #{task.id}: " <>
                  "mailbox #{len} > bound #{limit}"
              )

              send(pid, {:a2a_subscriber_dropped, task.id, :overflow})
              AshA2A.Protocol.Agent.State.evict_subscriber(acc, ref)

            _ ->
              send(pid, {:a2a_task_event, task.id, snapshot})
              acc
          end
        end
      )

    # A terminal task ends every stream attached to it, so the
    # registrations go with it rather than lingering until each
    # connection happens to close.
    if AshA2A.Protocol.Task.terminal?(task) do
      AshA2A.Protocol.Agent.State.drop_subscribers(state, task.id)
    else
      state
    end
  end

  # Mailbox length of a subscriber; `:unknown` for a non-local pid (where
  # `Process.info/2` raises) so the bound is skipped and the event sent.
  @doc false
  @spec queue_len(pid()) :: {:message_queue_len, non_neg_integer()} | :unknown
  def queue_len(pid) when is_pid(pid) do
    if node(pid) == node() do
      case Process.info(pid, :message_queue_len) do
        {:message_queue_len, _} = ok -> ok
        _ -> :unknown
      end
    else
      :unknown
    end
  end

  # No caller will ever consume a detached (returnImmediately) task's
  # stream, so a monitored-free drainer does, which fires :stream_done.
  defp maybe_wrap_stream(%{metadata: %{stream: _enum}} = task, :detached) do
    task = maybe_wrap_stream(task, {self(), nil})
    agent = self()
    callers = [agent | Process.get(:"$callers", [])]

    # Registered in `task_workers` (from = `:drainer`) so a cancel kills it
    # and an abnormal DOWN fails the task.
    # `async_nolink` starts and monitors atomically: a drainer that exits
    # before this process could call `Process.monitor/1` still yields its
    # real exit reason (`:normal`), never `:noproc`. Its `{ref, result}`
    # reply lands in the debug catch-all.
    try do
      %Task{ref: mref, pid: pid} =
        Task.Supervisor.async_nolink(
          AshA2A.Transport.Runtime.worker_supervisor(),
          fn -> run_drainer(agent, callers, task.metadata.stream) end
        )

      Process.put(
        @task_workers_key,
        Map.put(task_workers(), make_ref(), {mref, :drainer, task.id, pid})
      )
    catch
      :exit, reason ->
        _ = AshA2A.Transport.SafeError.internal(:internal_error, {:drainer_start_failed, reason})
        :ok
    end

    task
  end

  defp maybe_wrap_stream(%{metadata: %{stream: enum}} = task, {_pid, _ref}) do
    # One stable artifact id per stream, shared by the SSE chunk emitter
    # and the stream_done fold (v1.0 chunk reassembly keys on artifactId).
    artifact_id = AshA2A.Protocol.ID.generate("art")
    task = put_in(task.metadata[:stream_artifact_id], artifact_id)
    wrapped = AshA2A.Protocol.Agent.Runtime.wrap_stream(enum, self(), task.id, artifact_id)
    %{task | metadata: Map.put(task.metadata, :stream, wrapped)}
  end

  defp maybe_wrap_stream(task, _from), do: task

  # The drainer watches the agent: the agent does not trap exits, so a
  # supervisor `:shutdown` kills it without `terminate/2`. The drainer
  # monitors the agent and runs the stream in a linked runner; on the
  # agent's DOWN it exits, and the link takes the runner with it. A runner
  # crash propagates its reason through the link (abnormal exit -> the agent
  # fails the task); normal completion is signalled by message.
  @doc false
  @spec run_drainer(pid(), [pid()], Enumerable.t()) :: :ok
  def run_drainer(agent, callers, stream) do
    amref = Process.monitor(agent)
    me = self()
    done = make_ref()

    _runner =
      spawn_link(fn ->
        Process.put(:"$callers", callers)
        Stream.run(stream)
        send(me, {:ash_a2a_drainer_done, done})
      end)

    receive do
      {:ash_a2a_drainer_done, ^done} -> :ok
      {:DOWN, ^amref, :process, _pid, _reason} -> exit(:shutdown)
    end
  end

  defp build_card_ast(opts) do
    if Keyword.has_key?(opts, :name) do
      name = Keyword.fetch!(opts, :name)
      description = Keyword.get(opts, :description, "")
      version = Keyword.get(opts, :version, "0.1.0")
      skills = Keyword.get(opts, :skills, [])
      extra_opts = Keyword.get(opts, :opts, [])

      # Card fields beyond the base five (capabilities, supported_interfaces,
      # ...) may arrive as either literal values or escaped-AST fragments from
      # the `use` site; both are valid quote fragments, so merge them into a
      # single map-literal AST at compile time.
      extra_keys = [
        :capabilities,
        :default_input_modes,
        :default_output_modes,
        :supported_interfaces,
        :security_schemes,
        :security,
        :signatures
      ]

      base_pairs = [
        name: name,
        description: description,
        version: version,
        skills: skills,
        opts: extra_opts
      ]

      card_map_ast = {:%{}, [], base_pairs ++ Keyword.take(opts, extra_keys)}

      quote do
        @impl AshA2A.Protocol.Agent
        def agent_card do
          unquote(card_map_ast)
        end

        defoverridable agent_card: 0
      end
    else
      quote do
      end
    end
  end
end
