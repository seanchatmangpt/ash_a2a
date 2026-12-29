# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Protocol.Agent.State do
  @moduledoc false

  @type push_key :: {String.t(), String.t()}

  @type t :: %__MODULE__{
          module: module(),
          tasks: %{String.t() => AshA2A.Protocol.Task.t()},
          contexts: %{String.t() => [String.t()]},
          push_configs: %{push_key() => AshA2A.Protocol.PushNotificationConfig.t()},
          task_store: {module(), AshA2A.Protocol.TaskStore.ref()} | nil,
          push_sender: {module(), keyword()} | nil,
          subscribers: %{String.t() => [{pid(), reference()}]},
          subscriber_max: %{reference() => non_neg_integer()},
          runtime: map()
        }

  defstruct module: nil,
            tasks: %{},
            contexts: %{},
            push_configs: %{},
            task_store: nil,
            push_sender: nil,
            subscribers: %{},
            # monitor ref => per-subscribe mailbox bound override
            subscriber_max: %{},
            # Transport.Runtime bookkeeping (message-only tasks, accepted output
            # modes, effective retention limit, rate buckets), owned by that module.
            runtime: %{}

  @doc """
  Registers `pid` as a subscriber to `task_id`, monitoring it.

  The monitor is the whole cleanup story: a subscriber is an SSE connection
  process, and when the client disconnects that process dies and takes its
  registration with it.
  """
  @spec add_subscriber(t(), String.t(), pid(), keyword()) :: t()
  def add_subscriber(state, task_id, pid, opts \\ []) do
    entries = Map.get(state.subscribers, task_id, [])

    if Enum.any?(entries, fn {p, _} -> p == pid end) do
      state
    else
      do_add_subscriber(state, task_id, pid, opts, entries)
    end
  end

  defp do_add_subscriber(state, task_id, pid, opts, entries) do
    ref = Process.monitor(pid)

    limits =
      case Keyword.get(opts, :max_queue) do
        n when is_integer(n) and n >= 0 -> Map.put(state.subscriber_max, ref, n)
        _ -> state.subscriber_max
      end

    %{
      state
      | subscribers: Map.put(state.subscribers, task_id, [{pid, ref} | entries]),
        subscriber_max: limits
    }
  end

  @doc """
  Whether `pid` lives on another node (its mailbox length is unreadable).
  """
  @spec remote_pid?(pid()) :: boolean()
  def remote_pid?(pid) when is_pid(pid), do: node(pid) != node()

  @doc """
  `config :ash_a2a, :max_remote_subscribers` (default 64).
  """
  @spec max_remote_subscribers() :: non_neg_integer()
  def max_remote_subscribers do
    case Application.get_env(:ash_a2a, :max_remote_subscribers, 64) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 64
    end
  end

  @doc """
  Admission for a new subscriber of `task_id`. A local pid (per `is_remote`)
  is always admitted; a remote one is refused with `:too_many_subscribers`
  once `max` remote subscribers are already registered for the task.
  Remote mailboxes are not bounded by queue length, so this count is their
  only bound.
  """
  @spec subscriber_admission(t(), String.t(), pid(), non_neg_integer(), (pid() -> boolean())) ::
          :ok | {:error, :too_many_subscribers}
  def subscriber_admission(state, task_id, pid, max, is_remote) do
    entries = Map.get(state.subscribers, task_id, [])

    cond do
      not is_remote.(pid) ->
        :ok

      Enum.any?(entries, fn {p, _} -> p == pid end) ->
        :ok

      Enum.count(entries, fn {p, _} -> is_remote.(p) end) >= max ->
        {:error, :too_many_subscribers}

      true ->
        :ok
    end
  end

  @doc """
  The `{pid, ref}` subscriber entries of `task_id`.
  """
  @spec subscriber_entries(t(), String.t()) :: [{pid(), reference()}]
  def subscriber_entries(state, task_id), do: Map.get(state.subscribers, task_id, [])

  @doc """
  The mailbox bound for the subscriber under `ref`: its per-subscribe
  `:max_queue` override, else `config :ash_a2a, :subscriber_max_queue`
  (default 1000).
  """
  @spec subscriber_limit(t(), reference()) :: non_neg_integer()
  def subscriber_limit(state, ref) do
    case Map.fetch(state.subscriber_max, ref) do
      {:ok, n} ->
        n

      :error ->
        case Application.get_env(:ash_a2a, :subscriber_max_queue, 1000) do
          n when is_integer(n) and n >= 0 -> n
          _ -> 1000
        end
    end
  end

  @doc """
  Removes the subscriber under `ref` and demonitors it (used on overflow,
  where no DOWN is coming).
  """
  @spec evict_subscriber(t(), reference()) :: t()
  def evict_subscriber(state, ref) do
    Process.demonitor(ref, [:flush])
    drop_subscriber(state, ref)
  end

  @doc """
  Removes the subscriber registered under `ref`, wherever it is registered.
  """
  @spec drop_subscriber(t(), reference()) :: t()
  def drop_subscriber(state, ref) do
    subscribers =
      state.subscribers
      |> Enum.map(fn {task_id, entries} ->
        {task_id, Enum.reject(entries, fn {_pid, entry_ref} -> entry_ref == ref end)}
      end)
      |> Enum.reject(fn {_task_id, entries} -> entries == [] end)
      |> Map.new()

    %{state | subscribers: subscribers, subscriber_max: Map.delete(state.subscriber_max, ref)}
  end

  @doc """
  Drops every subscriber of `task_id`, demonitoring each.

  Used once a task is terminal: the stream is over, so the registrations
  would otherwise linger until each connection happened to close.
  """
  @spec drop_subscribers(t(), String.t()) :: t()
  def drop_subscribers(state, task_id) do
    refs =
      for {_pid, ref} <- Map.get(state.subscribers, task_id, []) do
        Process.demonitor(ref, [:flush])
        ref
      end

    %{
      state
      | subscribers: Map.delete(state.subscribers, task_id),
        subscriber_max: Map.drop(state.subscriber_max, refs)
    }
  end

  @doc """
  The pids subscribed to `task_id`.
  """
  @spec subscribers_for(t(), String.t()) :: [pid()]
  def subscribers_for(state, task_id) do
    for {pid, _ref} <- Map.get(state.subscribers, task_id, []), do: pid
  end

  @doc """
  Transitions a task to a new state, updating the status.
  """
  @spec transition(
          AshA2A.Protocol.Task.t(),
          AshA2A.Protocol.Task.Status.state(),
          AshA2A.Protocol.Message.t() | nil
        ) ::
          AshA2A.Protocol.Task.t()
  def transition(task, new_state, message \\ nil) do
    old_state = if task.status, do: task.status.state

    case AshA2A.TaskLifecycle.check_transition(old_state, new_state) do
      :ok -> do_transition(task, old_state, new_state, message)
      {:error, reason} -> refuse_transition(task, old_state, new_state, reason)
    end
  end

  # A terminal task is never moved to a different state: the refusal leaves
  # the task untouched and is observable on telemetry.
  defp refuse_transition(task, old_state, new_state, reason) do
    :telemetry.execute(
      [:a2a, :task, :transition_refused],
      %{system_time: System.system_time()},
      %{task_id: task.id, from: old_state, to: new_state, reason: reason}
    )

    task
  end

  defp do_transition(task, old_state, new_state, message) do
    task =
      AshA2A.Protocol.Task.Generation.append_status(
        task,
        AshA2A.Protocol.Task.Status.new(new_state, message)
      )

    :telemetry.execute(
      [:a2a, :task, :transition],
      %{system_time: System.system_time()},
      %{
        task_id: task.id,
        context_id: task.context_id,
        from: old_state,
        to: new_state
      }
    )

    task
  end

  @doc """
  Stores a task in the internal state map and optionally in the external store.

  Delegates to `put_task_checked/2`; when the store write fails the state is
  returned unchanged (memory is not updated).
  """
  @spec put_task(t(), AshA2A.Protocol.Task.t()) :: t()
  def put_task(state, task) do
    case put_task_checked(state, task) do
      {:ok, state} ->
        state

      {:error, _reason} ->
        # Unpersisted tasks are never acknowledged in memory (same law as
        # `put_task_checked/2`); the failure is on telemetry `put_failed`.
        state
    end
  end

  @doc """
  Like `put_task/2`, but checks the store's return. A store `{:error, _}`
  (or a raising store such as `AshA2A.TaskStore.Ekv`) yields
  `{:error, {:store_write_failed, reason}}` and the in-memory map is NOT
  updated, so an unpersisted task is never acknowledged.
  """
  @spec put_task_checked(t(), AshA2A.Protocol.Task.t()) :: {:ok, t()} | {:error, term()}
  def put_task_checked(state, task) do
    existing = Map.get(state.tasks, task.id)

    cond do
      AshA2A.Protocol.TaskStore.terminal_immutable?(existing, task) ->
        put_failed(task.id, :terminal_immutable)

      stale_in_memory?(state, existing, task) ->
        put_failed(task.id, :stale_generation)

      true ->
        do_put_task_checked(state, task)
    end
  end

  # When no external TaskStore is configured, enforce the same strict-generation
  # contract on `state.tasks` so stale concurrent worker completions cannot
  # overwrite newer non-terminal task state (allowing idempotent rewrites).
  defp stale_in_memory?(%{task_store: nil}, existing, task)
       when not is_nil(existing) and existing != task do
    AshA2A.Protocol.Task.Generation.generation_of(task) <=
      AshA2A.Protocol.Task.Generation.generation_of(existing)
  end

  defp stale_in_memory?(_state, _existing, _task), do: false

  defp do_put_task_checked(state, task) do
    journal = AshA2A.Protocol.EventJournal.configured()

    with {:ok, previous} <- previous_task(journal, state, task.id),
         :ok <- persist_task(state, task) do
      journal_task(journal, previous, task)
      {:ok, %{state | tasks: Map.put(state.tasks, task.id, task)}}
    else
      {:error, reason} ->
        put_failed(task.id, reason)
    end
  end

  defp persist_task(%{task_store: {mod, ref}}, task), do: safe_store_put(mod, ref, task)
  defp persist_task(_state, _task), do: :ok

  defp put_failed(task_id, reason) do
    :telemetry.execute([:a2a, :task_store, :put_failed], %{count: 1}, %{
      task_id: task_id,
      reason: reason
    })

    {:error, {:store_write_failed, reason}}
  end

  # Every task write passes through `put_task_checked/2`, so this is the one
  # place task events reach the configured `AshA2A.Protocol.EventJournal`
  # (subscribed or not). `record_task/3` never raises and never fails the write.
  defp journal_task(nil, _previous, _task), do: :ok

  defp journal_task(journal, previous, task),
    do: AshA2A.Protocol.EventJournal.record_task(journal, previous, task)

  # The task as last journaled: the in-memory copy, else (fresh agent, second
  # node) the stored one, else `nil` for a new task. Store read failures are
  # surfaced explicitly instead of collapsing to `nil`.
  defp previous_task(nil, _state, _task_id), do: {:ok, nil}

  defp previous_task(_journal, state, task_id) do
    case get_task(state, task_id) do
      {:ok, previous} -> {:ok, previous}
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, {:previous_task_failed, reason}}
    end
  end

  # Protected store call shared by every non-put store access: a raise/throw/
  # exit becomes `{:store_failed, typed_internal_error}` (opaque ref; the raw
  # term is logged server-side only), never an agent crash.
  defp guarded_store(fun) do
    fun.()
  rescue
    error -> {:store_failed, store_error({:raised, Exception.message(error)})}
  catch
    kind, value -> {:store_failed, store_error({kind, value})}
  end

  defp store_error(reason),
    do: AshA2A.Transport.SafeError.internal(:internal_error, {:task_store_failed, reason})

  defp unwrap_store(result) do
    case result do
      {:store_failed, error} -> {:error, error}
      other -> other
    end
  end

  defp safe_store_put(mod, ref, task) do
    case mod.put(ref, task) do
      :ok -> :ok
      {:error, _} = error -> error
      other -> {:error, {:unexpected_return, other}}
    end
  rescue
    error -> {:error, {:raised, Exception.message(error)}}
  catch
    kind, value -> {:error, {kind, value}}
  end

  @doc """
  Retrieves a task, checking the external store first if configured.
  """
  @spec get_task(t(), String.t()) ::
          {:ok, AshA2A.Protocol.Task.t()} | {:error, :not_found | :unavailable | map()}
  def get_task(%{task_store: {mod, ref}} = state, task_id) do
    case Map.fetch(state.tasks, task_id) do
      {:ok, task} ->
        {:ok, task}

      :error ->
        case guarded_store(fn -> mod.get(ref, task_id) end) do
          {:ok, _} = ok -> ok
          {:error, :unavailable} = err -> err
          {:store_failed, error} -> {:error, error}
          _ -> {:error, :not_found}
        end
    end
  end

  def get_task(state, task_id) do
    case Map.fetch(state.tasks, task_id) do
      {:ok, task} -> {:ok, task}
      :error -> {:error, :not_found}
    end
  end

  @doc """
  Tracks a task under its context_id.
  """
  @spec track_context(t(), AshA2A.Protocol.Task.t()) :: t()
  def track_context(state, %{context_id: nil}), do: state

  def track_context(state, %{context_id: ctx_id, id: task_id}) do
    # dual-safe Map.update (absent key stores default unmodified)
    contexts =
      case Map.fetch(state.contexts, ctx_id) do
        :error -> Map.put(state.contexts, ctx_id, [task_id])
        {:ok, prior} -> Map.put(state.contexts, ctx_id, [task_id | prior])
      end

    %{state | contexts: contexts}
  end

  @doc """
  Lists tasks with filtering/pagination. Delegates to external store if
  it supports `list_all/2`, otherwise uses the in-memory task map.
  """
  @spec list_tasks(t(), map()) :: {:ok, map()} | {:error, term()}
  def list_tasks(%{task_store: {mod, ref}} = state, params) do
    if exports?(mod, :list_all, 2) do
      unwrap_store(guarded_store(fn -> mod.list_all(ref, params_to_list_opts(params)) end))
    else
      list_from_memory(state, params)
    end
  end

  def list_tasks(state, params) do
    list_from_memory(state, params)
  end

  @doc """
  Lists tasks in exactly `status`, following store page tokens, bounded by
  `:max_pages` (default 10) pages of `:page_size` (default 100).

  Reads only; a store failure yields what was collected so far. Used by the
  restart reconcile sweep, so it never mutates while paging.
  """
  @spec list_by_status(t(), atom(), keyword()) :: [AshA2A.Protocol.Task.t()]
  def list_by_status(state, status, opts \\ []) do
    {tasks, _issue} = list_by_status_checked(state, status, opts)
    tasks
  end

  @doc """
  Like `list_by_status/3`, but also reports why the listing may be partial:
  `{tasks, issue}` where `issue` is `nil` (complete), `:page_error` (a page
  read failed) or `:truncated` (the page cap was hit with more pages left).
  """
  @spec list_by_status_checked(t(), atom(), keyword()) ::
          {[AshA2A.Protocol.Task.t()], nil | :page_error | :truncated}
  def list_by_status_checked(state, status, opts \\ []) do
    max_pages = Keyword.get(opts, :max_pages, 10)
    page_size = Keyword.get(opts, :page_size, 100)
    collect_pages(state, status, page_size, nil, max_pages, [])
  end

  @doc """
  Writes `task` only if the stored copy still matches `expected` (same
  generation and not terminal), re-reading the store immediately before the
  write. Returns `{:error, :stale}` when a concurrent writer (for example a
  completion landing on a shared store) moved the task. Not atomic across
  nodes: the store behaviour has no compare-and-set, so this narrows the
  window to the re-read-to-put gap instead of the whole sweep.
  """
  @spec put_task_if_current(t(), AshA2A.Protocol.Task.t(), AshA2A.Protocol.Task.t()) ::
          {:ok, t()} | {:error, term()}
  def put_task_if_current(state, expected, task) do
    fresh =
      case state.task_store do
        {mod, ref} ->
          guarded_store(fn -> mod.get(ref, expected.id) end)

        _ ->
          case Map.fetch(state.tasks, expected.id) do
            {:ok, _} = ok -> ok
            :error -> {:error, :not_found}
          end
      end

    case fresh do
      {:ok, current} ->
        if AshA2A.Protocol.Task.terminal?(current) or
             AshA2A.Protocol.Task.Generation.generation_of(current) !=
               AshA2A.Protocol.Task.Generation.generation_of(expected) do
          {:error, :stale}
        else
          put_task_checked(state, task)
        end

      {:store_failed, error} ->
        {:error, error}

      {:error, :not_found} ->
        {:error, :stale}

      {:error, reason} ->
        {:error, store_error({:get_failed, reason})}

      other ->
        {:error, store_error({:unexpected_get_return, other})}
    end
  end

  defp collect_pages(_state, _status, _size, token, pages_left, acc) when pages_left <= 0,
    do: {Enum.reverse(acc), if(is_binary(token) and token != "", do: :truncated)}

  defp collect_pages(state, status, size, token, pages_left, acc) do
    list_opts = [status: status, page_size: size, page_token: token]

    result =
      case state.task_store do
        {mod, ref} ->
          if exports?(mod, :list_all, 2) do
            unwrap_store(guarded_store(fn -> mod.list_all(ref, list_opts) end))
          else
            AshA2A.Protocol.Task.Filter.apply(Map.values(state.tasks), list_opts)
          end

        _ ->
          AshA2A.Protocol.Task.Filter.apply(Map.values(state.tasks), list_opts)
      end

    case result do
      {:ok, %{tasks: tasks, next_page_token: next}} ->
        acc = Enum.reverse(tasks, acc)

        if is_binary(next) and next != "" do
          collect_pages(state, status, size, next, pages_left - 1, acc)
        else
          {Enum.reverse(acc), nil}
        end

      _ ->
        {Enum.reverse(acc), :page_error}
    end
  end

  @doc """
  Stores a push notification config.

  When the store does not implement the push callbacks, configs live in the
  agent's in-memory map and are NOT durable (lost on agent restart); that
  fallback is typed on telemetry `[:a2a, :push_config, :volatile]`.

  Uses the external store when it implements the push callbacks, the in-memory
  map otherwise — one or the other, never both. A store may be shared between
  agents, so caching configs alongside it would let one agent's stale copy
  shadow another's delete and keep a removed webhook alive.
  """
  @spec put_push_config(t(), AshA2A.Protocol.PushNotificationConfig.t()) ::
          {t(), {:ok, AshA2A.Protocol.PushNotificationConfig.t()} | {:error, term()}}
  def put_push_config(%{task_store: {mod, ref}} = state, config) do
    if exports?(mod, :set_push_config, 2) do
      {state, unwrap_store(guarded_store(fn -> mod.set_push_config(ref, config) end))}
    else
      put_push_config_in_memory(state, config)
    end
  end

  def put_push_config(state, config), do: put_push_config_in_memory(state, config)

  @doc """
  Retrieves a push notification config by task ID and config ID.
  """
  @spec get_push_config(t(), String.t(), String.t()) ::
          {:ok, AshA2A.Protocol.PushNotificationConfig.t()} | {:error, :not_found}
  def get_push_config(%{task_store: {mod, ref}} = state, task_id, config_id) do
    if exports?(mod, :get_push_config, 3) do
      unwrap_store(guarded_store(fn -> mod.get_push_config(ref, task_id, config_id) end))
    else
      get_push_config_in_memory(state, task_id, config_id)
    end
  end

  def get_push_config(state, task_id, config_id) do
    get_push_config_in_memory(state, task_id, config_id)
  end

  @doc """
  Lists every push notification config registered for a task.
  """
  @spec list_push_configs(t(), String.t()) :: {:ok, [AshA2A.Protocol.PushNotificationConfig.t()]}
  def list_push_configs(%{task_store: {mod, ref}} = state, task_id) do
    if exports?(mod, :list_push_configs, 2) do
      unwrap_store(guarded_store(fn -> mod.list_push_configs(ref, task_id) end))
    else
      list_push_configs_in_memory(state, task_id)
    end
  end

  def list_push_configs(state, task_id), do: list_push_configs_in_memory(state, task_id)

  @doc """
  Deletes a push notification config. Idempotent.

  A store that cannot delete raises (`AshA2A.TaskStore.Ekv.WriteError`); the
  raise propagates rather than being reported as `:ok`.
  """
  @spec delete_push_config(t(), String.t(), String.t()) :: {t(), :ok | {:error, term()}}
  def delete_push_config(%{task_store: {mod, ref}} = state, task_id, config_id) do
    if exports?(mod, :delete_push_config, 3) do
      {state,
       unwrap_store(guarded_store(fn -> mod.delete_push_config(ref, task_id, config_id) end))}
    else
      delete_push_config_in_memory(state, task_id, config_id)
    end
  end

  def delete_push_config(state, task_id, config_id) do
    delete_push_config_in_memory(state, task_id, config_id)
  end

  defp put_push_config_in_memory(state, config) do
    :telemetry.execute([:a2a, :push_config, :volatile], %{count: 1}, %{
      task_id: config.task_id,
      config_id: config.id
    })

    key = {config.task_id, config.id}
    {%{state | push_configs: Map.put(state.push_configs, key, config)}, {:ok, config}}
  end

  defp get_push_config_in_memory(state, task_id, config_id) do
    case Map.fetch(state.push_configs, {task_id, config_id}) do
      {:ok, config} -> {:ok, config}
      :error -> {:error, :not_found}
    end
  end

  defp list_push_configs_in_memory(state, task_id) do
    configs =
      state.push_configs
      |> Enum.filter(fn {{tid, _config_id}, _config} -> tid == task_id end)
      |> Enum.map(fn {_key, config} -> config end)

    {:ok, configs}
  end

  defp delete_push_config_in_memory(state, task_id, config_id) do
    {%{state | push_configs: Map.delete(state.push_configs, {task_id, config_id})}, :ok}
  end

  # See the note on `AshA2A.Protocol.JSONRPC.exports?/3`: an unloaded store module would
  # otherwise read as one that implements no optional callbacks.
  defp exports?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  defp list_from_memory(state, params) do
    state.tasks
    |> Map.values()
    |> AshA2A.Protocol.Task.Filter.apply(params_to_list_opts(params))
  end

  defp decode_state(str) do
    case AshA2A.Protocol.JSON.decode_state(str) do
      # TASK_STATE_UNSPECIFIED (proto zero value) means "no status filter".
      {:ok, :unknown} -> nil
      {:ok, atom} -> atom
      {:error, _} -> nil
    end
  end

  defp list_history_length(params) do
    case AshA2A.Protocol.JSONRPC.Request.history_length(params) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp parse_datetime(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil

  defp params_to_list_opts(params) do
    status_atom =
      case params["status"] do
        nil -> nil
        s -> decode_state(s)
      end

    timestamp_after =
      case params["statusTimestampAfter"] do
        nil -> nil
        s -> parse_datetime(s)
      end

    [
      context_id: params["contextId"],
      status: status_atom,
      status_timestamp_after: timestamp_after,
      page_size: params["pageSize"] || 50,
      page_token: params["pageToken"],
      # ListTasksRequest.history_length: unset keeps the default (0 = clear
      # history); N keeps the last N entries per returned task.
      history_length: list_history_length(params),
      # v1.1 ListTasksRequest.timeline_length: unset keeps the whole timeline.
      timeline_length:
        case params["timelineLength"] do
          n when is_integer(n) and n >= 0 -> n
          _ -> nil
        end,
      include_artifacts: params["includeArtifacts"] in [true, "true"]
    ]
  end
end
