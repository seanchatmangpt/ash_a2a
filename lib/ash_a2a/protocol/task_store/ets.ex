defmodule AshA2A.Protocol.TaskStore.ETS do
  @moduledoc """
  ETS-backed task store implementation.

  Uses a named ETS table for storage. The store reference is the table name atom.
  Suitable for single-node, concurrent access.

  Push notification configs are kept in a second table, `:"\#{name}_push"`,
  created alongside the first. They cannot share the task table: `list/2` and
  `list_all/2` scan every row and treat it as a task, so a config row would
  crash both.

  ## Usage

      {:ok, _pid} = AshA2A.Protocol.TaskStore.ETS.start_link(name: :my_tasks)
      :ok = AshA2A.Protocol.TaskStore.ETS.put(:my_tasks, task)
      {:ok, task} = AshA2A.Protocol.TaskStore.ETS.get(:my_tasks, "tsk-abc123")

  ## With an Agent

      MyAgent.start_link(task_store: {AshA2A.Protocol.TaskStore.ETS, :my_tasks})
  """

  use GenServer

  @behaviour AshA2A.Protocol.TaskStore

  # Bookkeeping rows live in the push table under keys that can never equal a
  # `{task_id, config_id}` pair match: atoms and `{:__seq__, id}` tuples.
  @meta_max :__max_tasks__
  @meta_seq :__seq__
  @seq_key :__task_seq__

  @default_max_tasks 100_000
  @max_push_configs 100

  @doc """
  Starts the ETS task store process which creates the underlying table.

  ## Options

  - `:name` — the table/process name (required)
  - `:max_tasks` — positive integer cap (default 100_000); when a new task would
    exceed it the oldest-inserted tasks (and their push configs) are evicted.
    Pass `:infinity` to opt out explicitly.

  Each task holds at most 100 push configs; a further new config id is refused
  with `{:error, :push_config_limit_exceeded}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start() | {:error, {:invalid_max_tasks, term()}}
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)

    case Keyword.get(opts, :max_tasks) do
      nil -> do_start(name, @default_max_tasks)
      :infinity -> do_start(name, nil)
      n when is_integer(n) and n > 0 -> do_start(name, n)
      other -> {:error, {:invalid_max_tasks, other}}
    end
  end

  defp do_start(name, max), do: GenServer.start_link(__MODULE__, {name, max}, name: name)

  @doc """
  Child spec with an id unique per store name, so several stores can live
  under one supervisor (the default `use GenServer` id is the module, which
  collides on the second store).
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :name)},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  @doc """
  Like `put/2` but reports a stale write: `{:ok, :written}` or `{:ok, :stale}`.

  `put/2` keeps returning plain `:ok` for a stale (older-generation) write so
  existing callers are unaffected; use this where the distinction matters.
  """
  @spec put_checked(atom(), AshA2A.Protocol.Task.t()) ::
          {:ok, :written | :stale} | {:error, term()}
  def put_checked(table, %AshA2A.Protocol.Task{} = task), do: do_put(table, task)

  @impl AshA2A.Protocol.TaskStore
  def get(table, task_id) do
    case :ets.lookup(table, task_id) do
      [{^task_id, %AshA2A.Protocol.Task{} = task}] -> {:ok, task}
      # A missing row, or one that is not a task (a corrupted term), is not found.
      _ -> {:error, :not_found}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @impl AshA2A.Protocol.TaskStore
  def put(table, %AshA2A.Protocol.Task{} = task) do
    with {:ok, _outcome} <- do_put(table, task), do: :ok
  end

  # Every write is atomic: creation via `insert_new` (tracked), replacement
  # via `select_replace`, which only touches an existing row and, for integer
  # generations, only when the stored generation is <= the new one. The result
  # is the true outcome of the conditional write: `:written` or `:stale`.
  #
  # Resurrection caveat: a write for an ABSENT id (never stored, deleted, or
  # evicted) is a create and succeeds as `:written`, because the store keeps
  # no tombstones. Callers holding a task they may have deleted must not
  # re-put it after a delete.
  defp do_put(table, %AshA2A.Protocol.Task{} = task) do
    case :ets.lookup(table, task.id) do
      [] ->
        if :ets.insert_new(table, {task.id, task}) do
          track_and_evict(table, task.id)
          {:ok, :written}
        else
          do_put(table, task)
        end

      [{_, existing}] when not is_nil(existing) and is_struct(existing, AshA2A.Protocol.Task) ->
        if AshA2A.Protocol.TaskStore.terminal_immutable?(existing, task) do
          {:error, :terminal_immutable}
        else
          replace_existing(table, task)
        end

      [_existing] ->
        replace_existing(table, task)
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp replace_existing(table, task) do
    case replace(table, task) do
      1 -> {:ok, :written}
      # Row still present: the generation guard refused the write.
      _ -> if :ets.member(table, task.id), do: {:ok, :stale}, else: do_put(table, task)
    end
  end

  defp replace(table, %AshA2A.Protocol.Task{id: id, generation: gen} = task)
       when is_integer(gen) do
    spec = [
      {{id, %{__struct__: AshA2A.Protocol.Task, generation: :"$1"}},
       [{:is_integer, :"$1"}, {:"=<", :"$1", gen}], [{:const, {id, task}}]}
    ]

    case :ets.select_replace(table, spec) do
      1 -> 1
      _ -> replace_non_integer_stored(table, task)
    end
  end

  # A nil-generation write never overwrites a row carrying an integer
  # generation: it replaces only a row with no integer generation.
  defp replace(table, %AshA2A.Protocol.Task{} = task),
    do: replace_non_integer_stored(table, task)

  # Replace only when the stored row has no integer generation (nil, corrupt
  # or legacy row).
  defp replace_non_integer_stored(table, %AshA2A.Protocol.Task{id: id} = task) do
    spec = [
      {{id, :"$1"},
       [
         {:orelse, {:not, {:is_map, :"$1"}},
          {:not, {:is_integer, {:map_get, :generation, :"$1"}}}}
       ], [{:const, {id, task}}]}
    ]

    :ets.select_replace(table, spec)
  end

  @impl AshA2A.Protocol.TaskStore
  def delete(table, task_id) do
    :ets.delete(table, task_id)
    drop_task_metadata(table, task_id)
    :ok
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @impl AshA2A.Protocol.TaskStore
  def list(table, context_id) do
    {:ok, snapshot(table, fn task -> task.context_id == context_id end)}
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @impl AshA2A.Protocol.TaskStore
  def list_all(table, opts \\ []) do
    # Only the ETS traversal is guarded; a Filter.apply ArgumentError is a
    # real bug and must not be masked as :unavailable.
    case safe_all_tasks(table) do
      {:ok, tasks} ->
        AshA2A.Protocol.Task.Filter.apply(tasks, AshA2A.Protocol.TaskStore.normalize_list_opts(opts))
      {:error, _} = error -> error
    end
  end

  defp safe_all_tasks(table) do
    {:ok, all_tasks(table)}
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  # --- Push notification config callbacks ---

  @impl AshA2A.Protocol.TaskStore
  def set_push_config(table, %AshA2A.Protocol.PushNotificationConfig{} = config) do
    push = push_table(table)

    key = {config.task_id, config.id}

    cond do
      not :ets.member(table, config.task_id) ->
        {:error, :not_found}

      # Existing config id: overwrite never grows the count.
      :ets.member(push, key) ->
        :ets.insert(push, {key, config})
        finish_push_config(table, push, key, config)

      # New id: claim the slot with `insert_new`, then verify the count and roll
      # back when over the cap. Concurrent claimers can only over-refuse (both
      # roll back), never leave more than the cap persisted.
      true ->
        if :ets.insert_new(push, {key, config}) do
          if :ets.select_count(push, [{{{config.task_id, :_}, :_}, [], [true]}]) >
               @max_push_configs do
            :ets.delete(push, key)
            {:error, :push_config_limit_exceeded}
          else
            finish_push_config(table, push, key, config)
          end
        else
          # Lost an insert race for the same id: treat as overwrite.
          :ets.insert(push, {key, config})
          finish_push_config(table, push, key, config)
        end
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  # Task deleted between the checks and the insert: do not leave an orphan.
  defp finish_push_config(table, push, key, config) do
    if :ets.member(table, config.task_id) do
      {:ok, config}
    else
      :ets.delete(push, key)
      {:error, :not_found}
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def get_push_config(table, task_id, config_id) do
    key = {task_id, config_id}

    case :ets.lookup(push_table(table), key) do
      [{^key, config}] -> {:ok, config}
      [] -> {:error, :not_found}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @impl AshA2A.Protocol.TaskStore
  def list_push_configs(table, task_id) do
    configs =
      push_table(table)
      |> :ets.match_object({{task_id, :_}, :_})
      |> Enum.map(fn {_key, config} -> config end)

    {:ok, configs}
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @impl AshA2A.Protocol.TaskStore
  def delete_push_config(table, task_id, config_id) do
    :ets.delete(push_table(table), {task_id, config_id})
    :ok
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  # --- GenServer callbacks ---

  @impl GenServer
  def init({name, max_tasks}) do
    # Public tables are written by many agent/transport processes directly,
    # so enable write_concurrency alongside read_concurrency.
    opts = [:named_table, :public, :set, read_concurrency: true, write_concurrency: true]
    table = :ets.new(name, opts)
    push = :ets.new(push_table(name), opts)
    # Insertion order index: seq => task_id, ordered so the oldest is O(log n).
    :ets.new(seq_table(name), [:named_table, :public, :ordered_set])
    :ets.insert(push, {@meta_max, max_tasks})
    :ets.insert(push, {@meta_seq, 0})
    {:ok, table}
  end

  # Tables stay `:public`: agent and transport processes write through the
  # module functions directly (no store-process hop), and existing callers
  # rely on that. Serializing writes through the owner is a behaviour change
  # deliberately not made here.

  # Traverses the table with it fixed so concurrent public writers cannot make
  # the fold skip or revisit rows; results are de-duplicated by task id.
  defp all_tasks(table), do: snapshot(table, fn _task -> true end)

  defp snapshot(table, keep?) do
    :ets.safe_fixtable(table, true)

    try do
      :ets.foldl(
        fn
          {id, %AshA2A.Protocol.Task{} = task}, acc ->
            if keep?.(task), do: Map.put(acc, id, task), else: acc

          _other, acc ->
            acc
        end,
        %{},
        table
      )
      |> Map.values()
    after
      try do
        :ets.safe_fixtable(table, false)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  # Records insertion order for new task ids and, when `:max_tasks` is set,
  # evicts the oldest tasks (with their push configs) beyond the cap.
  #
  # Eviction pops the oldest seq entries (`first` + atomic `take`, O(log n)
  # each) until the task table is within the cap. Concurrent creators each
  # evict until under the cap, so any transient overshoot is bounded by the
  # number of in-flight creators and is gone when they return.
  defp track_and_evict(table, task_id) do
    meta = push_table(table)
    seqs = seq_table(table)
    seq = :ets.update_counter(meta, @meta_seq, 1)
    :ets.insert(seqs, {seq, task_id})
    :ets.insert(meta, {{@seq_key, task_id}, seq})

    # Task deleted between insert_new and tracking: do not leave tracking rows.
    unless :ets.member(table, task_id), do: drop_task_metadata(table, task_id)

    case :ets.lookup(meta, @meta_max) do
      [{_, max}] when is_integer(max) and max > 0 -> evict_over(table, seqs, max, task_id)
      _ -> :ok
    end
  end

  defp evict_over(table, seqs, max, keep_id) do
    if :ets.info(table, :size) > max do
      case oldest_terminal(table, keep_id) do
        {id, seq} ->
          # Terminal tasks (completed/failed/canceled/rejected) go first.
          :ets.take(seqs, seq)
          :ets.delete(table, id)
          drop_task_metadata(table, id, seq)
          evict_over(table, seqs, max, keep_id)

        nil ->
          evict_oldest(table, seqs, max, keep_id)
      end
    else
      :ok
    end
  end

  # Oldest-inserted terminal task other than `keep_id`, as `{id, seq}`, or nil.
  # One select over the task table (O(n)), only while over the cap.
  defp oldest_terminal(table, keep_id) do
    meta = push_table(table)

    spec = [
      {{:"$1", %{status: %{state: :"$2"}}},
       [
         {:"=/=", :"$1", {:const, keep_id}},
         {:orelse, {:"=:=", :"$2", :completed}, {:"=:=", :"$2", :failed},
          {:"=:=", :"$2", :canceled}, {:"=:=", :"$2", :rejected}}
       ], [:"$1"]}
    ]

    table
    |> :ets.select(spec)
    |> Enum.flat_map(fn id ->
      case :ets.lookup(meta, {@seq_key, id}) do
        [{_, seq}] -> [{id, seq}]
        [] -> []
      end
    end)
    |> case do
      [] -> nil
      pairs -> Enum.min_by(pairs, fn {_id, seq} -> seq end)
    end
  end

  defp evict_oldest(table, seqs, max, keep_id) do
    if :ets.info(table, :size) > max do
      case :ets.first(seqs) do
        :"$end_of_table" ->
          :ok

        seq ->
          case :ets.take(seqs, seq) do
            [{^seq, ^keep_id}] ->
              # Newest row is the only one left to evict: re-add and stop.
              :ets.insert(seqs, {seq, keep_id})
              :ok

            [{^seq, id}] ->
              # A ghost entry (task already gone) just drops; a live one is evicted.
              :ets.delete(table, id)
              drop_task_metadata(table, id, seq)
              evict_over(table, seqs, max, keep_id)

            [] ->
              evict_over(table, seqs, max, keep_id)
          end
      end
    else
      :ok
    end
  end

  defp drop_task_metadata(table, task_id, known_seq \\ nil) do
    meta = push_table(table)
    :ets.match_delete(meta, {{task_id, :_}, :_})

    case :ets.take(meta, {@seq_key, task_id}) do
      [{_, seq}] -> :ets.delete(seq_table(table), seq)
      [] -> if known_seq, do: :ets.delete(seq_table(table), known_seq)
    end

    :ok
  end

  defp push_table(name), do: :"#{name}_push"
  defp seq_table(name), do: :"#{name}_seq"
end
