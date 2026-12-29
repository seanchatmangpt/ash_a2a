defmodule AshA2A.Protocol.Task.OrphanSweep do
  @moduledoc """
  Lease-expiry recovery for orphaned `:working` tasks.

  A task persisted `:working` whose worker died with the node (no drain
  checkpoint) is never finalized. `sweep/2` finds such tasks in a store and
  fails them with a typed `orphaned` status so clients stop polling forever.

  A task is orphaned when it is `:working`, not drain-checkpointed (those are
  adoptable through `AshA2A.Cluster.Handover`), its status timestamp is
  older than `:lease_ms`, and `:live?` (a `task_id -> boolean` supplied by the
  runtime, true when a worker still runs it) says no.

  Runtime hook required (lane 06, `AshA2A.Transport.Runtime`): call
  `OrphanSweep.sweep(task_store, lease_ms: ..., live?: &worker_alive?/1)` at
  runtime/agent start and on a periodic timer, and refresh a working task's
  status timestamp (heartbeat `put`) while its worker runs.
  """

  require Logger

  alias AshA2A.Protocol.Task

  @page_size 100
  @max_pages 10_000

  @doc "Fails every orphaned `:working` task in `store`; returns the failed ids."
  @spec sweep({module(), term()}, keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def sweep({store_mod, store_ref}, opts \\ []) do
    lease_ms = Keyword.get(opts, :lease_ms, 60_000)
    live? = Keyword.get(opts, :live?, fn _ -> false end)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    if Code.ensure_loaded?(store_mod) and function_exported?(store_mod, :list_all, 2) do
      case collect_working_tasks(store_mod, store_ref, nil, 1, MapSet.new(), MapSet.new(), []) do
        {:ok, tasks} ->
          {:ok, fail_orphans(tasks, store_mod, store_ref, now, lease_ms, live?)}

        {:error, _} = error ->
          error
      end
    else
      :telemetry.execute([:ash_a2a, :task, :orphan_sweep_unsupported], %{count: 1}, %{
        store: store_mod,
        reason: :list_all_missing
      })

      Logger.error(
        "OrphanSweep: task store #{inspect(store_mod)} does not export list_all/2; " <>
          "orphaned :working tasks cannot be recovered"
      )

      {:error, {:unsupported, :list_all}}
    end
  end

  defp collect_working_tasks(store_mod, store_ref, token, page_no, seen_ids, seen_tokens, acc) do
    list_opts =
      [status: :working, page_size: @page_size] ++ if(token, do: [page_token: token], else: [])

    case store_mod.list_all(store_ref, list_opts) do
      {:ok, %{tasks: tasks} = page} ->
        {seen_ids, acc} =
          Enum.reduce(tasks, {seen_ids, acc}, fn task, {seen, list} ->
            if MapSet.member?(seen, task.id),
              do: {seen, list},
              else: {MapSet.put(seen, task.id), [task | list]}
          end)

        next = Map.get(page, :next_page_token)

        cond do
          next in [nil, ""] ->
            {:ok, Enum.reverse(acc)}

          MapSet.member?(seen_tokens, next) ->
            {:error, {:list_all_failed, {:repeated_page_token, next}}}

          page_no >= @max_pages ->
            {:error, {:list_all_failed, :too_many_pages}}

          true ->
            collect_working_tasks(
              store_mod,
              store_ref,
              next,
              page_no + 1,
              seen_ids,
              MapSet.put(seen_tokens, next),
              acc
            )
        end

      other ->
        {:error, {:list_all_failed, other}}
    end
  end

  defp fail_orphans(tasks, store_mod, store_ref, now, lease_ms, live?) do
    Enum.flat_map(tasks, fn task ->
      with true <- orphaned?(task, now, lease_ms, live?),
           {:ok, full_task} <- store_mod.get(store_ref, task.id),
           true <- stale_working?(full_task, now, lease_ms) do
        error =
          AshA2A.Protocol.Message.new_agent("Error: orphaned (worker lost, lease expired)")

        failed = AshA2A.Protocol.Agent.State.transition(full_task, :failed, error)

        case store_mod.put(store_ref, failed) do
          :ok ->
            :telemetry.execute([:ash_a2a, :task, :orphan_failed], %{count: 1}, %{
              task_id: full_task.id
            })

            [full_task.id]

          {:error, _reason} ->
            # Store refused the write: skip this task so one failing put
            # cannot abort the whole sweep (it is retried next sweep).
            []
        end
      else
        false ->
          []

        :error ->
          []

        {:error, _reason} ->
          []
      end
    end)
  end

  defp orphaned?(task, now, lease_ms, live?) do
    stale_working?(task, now, lease_ms) and not live?.(task.id)
  end

  defp stale_working?(%Task{status: %{state: :working, timestamp: ts}} = task, now, lease_ms) do
    not AshA2A.Cluster.Checkpoint.checkpointed?(task) and expired?(ts, now, lease_ms)
  end

  defp stale_working?(_task, _now, _lease_ms), do: false

  defp expired?(nil, _now, _lease_ms), do: true

  defp expired?(%DateTime{} = ts, now, lease_ms) do
    DateTime.diff(now, ts, :millisecond) > lease_ms
  end

  defp expired?(_ts, _now, _lease_ms), do: false
end
