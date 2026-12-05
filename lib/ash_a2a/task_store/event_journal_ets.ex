# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.TaskStore.EventJournalEts do
  @moduledoc """
  In-memory `AshA2A.Protocol.EventJournal` backed by a named ETS table.

  The default journal. It survives an agent crash (the table is owned by its
  own supervised process) but not a node restart; use
  `AshA2A.TaskStore.EventJournalEkv` for that.

  ## Wiring

      children = [
        {AshA2A.TaskStore.EventJournalEts, name: MyApp.EventJournal}
      ]

      journal = {AshA2A.TaskStore.EventJournalEts, MyApp.EventJournal}

  ## Retention

  `start_link/1` accepts `:max_tasks` (default `:infinity`). When set, the
  journal keeps at most that many tasks; appending for a new task beyond the
  cap evicts the oldest-registered task's whole journal (FIFO) and emits
  `[:ash_a2a, :event_journal, :evicted]` with metadata `task_id`, `journal`,
  `max_tasks`. The task being appended is never evicted. Terminal tasks
  should be removed with `AshA2A.Protocol.EventJournal.delete_task/2`.

  `:lock_retries` (default 10) bounds how many `:global.trans` attempts a
  write under a per-task lock (cap `:infinity`) makes before returning
  `{:error, :journal_unavailable}`. With a finite cap every writer contends on
  one table lock, so that scope has its own budget, `:table_lock_retries`
  (default 100; when only `:lock_retries` is given it applies to both).

  The cap is stored on the table and can be changed on a live table. Writers
  re-check the lock scope after acquiring the lock and, if the cap changed
  in between, retry under the new scope (at most 3 times, then
  `{:error, :journal_unavailable}`). A writer already inside a per-task
  critical section when the cap is lowered may still finish under that
  per-task lock; eviction handles the resulting registry races (see
  `evict_loop/3`), but lowering the cap on a live table is unsupported as a
  strict guarantee against transient orphan rows from such in-flight writers.

  Within one task and generation the order is exact (an atomic counter).
  See `test/ash_a2a/event_journal_ets_test.exs`.
  """

  @behaviour AshA2A.Protocol.EventJournal

  @doc "Child spec; requires `:name` (the table name, also the journal ref)."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name =
      Keyword.get(opts, :name) || raise ArgumentError, "#{inspect(__MODULE__)} requires :name"

    %{
      id: {__MODULE__, name},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @default_lock_retries 10
  @default_table_lock_retries 100
  @max_rescope_attempts 3

  @doc false
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)

    max_tasks =
      case Keyword.get(opts, :max_tasks, :infinity) do
        :infinity ->
          :infinity

        n when is_integer(n) and n >= 1 ->
          n

        other ->
          raise ArgumentError, ":max_tasks must be :infinity or >= 1, got: #{inspect(other)}"
      end

    lock_retries =
      case Keyword.get(opts, :lock_retries, @default_lock_retries) do
        n when is_integer(n) and n >= 1 ->
          n

        other ->
          raise ArgumentError, ":lock_retries must be an integer >= 1, got: #{inspect(other)}"
      end

    # Finite caps serialize every writer on one table lock, so contention is
    # higher: that path gets its own, larger default. An explicit
    # `:lock_retries` applies to both scopes unless `:table_lock_retries`
    # overrides the table scope.
    table_lock_retries =
      case Keyword.get(
             opts,
             :table_lock_retries,
             Keyword.get(opts, :lock_retries, @default_table_lock_retries)
           ) do
        n when is_integer(n) and n >= 1 ->
          n

        other ->
          raise ArgumentError,
                ":table_lock_retries must be an integer >= 1, got: #{inspect(other)}"
      end

    Agent.start_link(fn ->
      :ets.new(name, [:ordered_set, :public, :named_table, read_concurrency: true])

      # Boot epoch: a table owner that starts when a previous epoch was already
      # recorded for this name lost its rows; replay then reports a gap.
      epoch_key = {__MODULE__, :epoch, name}
      restarted? = :persistent_term.get(epoch_key, nil) != nil
      epoch = System.unique_integer([:positive, :monotonic])
      :persistent_term.put(epoch_key, epoch)
      true = :ets.insert(name, {{:meta, :epoch}, epoch})
      true = :ets.insert(name, {{:meta, :restarted}, restarted?})
      true = :ets.insert(name, {{:meta, :task_count}, 0})
      true = :ets.insert(name, {{:meta, :max_tasks}, max_tasks})
      true = :ets.insert(name, {{:meta, :lock_retries}, lock_retries})
      true = :ets.insert(name, {{:meta, :table_lock_retries}, table_lock_retries})
      name
    end)
  end

  @impl AshA2A.Protocol.EventJournal
  def append(table, task_id, generation, event)
      when is_binary(task_id) and is_integer(generation) and generation >= 0 do
    # Register + insert + evict run under one lock scope shared with
    # trim/delete_task (see `lock_scope/2`), so an eviction can never
    # interleave with an append of the same task and leave orphan rows.
    scoped(table, task_id, fn ->
      register_task(table, task_id)
      result = insert_event(table, task_id, generation, event)
      evict_over_cap(table, task_id)
      result
    end)
  rescue
    ArgumentError -> {:error, :journal_unavailable}
  end

  # Lock scope. With no cap (`:infinity`) no operation touches another task's
  # rows (registration is insert_new/atomic-counter based), so appends, trims
  # and deletes of different tasks run in parallel under a per-task lock. With
  # a finite cap, registration and eviction mutate the cross-task registry and
  # purge victims' rows, so every writer takes the one table lock; this is what
  # keeps eviction from interleaving with an append of the victim.
  defp lock_scope(table, task_id) do
    case :ets.lookup(table, {:meta, :max_tasks}) do
      [{_, :infinity}] -> {:task, task_id}
      _ -> :table
    end
  end

  defp lock_retries(table, :table) do
    case :ets.lookup(table, {:meta, :table_lock_retries}) do
      [{_, n}] when is_integer(n) and n >= 1 -> n
      _ -> @default_table_lock_retries
    end
  end

  defp lock_retries(table, _task_scope) do
    case :ets.lookup(table, {:meta, :lock_retries}) do
      [{_, n}] when is_integer(n) and n >= 1 -> n
      _ -> @default_lock_retries
    end
  end

  # Takes the lock for the scope read from the current cap, then re-checks the
  # scope under the lock. The cap is mutable on a live table (infinity ->
  # finite), so a scope read before locking can be stale: running under a
  # per-task lock after the cap became finite would let eviction interleave
  # with other tasks' writers. A changed scope releases the lock and retries
  # under the new scope (bounded; then fails closed).
  defp scoped(table, task_id, fun, attempt \\ 1)

  defp scoped(_table, _task_id, _fun, attempt) when attempt > @max_rescope_attempts,
    do: {:error, :journal_unavailable}

  defp scoped(table, task_id, fun, attempt) do
    scope = lock_scope(table, task_id)

    result =
      locked(table, scope, fn ->
        if lock_scope(table, task_id) == scope, do: {:done, fun.()}, else: :rescope
      end)

    case result do
      {:done, value} -> value
      :rescope -> scoped(table, task_id, fun, attempt + 1)
      {:error, _} = error -> error
    end
  end

  # Bounded: after the scope's retry budget (global backs off between
  # attempts) the write fails closed instead of blocking the agent forever.
  # The wrapper tags success so a body returning `:aborted` cannot be
  # mistaken for it.
  defp locked(table, scope, fun) do
    case :global.trans(
           {{__MODULE__, table, scope}, self()},
           fn -> {:ok, fun.()} end,
           [node()],
           lock_retries(table, scope)
         ) do
      {:ok, result} -> result
      :aborted -> {:error, :journal_unavailable}
    end
  end

  # insert_new + re-increment: a counter that was recreated can never
  # overwrite an existing {task, gen, seq} row.
  defp insert_event(table, task_id, generation, event) do
    seq =
      :ets.update_counter(
        table,
        {:counter, task_id, generation},
        1,
        {{:counter, task_id, generation}, 0}
      )

    if :ets.insert_new(table, {{task_id, generation, seq}, event}) do
      :ok
    else
      insert_event(table, task_id, generation, event)
    end
  end

  # FIFO registry of tasks: {:task_seen, id} => n and {:task_order, n} => id.
  # insert_new makes registration race-free; the loser's counter value is a
  # harmless gap in the order sequence.
  defp register_task(table, task_id) do
    unless :ets.member(table, {:task_seen, task_id}) do
      n = :ets.update_counter(table, {:meta, :task_seq}, 1, {{:meta, :task_seq}, 0})

      if :ets.insert_new(table, {{:task_seen, task_id}, n}) do
        true = :ets.insert(table, {{:task_order, n}, task_id})
        bump_count(table, 1)
      end
    end

    :ok
  end

  # Registered-task counter kept in table meta, updated with every registry
  # insert/take, so eviction never scans all rows.
  defp bump_count(table, delta),
    do: :ets.update_counter(table, {:meta, :task_count}, delta, {{:meta, :task_count}, 0})

  defp evict_over_cap(table, keep_task_id) do
    case :ets.lookup(table, {:meta, :max_tasks}) do
      [{_, max}] when is_integer(max) -> evict_loop(table, max, keep_task_id)
      _ -> :ok
    end
  end

  defp evict_loop(table, max, keep_task_id) do
    count = bump_count(table, 0)

    if count > max do
      # Oldest registered task other than the one being appended.
      match = [
        {{{:task_order, :"$1"}, :"$2"}, [{:"=/=", :"$2", {:const, keep_task_id}}],
         [{{:"$1", :"$2"}}]}
      ]

      case :ets.select(table, match, 1) do
        {[{n, victim}], _cont} ->
          # take/2 is atomic: only the evictor that removes the registry row
          # deletes the events and emits telemetry. The `[]` branch is
          # unreachable while every writer holds the table lock (finite cap);
          # it remains as the safe answer when the cap was lowered on a live
          # table from `:infinity` (writers re-check their lock scope under the
          # lock, see `scoped/4`, but one already inside a per-task critical
          # section when the cap changed can still finish; its rows are then
          # reconciled here or by the next eviction), where per-task-locked deleters may have
          # removed the registry row of `victim` concurrently.
          case :ets.take(table, {:task_seen, victim}) do
            [] ->
              :ets.delete(table, {:task_order, n})

            _ ->
              :ets.delete(table, {:task_order, n})
              bump_count(table, -1)
              purge(table, victim)

              :telemetry.execute([:ash_a2a, :event_journal, :evicted], %{count: 1}, %{
                task_id: victim,
                journal: table,
                max_tasks: max
              })
          end

          evict_loop(table, max, keep_task_id)

        # No victim other than the kept task: nothing left to evict.
        _ ->
          :ok
      end
    else
      :ok
    end
  end

  defp purge(table, task_id) do
    :ets.select_delete(table, [{{{task_id, :_, :_}, :_}, [], [true]}])
    :ets.select_delete(table, [{{{:counter, task_id, :_}, :_}, [], [true]}])
  end

  @impl AshA2A.Protocol.EventJournal
  def replay_after(table, task_id, generation)
      when is_binary(task_id) and is_integer(generation) do
    entries =
      :ets.select(table, [
        {{{task_id, :"$1", :"$2"}, :"$3"}, [{:>, :"$1", generation}], [:"$3"]}
      ])

    if entries == [] and generation > 0 and restarted?(table) and
         max_gen(table, task_id) < generation do
      # The table was recreated after its owner died: rows this cursor expects
      # are gone, so an empty ok would be a silent hole.
      {:ok,
       [
         AshA2A.Protocol.EventJournal.gap_marker(generation, generation, :journal_restarted)
       ]}
    else
      {:ok, entries}
    end
  rescue
    ArgumentError -> {:error, :journal_unavailable}
  end

  defp restarted?(table),
    do: :ets.lookup(table, {:meta, :restarted}) == [{{:meta, :restarted}, true}]

  defp max_gen(table, task_id) do
    table
    |> :ets.select([{{{task_id, :"$1", :_}, :_}, [], [:"$1"]}])
    |> Enum.max(fn -> -1 end)
  end

  @impl AshA2A.Protocol.EventJournal
  def trim(table, task_id, keep_last)
      when is_binary(task_id) and is_integer(keep_last) and keep_last >= 0 do
    scoped(table, task_id, fn -> do_trim(table, task_id, keep_last) end)
  rescue
    ArgumentError -> {:error, :journal_unavailable}
  end

  defp do_trim(table, task_id, keep_last) do
    # One pass: count and cutoff come from the same ordered key snapshot, so
    # they cannot disagree with each other.
    keys = :ets.select(table, [{{{task_id, :"$1", :"$2"}, :_}, [], [{{:"$1", :"$2"}}]}])
    drop = length(keys) - keep_last

    cond do
      drop <= 0 ->
        :ok

      keep_last == 0 ->
        do_delete_task(table, task_id)

      true ->
        case Enum.at(keys, drop) do
          nil ->
            :ok

          {cutoff_gen, _seq} = cutoff ->
            # Events first, counters second: a counter never disappears while
            # events of its generation remain.
            :ets.select_delete(table, [
              {{{task_id, :"$1", :"$2"}, :_}, [{:<, {{:"$1", :"$2"}}, {:const, cutoff}}], [true]}
            ])

            # A generation with no event left keeps no sequence counter either,
            # so the table does not grow by one row per generation forever.
            # A counter is only dropped when its generation has zero rows, so
            # one that can still receive appends is never reset under rows.
            :ets.select(table, [
              {{{:counter, task_id, :"$1"}, :_}, [{:<, :"$1", cutoff_gen}], [:"$1"]}
            ])
            |> Enum.each(fn g ->
              if :ets.select_count(table, [{{{task_id, g, :_}, :_}, [], [true]}]) == 0,
                do: :ets.delete(table, {:counter, task_id, g})
            end)

            :ok
        end
    end
  end

  @impl AshA2A.Protocol.EventJournal
  def delete_task(table, task_id) when is_binary(task_id) do
    scoped(table, task_id, fn -> do_delete_task(table, task_id) end)
  rescue
    ArgumentError -> {:error, :journal_unavailable}
  end

  # Registry row first: once it is gone no concurrent reader of the registry
  # (eviction victim selection) can pick this task, then the rows are purged.
  defp do_delete_task(table, task_id) do
    case :ets.take(table, {:task_seen, task_id}) do
      [{_, n}] ->
        :ets.delete(table, {:task_order, n})
        bump_count(table, -1)

      [] ->
        :ok
    end

    purge(table, task_id)
    :ok
  end
end
