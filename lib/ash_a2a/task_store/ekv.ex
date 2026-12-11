# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.TaskStore.Ekv do
  @moduledoc """
  EKV-backed, on-disk `AshA2A.Protocol.TaskStore` for `AshA2A.Agent` agents.

  `AshA2A.Protocol.Agent` keeps every task in its own GenServer state; without an
  external store an agent crash or restart loses every task. `AshA2A.Protocol.Agent`
  already consults a configured `:task_store` on every write
  (`AshA2A.Protocol.Agent.State.put_task`) and falls back to it on every read miss
  (`AshA2A.Protocol.Agent.State.get_task`), so starting an agent with this store makes
  task state survive:

    * an agent process crash/restart (the store is a separate supervised
      `EKV` instance, not agent state), and
    * a BEAM/node restart against the same `:data_dir` (EKV persists to disk).

  ## Wiring

      children = [
        AshA2A.TaskStore.Ekv.child_spec(name: MyApp.Tasks, data_dir: "/var/lib/my_app/tasks"),
        {MyAgent, task_store: {AshA2A.TaskStore.Ekv, MyApp.Tasks}}
      ]

  `:data_dir` is required (fail closed): a default under the OS tmp dir
  would silently not survive a host reboot on some platforms, which is the
  exact durability claim this store exists to make. `:cluster_size`
  defaults to `1`; any other `EKV` option is passed through.

  ## Failure semantics

  EKV errors and exits are NOT swallowed. `AshA2A.Protocol.Agent.State.put_task`
  ignores a store's return value, so returning `{:error, _}` from `put/2`
  would let an agent acknowledge a task it never persisted. `put/2` therefore
  raises `AshA2A.TaskStore.Ekv.WriteError` on any non-`:ok` EKV result, and
  an unavailable EKV instance exits as EKV does -- either crashes the agent
  call, so the caller sees a failure instead of a non-durable success.

  ## At-rest redaction

  `put/2` strips `metadata["a2a.auth"]` (the verified credential) and the
  node-local `metadata[:stream]` before writing. The owner key
  (`"ash_a2a.owner"`) is persisted so ownership checks still hold after a
  restart; a continuation rebinds auth from the current call.

  ## Delete ordering

  `delete/2` removes the task first (CAS, bounded retries) and cascades its push
  configs only after the task is deleted or confirmed absent. A delete that
  exhausts its retries raises and leaves the surviving task's configs intact; a
  retry after a mid-cascade failure finds the task absent and finishes the
  cascade (idempotent). `set_push_config/2` re-reads the task after writing and
  removes the config it just wrote if the task is gone (best effort).

  ## Scope

  This store provides durable task *state*. It does not make in-flight
  dispatch work resumable (that is DurableServer continuity, GitHub issue #8)
  and does not change `AshA2A.Protocol.Agent`'s in-memory task map, which is still
  populated in parallel by the `a2a` dependency.
  """

  @behaviour AshA2A.Protocol.TaskStore

  defmodule WriteError do
    @moduledoc "Raised when EKV does not acknowledge a task write or delete."
    defexception [:operation, :task_id, :reason]

    @impl true
    def message(%{operation: op, task_id: id, reason: reason}),
      do: "AshA2A.TaskStore.Ekv #{op} of task #{inspect(id)} failed: #{inspect(reason)}"
  end

  @prefix "a2a_task/"
  @push_prefix "a2a_push/"
  @not_persisted ["a2a.auth", :stream]
  @max_cas_attempts 5

  @doc """
  Child spec for the `EKV` instance backing this store.

  Requires `:name` and `:data_dir`. Raises `ArgumentError` when either is
  missing.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    name =
      Keyword.get(opts, :name) || raise ArgumentError, "#{inspect(__MODULE__)} requires :name"

    data_dir =
      Keyword.get(opts, :data_dir) ||
        raise ArgumentError,
              "#{inspect(__MODULE__)} requires an explicit :data_dir (no tmp-dir default: " <>
                "a durable task store must name where it persists)"

    opts
    |> Keyword.put(:name, name)
    |> Keyword.put(:data_dir, data_dir)
    |> Keyword.put_new(:cluster_size, 1)
    |> EKV.child_spec()
  end

  @doc "The `{module, ref}` tuple to pass as an agent's `:task_store` option."
  @spec task_store(atom()) :: {module(), atom()}
  def task_store(name) when is_atom(name), do: {__MODULE__, name}

  @impl AshA2A.Protocol.TaskStore
  def get(name, task_id) when is_binary(task_id) do
    case EKV.get(name, key(task_id)) do
      %AshA2A.Protocol.Task{} = task -> {:ok, task}
      _other -> {:error, :not_found}
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def put(name, %AshA2A.Protocol.Task{id: task_id} = task) when is_binary(task_id) do
    do_put(name, key(task_id), task, @max_cas_attempts)
  end

  defp do_put(_name, _key, %AshA2A.Protocol.Task{id: task_id}, 0) do
    raise WriteError, operation: :put, task_id: task_id, reason: :conflict
  end

  defp do_put(name, key, %AshA2A.Protocol.Task{id: _task_id} = task, attempts) do
    # Stale write: a generation not strictly greater than the stored one is
    # refused with `{:error, :stale_generation}`. Uses EKV.lookup/2 + if_vsn: CAS so concurrent writers
    # cannot interleave between the generation check and the write.
    case EKV.lookup(name, key) do
      # Terminal-state immutability: refuse without writing.
      {%AshA2A.Protocol.Task{} = stored_task, _vsn} = found ->
        if AshA2A.Protocol.TaskStore.terminal_immutable?(stored_task, task) do
          {:error, :terminal_immutable}
        else
          do_put_found(name, key, task, found, attempts)
        end

      other ->
        do_put_found(name, key, task, other, attempts)
    end
  end

  defp do_put_found(name, key, task, found, attempts) do
    case found do
      # Strict generation: new must be > stored, otherwise refused as stale,
      # except a byte-identical rewrite, which is a no-op `:ok`.
      {%AshA2A.Protocol.Task{generation: stored} = stored_task, _vsn}
      when is_integer(stored) and is_integer(task.generation) and task.generation <= stored ->
        if stored_task == at_rest(task), do: :ok, else: {:error, :stale_generation}

      {_existing, vsn} ->
        put_cas(name, key, task, vsn, attempts)

      nil ->
        put_cas(name, key, task, nil, attempts)
    end
  end

  defp put_cas(name, key, %AshA2A.Protocol.Task{id: task_id} = task, vsn, attempts) do
    case EKV.put(name, key, at_rest(task), if_vsn: vsn) do
      :ok -> :ok
      {:ok, _new_vsn} -> :ok
      {:error, :conflict} -> do_put(name, key, task, attempts - 1)
      other -> raise WriteError, operation: :put, task_id: task_id, reason: other
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def delete(name, task_id) when is_binary(task_id) do
    # The task goes FIRST (CAS with retries). If that exhausts retries it
    # raises and the surviving task keeps its configs. Only once the task is
    # deleted or confirmed absent do the push configs cascade, so a retry after
    # a mid-cascade failure takes the absent branch and finishes the cascade.
    :ok = delete_task(name, key(task_id), task_id, @max_cas_attempts)
    drop_push_configs(name, task_id)
    :ok
  end

  defp delete_task(_name, _key, task_id, 0) do
    raise WriteError, operation: :delete, task_id: task_id, reason: :conflict
  end

  defp delete_task(name, key, task_id, attempts) do
    case EKV.lookup(name, key) do
      {_value, vsn} ->
        # Writes are CAS-managed (`if_vsn:`), so delete in CAS mode against the version read.
        # A conflict means the task survived a concurrent write: re-read and retry,
        # never report `:ok` for a task that is still stored.
        case EKV.delete(name, key, if_vsn: vsn) do
          :ok -> :ok
          {:ok, _} -> :ok
          {:error, :conflict} -> delete_task(name, key, task_id, attempts - 1)
          other -> raise WriteError, operation: :delete, task_id: task_id, reason: other
        end

      _absent ->
        :ok
    end
  end

  # Prefix scan alone is ambiguous when ids contain "/" (task "a" cfg "b/c" and
  # task "a/b" cfg "c" share the key "a/b/c"), so only entries whose stored
  # value belongs to this task are deleted.
  defp drop_push_configs(name, task_id) do
    name
    |> EKV.scan(@push_prefix <> task_id <> "/")
    |> Enum.filter(fn {_k, value, _vsn} ->
      match?(%AshA2A.Protocol.PushNotificationConfig{task_id: ^task_id}, value)
    end)
    |> Enum.each(fn {k, _value, _vsn} ->
      case EKV.delete(name, k) do
        :ok -> :ok
        {:ok, _} -> :ok
        other -> raise WriteError, operation: :delete, task_id: task_id, reason: other
      end
    end)
  end

  @impl AshA2A.Protocol.TaskStore
  def list(name, context_id) do
    {:ok, name |> all_tasks() |> Enum.filter(&(&1.context_id == context_id))}
  end

  @impl AshA2A.Protocol.TaskStore
  def list_all(name, opts \\ []) do
    name
    |> all_tasks()
    |> AshA2A.Protocol.Task.Filter.apply(AshA2A.Protocol.TaskStore.normalize_list_opts(opts))
  end

  # --- Push notification config callbacks (durable, own key prefix) ---

  @impl AshA2A.Protocol.TaskStore
  def set_push_config(name, %AshA2A.Protocol.PushNotificationConfig{} = config) do
    pkey = push_key(config.task_id, config.id)

    case EKV.put(name, pkey, config) do
      :ok ->
        # A concurrent delete may have removed the task between the caller's
        # check and this write; re-read and drop the just-written config so
        # orphans do not accumulate (best effort).
        #
        # The `{:ok, config}` return for an absent task is pinned by
        # test/ash_a2a_taskstore_audit2_test.exs ("leaves no orphan config") and
        # the callers match `{:ok, _}`; the callback allows `{:error, term()}`
        # but the established contract is ok-without-orphan, so it is kept. A
        # failed cleanup delete is NOT ignored: it raises `WriteError`, like
        # every other write failure of this store.
        case EKV.lookup(name, key(config.task_id)) do
          nil -> drop_orphan_config(name, pkey, config.task_id)
          _present -> :ok
        end

        {:ok, config}

      other ->
        raise WriteError, operation: :set_push_config, task_id: config.task_id, reason: other
    end
  end

  defp drop_orphan_config(name, pkey, task_id) do
    case EKV.delete(name, pkey) do
      :ok -> :ok
      {:ok, _} -> :ok
      other -> raise WriteError, operation: :set_push_config, task_id: task_id, reason: other
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def get_push_config(name, task_id, config_id) do
    case EKV.get(name, push_key(task_id, config_id)) do
      %AshA2A.Protocol.PushNotificationConfig{} = config -> {:ok, config}
      _other -> {:error, :not_found}
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def list_push_configs(name, task_id) do
    configs =
      name
      |> EKV.scan(@push_prefix <> task_id <> "/")
      |> Stream.map(fn {_key, value, _vsn} -> value end)
      |> Enum.filter(&match?(%AshA2A.Protocol.PushNotificationConfig{task_id: ^task_id}, &1))

    {:ok, configs}
  end

  @impl AshA2A.Protocol.TaskStore
  def delete_push_config(name, task_id, config_id) do
    case EKV.delete(name, push_key(task_id, config_id)) do
      :ok -> :ok
      other -> raise WriteError, operation: :delete_push_config, task_id: task_id, reason: other
    end
  end

  defp push_key(task_id, config_id), do: @push_prefix <> task_id <> "/" <> config_id

  defp all_tasks(name) do
    name
    |> EKV.scan(@prefix)
    |> Stream.map(fn {_key, value, _vsn} -> value end)
    |> Enum.filter(&match?(%AshA2A.Protocol.Task{}, &1))
  end

  defp key(task_id), do: @prefix <> task_id

  # Never persist the verified credential (`"a2a.auth"`, which can carry a
  # bearer token) or the node-local `:stream` enumerable. `AshA2A.Protocol.Agent` writes
  # a task to the store while it is still `:working`/`:input_required`, i.e.
  # before `AshA2A.Transport.Runtime` drops terminal auth, so without this a
  # killed agent would leave the caller's credential on disk indefinitely.
  # Safe to drop: a continuation rebinds `"a2a.auth"` from the *current*
  # call, and ownership is keyed on `"ash_a2a.owner"`, which is kept.
  defp at_rest(%AshA2A.Protocol.Task{metadata: metadata} = task) when is_map(metadata),
    do: %{task | metadata: Map.drop(metadata, @not_persisted)}

  defp at_rest(task), do: task
end
