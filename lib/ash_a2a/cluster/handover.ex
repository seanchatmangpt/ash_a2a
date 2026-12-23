# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Cluster.Handover do
  @moduledoc """
  Cluster handover events and the peer rehydration path.

  When `AshA2A.Cluster.DrainManager` lands a task's execution frame durably
  (`AshA2A.Cluster.Checkpoint.land/4`), it emits a cluster handover event so
  surviving peers know work is suspended and adoptable. The event travels
  two ways:

    * `[:ash_a2a, :cluster, :handover]` telemetry, always;
    * a `Phoenix.PubSub` broadcast of
      `{:ash_a2a_cluster_handover, %{task_id: _, source_node: _, reason: _}}`
      on the topic configured under `config :ash_a2a, :cluster_pubsub`
      (`{pubsub_name, topic}`), when configured.

  Rehydration, though, does not depend on catching the in-flight event: the
  durable checkpoint IS the handover. A fresh (or surviving) peer runs
  `rehydrate/2` against the same `AshA2A.TaskStore.Ekv` `:data_dir` -- the
  multinode read-through mechanics -- finds every checkpointed task, resumes
  it from its stored frame, and writes the completed task back with the
  checkpoint envelope cleared. Zero-drop is then a property of durable
  storage, not of event delivery.
  """

  alias AshA2A.Cluster.Checkpoint
  alias AshA2A.Protocol.Task

  require Logger

  @result_metadata_key "a2a.cluster.result"
  @default_topic "ash_a2a:cluster"
  @default_max_pages 10_000
  @default_store_timeout_ms 10_000
  @store_timeout_key {__MODULE__, :store_timeout_ms}

  @type store :: Checkpoint.store()
  @type resume_fun :: (Task.t(), frame :: term() -> {:ok, term()} | {:error, term()})

  @doc "Metadata key under which a rehydrated task's result is stored."
  @spec result_metadata_key() :: String.t()
  def result_metadata_key, do: @result_metadata_key

  @doc """
  Emits a cluster handover event for `task_id`.

  Always `:ok`; telemetry fires unconditionally, PubSub broadcasts only when
  `config :ash_a2a, :cluster_pubsub` is set.
  """
  @spec emit(String.t(), keyword()) :: :ok
  def emit(task_id, meta \\ []) when is_binary(task_id) do
    event =
      %{
        task_id: task_id,
        source_node: Keyword.get(meta, :source_node, node()),
        reason: Keyword.get(meta, :reason, :drain),
        checkpointed_at: Keyword.get(meta, :checkpointed_at)
      }

    :telemetry.execute([:ash_a2a, :cluster, :handover], %{count: 1}, event)

    # Config parsing is outside the guard: a malformed config is a programming
    # error and must surface; only the broadcast itself is best-effort.
    target = pubsub()

    # A missing/stopped PubSub must never fail the checkpoint path.
    case broadcast_handover(target, event) do
      :ok -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp broadcast_handover({pubsub_name, topic}, event)
       when is_atom(pubsub_name) and pubsub_name != nil do
    try do
      Phoenix.PubSub.broadcast(pubsub_name, topic, {:ash_a2a_cluster_handover, event})
    rescue
      error ->
        reason = Exception.message(error)

        Logger.warning(
          "ash_a2a handover broadcast to #{inspect(pubsub_name)}/#{inspect(topic)} failed: #{reason}"
        )

        {:error, {:broadcast_failed, reason}}
    catch
      kind, value ->
        reason = {kind, value}

        Logger.warning(
          "ash_a2a handover broadcast to #{inspect(pubsub_name)}/#{inspect(topic)} #{kind}: #{inspect(value)}"
        )

        {:error, {:broadcast_failed, reason}}
    end
  end

  defp broadcast_handover(_target, _event), do: :ok

  @doc """
  Every durably checkpointed (suspended, adoptable) task in `store`.

  Pages through the store's `list_all/2` with page tokens -- no silent
  truncation. A store without `list_all/2` yields
  `{:error, {:unsupported, :list_all}}`.

  Page 1 is requested once; each later page uses the previous result's
  `next_page_token`. `:max_pages` (default 10_000, integer >= 1) caps the
  pages requested; a token still pending past the cap yields
  `{:error, :too_many_pages}`. Task ids repeated across pages appear once.

  `:store_timeout_ms` (integer >= 1; default 10_000) bounds each `list_all`
  call; expiry yields `{:error, {:store_timeout, :list_all}}`. A store timeout
  means the outcome of that call is unknown (the store may still process it).
  """
  @spec list_checkpointed(store(), keyword()) :: {:ok, [Task.t()]} | {:error, term()}
  def list_checkpointed({store_mod, store_ref}, opts \\ []) do
    if Code.ensure_loaded?(store_mod) and function_exported?(store_mod, :list_all, 2) do
      max_pages = positive_int!(opts, :max_pages, @default_max_pages)

      timeout =
        positive_int!(
          opts,
          :store_timeout_ms,
          Process.get(@store_timeout_key, @default_store_timeout_ms)
        )

      with_store_timeout(timeout, fn ->
        collect_pages(store_mod, store_ref, nil, 1, max_pages, MapSet.new(), [])
      end)
    else
      {:error, {:unsupported, :list_all}}
    end
  end

  # Page 1 is requested exactly once (no token); every later request carries
  # the previous result's `next_page_token`. Ends on a nil/"" token. A token
  # still present after `max_pages` pages is `{:error, :too_many_pages}`; task
  # ids repeated across pages are returned once.
  @spec collect_pages(
          module(),
          term(),
          term(),
          pos_integer(),
          pos_integer(),
          MapSet.t(String.t()),
          [Task.t()]
        ) :: {:ok, [Task.t()]} | {:error, term()}
  defp collect_pages(store_mod, store_ref, token, page_no, max_pages, seen, acc) do
    # 100 is the Filter's real page_size ceiling; ask for exactly what is served.
    opts = [page_size: 100] ++ if(token, do: [page_token: token], else: [])

    case store_call(:list_all, fn -> store_mod.list_all(store_ref, opts) end) do
      {:ok, %{tasks: tasks, next_page_token: next}} ->
        {seen, acc} =
          tasks
          |> Enum.filter(&Checkpoint.checkpointed?/1)
          |> Enum.reduce({seen, acc}, fn task, {seen, acc} ->
            if MapSet.member?(seen, task.id),
              do: {seen, acc},
              else: {MapSet.put(seen, task.id), [task | acc]}
          end)

        cond do
          next in [nil, ""] -> {:ok, Enum.reverse(acc)}
          page_no >= max_pages -> {:error, :too_many_pages}
          true -> collect_pages(store_mod, store_ref, next, page_no + 1, max_pages, seen, acc)
        end

      {:error, _} = error ->
        error

      other ->
        {:error, {:unexpected_list_all, other}}
    end
  end

  @doc """
  Resumes every checkpointed task in `store` through `resume_fun`.

  `resume_fun` receives the suspended task and its stored execution frame
  and returns `{:ok, result}` when the remaining work concluded. The adopted
  task is written back `:completed` with its result in metadata under
  `"a2a.cluster.result"` and the checkpoint envelope cleared. Each task is
  claimed (see `rehydrate_one/4`) before `resume_fun` runs, so two peers
  cannot both resume it.

  A `resume_fun` `{:error, reason}` (or raise/throw/exit) releases the claim
  and leaves the checkpoint envelope intact (the task stays suspended and
  adoptable) and is collected instead of raised.

  Options:

    * `:max_pages` (integer >= 1; default 10_000) caps the `list_all` pages
      requested while discovering checkpointed tasks (see `list_checkpointed/2`).
    * `:store_timeout_ms` (integer >= 1; default 10_000) bounds each store call.

  An invalid `:max_pages` or `:store_timeout_ms` returns
  `{:error, [%{task_id: nil, reason: {:invalid_option, key}}]}` instead of
  raising (`list_checkpointed/2`, called directly, still raises
  `ArgumentError`). Remaining options are forwarded to `rehydrate_one/4`.
  """
  @spec rehydrate(store(), resume_fun(), keyword()) :: {:ok, [map()]} | {:error, [map()]}
  def rehydrate(store, resume_fun, opts \\ []) when is_function(resume_fun, 2) do
    with :ok <- validate_positive_opts(opts, [:max_pages, :store_timeout_ms]),
         {:ok, checkpointed} <-
           list_checkpointed(store, Keyword.take(opts, [:max_pages, :store_timeout_ms])) do
      do_rehydrate(store, checkpointed, resume_fun, opts)
    else
      {:error, reason} ->
        {:error, [%{task_id: nil, reason: reason}]}
    end
  end

  # Returns `:ok` or `{:error, {:invalid_option, key}}` for the first key whose
  # value is present but not an integer >= 1.
  defp validate_positive_opts(opts, keys) do
    Enum.find_value(keys, :ok, fn key ->
      case Keyword.fetch(opts, key) do
        {:ok, n} when is_integer(n) and n >= 1 -> nil
        {:ok, _} -> {:error, {:invalid_option, key}}
        :error -> nil
      end
    end)
  end

  defp do_rehydrate(store, checkpointed, resume_fun, opts) do
    {resumed, failed} =
      Enum.reduce(checkpointed, {[], []}, fn task, {resumed, failed} ->
        case rehydrate_one(store, task, resume_fun, opts) do
          {:ok, entry} ->
            {[entry | resumed], failed}

          {:error, %{reason: reason}} when reason in [:already_claimed, :not_checkpointed] ->
            {resumed, failed}

          {:error, entry} ->
            {resumed, [entry | failed]}
        end
      end)

    case failed do
      [] -> {:ok, Enum.reverse(resumed)}
      _ -> {:error, Enum.reverse(failed)}
    end
  end

  @stale_epoch_refusal :"0xE201"
  @claim_key "a2a.cluster.claim"
  @default_claim_ttl_ms 60_000
  # Defined before first use: a module attribute read ahead of its definition is nil.
  @completion_deadline_ms 5_000
  @release_deadline_ms 5_000
  # Consecutive non-contention renewal failures after which the renewer gives
  # up and treats the claim as lost (the claim then simply expires).
  @max_renew_failures 5
  # Separate cap for CONSECUTIVE `:lock_unavailable` renewals (contention, not
  # a store fault, so it is never counted against `@max_renew_failures`).
  @max_lock_unavailable 100
  # `:global.trans/4` attempts per lock acquisition (see `locked/3`).
  @lock_retries 5
  # Generous defaults: a bound against hung callbacks, not a latency target.
  @default_resume_timeout_ms 300_000

  @doc """
  Resumes a single checkpointed task through `resume_fun`, effect-once.

  Before resuming, the task is claimed compare-and-set style: under a
  cluster-wide `:global.trans/3` lock keyed by task id, the task is re-read
  from the store and must still carry its checkpoint envelope and no live
  claim; the claim (node, unique ref, expiry) is then written. A loser sees
  `{:error, %{reason: :already_claimed}}` (or `:not_checkpointed` once the
  winner completed) and never calls `resume_fun`. A claim expires after
  `:claim_ttl_ms` (default 60_000) so a peer that died mid-resume does not
  strand the task.

  The lease renewer ends (claim treated as lost, `:lease_abandoned`
  telemetry) after `:max_renew_failures` (default 5) consecutive store
  failures, or after `:max_lock_unavailable` (default 100) consecutive
  `:lock_unavailable` answers (reason `:lock_unavailable`). An abandoned lease
  does NOT stop a still-running `resume_fun`; the effect-once guarantee rests
  on the completion fence (claim ref + generation checked inside the lock)
  and the persisted `effect_done` marker, never on the renewer staying alive.

  `:renew_lock_retries` (default 5) is the number of `:global.trans/4` attempts
  the renewer makes per renewal. It must be an integer >= 1 (`:infinity` would
  block the renewer forever); anything else raises `ArgumentError` before the
  task is claimed. Fewer attempts make a contended lock surface as
  `:lock_unavailable` sooner, so `:max_lock_unavailable` abandons the lease
  sooner.

  `:resume_timeout_ms` (default 300_000, integer >= 1) bounds `resume_fun`; on
  expiry the resume process is killed, the lease released and
  `{:error, %{reason: :resume_timeout}}` returned, so the claim is adoptable.
  `:store_timeout_ms` (default 10_000, integer >= 1) bounds each store call made
  while the cluster lock is held; expiry yields `{:error, {:store_timeout, op}}`. A store timeout
  means the outcome is UNKNOWN: the timed-out call is killed on the caller side
  but the store may still apply it. For the claim write, a `:put` timeout is
  followed by one fenced fetch; if the stored claim ref is ours the task
  proceeds as claimed.

  WARNING: `AshA2A.Protocol.TaskStore.put/2` has no expected-version (conditional)
  form, so the claim write cannot be made conditional. After a `:put` timeout the
  fenced fetch proves only the state at fetch time; the timed-out put may still
  land LATE and overwrite a newer claim. Callers must treat the claim ref as a
  fence: every later write (effect marker, completion, release) re-checks it
  under the lock, and callers must not assume exclusive ownership from a claim
  that followed a store timeout. For pure monotonic-epoch CAS admission checks,
  use `put_if_match/3` or `cas_epoch_put/4` (refuses stale/replayed epochs with
  `{:error, :"0xE201"}`).

  Both raise `ArgumentError` when invalid, before the task is claimed.
  """
  @spec rehydrate_one(store(), Task.t(), resume_fun(), keyword()) ::
          {:ok, %{task_id: String.t(), result: term()}} | {:error, map()}
  def rehydrate_one(store, %Task{} = task, resume_fun, opts \\ [])
      when is_function(resume_fun, 2) do
    ttl = Keyword.get(opts, :claim_ttl_ms, @default_claim_ttl_ms)
    # Budgets only; each deadline is stamped when its phase starts.
    release_budget = Keyword.get(opts, :release_deadline_ms, @release_deadline_ms)
    max_failures = Keyword.get(opts, :max_renew_failures, @max_renew_failures)
    max_lock_misses = Keyword.get(opts, :max_lock_unavailable, @max_lock_unavailable)

    renew_lock_retries = positive_int!(opts, :renew_lock_retries, @lock_retries)
    resume_timeout = positive_int!(opts, :resume_timeout_ms, @default_resume_timeout_ms)
    store_timeout = positive_int!(opts, :store_timeout_ms, @default_store_timeout_ms)

    with_store_timeout(store_timeout, fn ->
      do_rehydrate_one(
        store,
        task,
        resume_fun,
        opts,
        {ttl, release_budget, max_failures, max_lock_misses, renew_lock_retries, resume_timeout,
         store_timeout}
      )
    end)
  end

  # Sets the process-dictionary store timeout for `fun`, then restores the
  # PRIOR value (or deletes the key when there was none).
  defp with_store_timeout(timeout, fun) do
    previous = Process.get(@store_timeout_key, :__unset__)
    Process.put(@store_timeout_key, timeout)

    try do
      fun.()
    after
      case previous do
        :__unset__ -> Process.delete(@store_timeout_key)
        value -> Process.put(@store_timeout_key, value)
      end
    end
  end

  defp positive_int!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n >= 1 ->
        n

      other ->
        raise ArgumentError, "#{inspect(key)} must be an integer >= 1, got: #{inspect(other)}"
    end
  end

  defp do_rehydrate_one(
         store,
         task,
         resume_fun,
         opts,
         {ttl, release_budget, max_failures, max_lock_misses, renew_lock_retries, resume_timeout,
          store_timeout}
       ) do
    case claim(store, task.id, ttl) do
      {:ok, claimed} ->
        renewer =
          start_lease_renewer(
            store,
            task.id,
            claim_ref(claimed),
            ttl,
            {max_failures, max_lock_misses, renew_lock_retries, store_timeout}
          )

        try do
          with {:ok, envelope} <- Checkpoint.envelope(claimed),
               {:ok, result} <-
                 run_effect(store, claimed, envelope, resume_fun, release_budget, resume_timeout) do
            # The renewer keeps the lease alive through completion retries
            # (stopped in `after`); stopping it first would leave the claim
            # unrenewed while a lock-starved completion retries.
            # The completed task is rebuilt inside the lock from the CURRENT
            # stored task (never the claim-time snapshot), fenced on claim ref
            # and generation, so concurrent writes are not lost.
            completion_deadline =
              deadline(Keyword.get(opts, :completion_deadline_ms, @completion_deadline_ms))

            case complete_fenced(store, claimed, envelope, result, completion_deadline) do
              :ok ->
                :telemetry.execute(
                  [:ash_a2a, :cluster, :handover, :completed],
                  %{count: 1},
                  %{task_id: task.id, node: node()}
                )

                {:ok, %{task_id: task.id, result: result}}

              {:error, reason} ->
                {:error, %{task_id: task.id, reason: reason}}
            end
          else
            # The effect ran but its marker could not be stored: releasing would
            # invite a re-run, so the claim is left to expire (never released).
            {:effect_unrecorded, reason} ->
              {:error, %{task_id: task.id, reason: {:effect_unrecorded, reason}}}

            {:error, reason} ->
              stop_lease_renewer(renewer)
              released = release(store, claimed, release_budget)
              {:error, with_release(%{task_id: task.id, reason: reason}, released)}

            :error ->
              stop_lease_renewer(renewer)
              released = release(store, claimed, release_budget)

              {:error,
               with_release(
                 %{task_id: task.id, reason: :missing_checkpoint_envelope},
                 released
               )}
          end
        after
          stop_lease_renewer(renewer)
        end

      {:error, reason} ->
        {:error, %{task_id: task.id, reason: reason}}
    end
  end

  # Bounded cluster lock: `:global.trans/4` with retries `:infinity` blocks
  # forever; here a contended or partitioned lock answers
  # `{:error, :lock_unavailable}` once `@lock_retries` attempts are spent.
  # `:global` itself backs off between attempts (random delay inside
  # `:global.set_lock/3`), so no sleeping happens here. One `locked/2` call is
  # therefore a short bounded window; callers whose effect must not be
  # abandoned (completion, release) wrap it in `locked_until/3`, which re-asks
  # until a monotonic deadline. `:lock_unavailable` always means `fun` did not
  # run, so repeating is safe.
  @spec locked(String.t(), (-> result)) :: result | {:error, :lock_unavailable}
        when result: term()
  defp locked(task_id, fun, retries \\ @lock_retries) do
    case :global.trans(
           {{:ash_a2a_rehydrate, task_id}, self()},
           fun,
           [node() | Node.list()],
           retries
         ) do
      :aborted -> {:error, :lock_unavailable}
      result -> result
    end
  end

  @spec locked_until(String.t(), integer(), (-> result)) :: result | {:error, :lock_unavailable}
        when result: term()
  defp locked_until(task_id, deadline_ms, fun) do
    case locked(task_id, fun) do
      {:error, :lock_unavailable} = unavailable ->
        if System.monotonic_time(:millisecond) >= deadline_ms,
          do: unavailable,
          else: locked_until(task_id, deadline_ms, fun)

      result ->
        result
    end
  end

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp release(store, claimed, budget_ms),
    do: release_claim(store, claimed.id, claim_ref(claimed), deadline(budget_ms))

  # Runs `resume_fun` at most once per task across claims. When the claim
  # already carries the `effect_done` marker (a previous owner ran the effect
  # but died or failed before completing), the stored result is reused and
  # `resume_fun` is NOT called. Otherwise the effect runs and its marker is
  # written through the store before returning.
  defp run_effect(store, claimed, envelope, resume_fun, budget_ms, resume_timeout) do
    claim_map = Map.get(claimed.metadata, @claim_key, %{})

    if Map.get(claim_map, "effect_done") == true do
      {:ok, Map.get(claim_map, "effect_result")}
    else
      with {:ok, result} <-
             bounded(
               fn -> safe_resume(resume_fun, claimed, envelope["frame"]) end,
               resume_timeout,
               {:error, :resume_timeout}
             ) do
        case mark_effect_done(store, claimed, result, deadline(budget_ms)) do
          :ok -> {:ok, result}
          # Fencing: a lost claim is not "unrecorded effect" -- the peer owns the
          # task now; surface :claim_lost so the caller releases (a fenced no-op).
          {:error, {:handover, :claim_lost}} = lost -> lost
          {:error, reason} -> {:effect_unrecorded, reason}
        end
      end
    end
  end

  defp mark_effect_done({store_mod, store_ref}, claimed, result, deadline_ms) do
    outcome =
      locked_until(claimed.id, deadline_ms, fn ->
        with {:ok, current} <- store_get(store_mod, store_ref, claimed.id),
             true <- claim_ref(current) == claim_ref(claimed),
             false <- Task.terminal?(current) do
          marked =
            current.metadata
            |> Map.get(@claim_key, %{})
            |> Map.merge(%{"effect_done" => true, "effect_result" => result})

          store_put(
            store_mod,
            store_ref,
            %{current | metadata: Map.put(current.metadata, @claim_key, marked)}
          )
        else
          false -> {:error, {:handover, :claim_lost}}
          true -> {:error, :terminal_immutable}
          {:error, _} = error -> error
        end
      end)

    case outcome do
      :ok -> :ok
      {:error, _} = error -> error
      other -> {:error, {:mark_failed, other}}
    end
  end

  defp claim({store_mod, store_ref}, task_id, ttl) do
    locked(task_id, fn ->
      with {:ok, current} <- store_get(store_mod, store_ref, task_id),
           true <- Checkpoint.checkpointed?(current) and not Task.terminal?(current),
           :ok <- claim_free(current) do
        # An expired prior claim may carry the effect-done marker: keep it so
        # the new owner only completes, never re-runs the effect.
        carried =
          current.metadata
          |> Map.get(@claim_key, %{})
          |> Map.take(["effect_done", "effect_result"])

        claimed = %{
          current
          | metadata:
              Map.put(
                current.metadata,
                @claim_key,
                Map.merge(carried, %{
                  "node" => node(),
                  "ref" => Base.encode16(:crypto.strong_rand_bytes(8)),
                  "expires_at_ms" => System.system_time(:millisecond) + ttl
                })
              )
        }

        case store_put(store_mod, store_ref, claimed) do
          :ok ->
            {:ok, claimed}

          # The put may have landed after the bounded caller gave up: one
          # fenced fetch (still under the lock) tells us whether our ref won.
          {:error, {:store_timeout, :put}} = timeout ->
            case store_get(store_mod, store_ref, task_id) do
              {:ok, stored} ->
                if claim_ref(stored) == claim_ref(claimed), do: {:ok, stored}, else: timeout

              {:error, _} ->
                timeout
            end

          {:error, _} = error ->
            error
        end
      else
        false -> {:error, :not_checkpointed}
        {:error, :not_found} -> {:error, :not_checkpointed}
        {:error, _} = error -> error
      end
    end)
  end

  defp start_lease_renewer(
         store,
         task_id,
         ref,
         ttl,
         {max_failures, max_lock_misses, retries, store_timeout}
       )
       when is_integer(ttl) and ttl > 0 do
    interval = max(div(ttl, 3), 50)
    parent = self()

    spawn(fn ->
      Process.put(@store_timeout_key, store_timeout)
      parent_mref = Process.monitor(parent)

      lease_renew_loop(
        %{
          store: store,
          task_id: task_id,
          ref: ref,
          ttl: ttl,
          interval: interval,
          parent_mref: parent_mref,
          max_failures: max_failures,
          max_lock_misses: max_lock_misses,
          lock_retries: retries
        },
        {0, 0}
      )
    end)
  end

  defp start_lease_renewer(_store, _task_id, _ref, _ttl, _caps), do: nil

  defp stop_lease_renewer(nil), do: :ok

  defp stop_lease_renewer(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      mref = Process.monitor(pid)
      send(pid, :stop_renewer)

      receive do
        {:DOWN, ^mref, :process, ^pid, _reason} -> :ok
      after
        500 ->
          Process.exit(pid, :kill)
          Process.demonitor(mref, [:flush])
      end
    end

    :ok
  end

  # A lost claim ends the lease. A momentarily unavailable lock is contention,
  # not a fault: it is logged but never counted. Any other failure (store
  # error, raise/exit from the store or lock layer) is logged at error level
  # and counted; `max_failures` CONSECUTIVE such failures end the renewer as a
  # lost claim (the claim then expires and the task is adoptable), so a dead
  # store cannot leave a renewer spinning silently forever.
  #
  # Counters are `{failures, lock_misses}`. Lock contention has its OWN cap
  # (`max_lock_misses` consecutive `:lock_unavailable`); any other outcome
  # resets the lock-miss streak, and success resets both.
  defp lease_renew_loop(%{interval: interval, parent_mref: parent_mref} = ctx, counters) do
    receive do
      :stop_renewer ->
        :ok

      {:DOWN, ^parent_mref, :process, _pid, _reason} ->
        :ok
    after
      interval ->
        outcome =
          try do
            renew_claim(ctx.store, ctx.task_id, ctx.ref, ctx.ttl, ctx.lock_retries)
          catch
            # Only exits from the lock/store layer count as store failures;
            # logic errors in this module are not caught (let it crash).
            :exit, value ->
              Logger.error(
                "ash_a2a handover lease renewal for #{inspect(ctx.task_id)} " <>
                  "exit: #{inspect(value)}"
              )

              {:error, {:renew_raised, {:exit, value}}}
          end

        next_renew_step(ctx, counters, outcome)
    end
  end

  defp next_renew_step(ctx, _counters, :ok), do: lease_renew_loop(ctx, {0, 0})

  defp next_renew_step(ctx, _counters, {:error, :claim_lost}) do
    Logger.error("ash_a2a handover claim for #{inspect(ctx.task_id)} lost; renewer ending")
    :ok
  end

  defp next_renew_step(ctx, _counters, {:error, :terminal_immutable}) do
    Logger.error("ash_a2a handover task #{inspect(ctx.task_id)} is terminal; renewer ending")
    :ok
  end

  defp next_renew_step(ctx, {failures, misses}, {:error, :lock_unavailable}) do
    consecutive = misses + 1

    Logger.error(
      "ash_a2a handover lease renewal for #{inspect(ctx.task_id)}: lock unavailable " <>
        "(#{consecutive}/#{ctx.max_lock_misses})"
    )

    if consecutive >= ctx.max_lock_misses do
      :telemetry.execute(
        [:ash_a2a, :cluster, :handover, :lease_abandoned],
        %{count: 1},
        %{task_id: ctx.task_id, consecutive_failures: consecutive, reason: :lock_unavailable}
      )

      Logger.error(
        "ash_a2a handover lease for #{inspect(ctx.task_id)} abandoned after " <>
          "#{consecutive} consecutive lock_unavailable; treating the claim as lost"
      )

      :ok
    else
      lease_renew_loop(ctx, {failures, consecutive})
    end
  end

  defp next_renew_step(ctx, {failures, _misses}, {:error, reason}) do
    consecutive = failures + 1

    Logger.error(
      "ash_a2a handover lease renewal for #{inspect(ctx.task_id)} failed " <>
        "(#{consecutive}/#{ctx.max_failures}): #{inspect(reason)}"
    )

    if consecutive >= ctx.max_failures do
      :telemetry.execute(
        [:ash_a2a, :cluster, :handover, :lease_abandoned],
        %{count: 1},
        %{task_id: ctx.task_id, consecutive_failures: consecutive, reason: reason}
      )

      Logger.error(
        "ash_a2a handover lease for #{inspect(ctx.task_id)} abandoned after " <>
          "#{consecutive} consecutive failures; treating the claim as lost"
      )

      :ok
    else
      lease_renew_loop(ctx, {consecutive, 0})
    end
  end

  defp next_renew_step(ctx, counters, other),
    do: next_renew_step(ctx, counters, {:error, {:unexpected_renew_outcome, other}})

  defp renew_claim({store_mod, store_ref}, task_id, ref, ttl, retries) do
    locked(task_id, renew_fun(store_mod, store_ref, task_id, ref, ttl), retries)
  end

  defp renew_fun(store_mod, store_ref, task_id, ref, ttl) do
    fn ->
      with {:ok, current} <- store_get(store_mod, store_ref, task_id),
           true <- claim_ref(current) == ref,
           false <- Task.terminal?(current) do
        updated_claim =
          current.metadata
          |> Map.get(@claim_key, %{})
          |> Map.put("expires_at_ms", System.system_time(:millisecond) + ttl)

        updated = %{current | metadata: Map.put(current.metadata, @claim_key, updated_claim)}
        store_put(store_mod, store_ref, updated)
      else
        false -> {:error, :claim_lost}
        true -> {:error, :terminal_immutable}
        {:error, :not_found} -> {:error, :claim_lost}
        {:error, _} = error -> error
      end
    end
  end

  defp claim_free(%Task{metadata: metadata}) do
    case Map.get(metadata, @claim_key) do
      %{"expires_at_ms" => exp} when is_integer(exp) ->
        if exp > System.system_time(:millisecond), do: {:error, :already_claimed}, else: :ok

      _ ->
        :ok
    end
  end

  defp claim_ref(%Task{metadata: metadata}),
    do: get_in(metadata || %{}, [@claim_key, "ref"])

  # Fencing token: the claim ref written at claim time must still be the one
  # in the store, so a slow first runner whose claim expired (and was taken by
  # a peer) can neither complete nor release the peer's live claim.
  # Returns `:ok` (released, or the claim is no longer ours so nothing to
  # release) or `{:error, reason}` (lock unavailable past the deadline, or a
  # store failure) -- never discarded.
  defp release_claim({store_mod, store_ref}, task_id, ref, deadline_ms) do
    result =
      locked_until(task_id, deadline_ms, fn ->
        with {:ok, current} <- store_get(store_mod, store_ref, task_id),
             true <- claim_ref(current) == ref,
             false <- Task.terminal?(current) do
          store_put(
            store_mod,
            store_ref,
            %{current | metadata: Map.delete(current.metadata, @claim_key)}
          )
        else
          false -> :ok
          true -> :ok
          {:error, :not_found} -> :ok
          {:error, _} = error -> error
        end
      end)

    case result do
      :ok -> :ok
      {:error, _} = error -> error
      other -> {:error, {:release_failed, other}}
    end
  end

  # Adds `release_error` to a failure entry when the claim could not be released.
  defp with_release(entry, :ok), do: entry
  defp with_release(entry, {:error, reason}), do: Map.put(entry, :release_error, reason)

  # Fencing token is the claim ref alone: a concurrent write that bumps the
  # generation (but leaves our claim in place) must be PRESERVED, not treated
  # as a lost claim -- `build_completed/2` rebuilds from the current task and
  # bumps past its generation. Only a generation LOWER than the one we claimed
  # at (the store regressed) is refused, with its own reason.
  defp complete_fenced({store_mod, store_ref}, claimed, envelope, result, deadline_ms) do
    locked_until(claimed.id, deadline_ms, fn ->
      with {:ok, current} <- store_get(store_mod, store_ref, claimed.id),
           :ok <- fence(current, claimed),
           completed = current |> build_completed(envelope) |> put_result(result),
           :ok <- store_put(store_mod, store_ref, completed) do
        case store_get(store_mod, store_ref, claimed.id) do
          {:ok, %Task{status: %{state: :completed}}} -> :ok
          _ -> {:error, {:handover, :completion_not_stored}}
        end
      end
    end)
  end

  defp fence(%Task{} = current, %Task{} = claimed) do
    cond do
      claim_ref(current) != claim_ref(claimed) -> {:error, {:handover, :claim_lost}}
      Task.terminal?(current) -> {:error, :terminal_immutable}
      generation_regressed?(current, claimed) -> {:error, {:handover, :generation_regressed}}
      true -> :ok
    end
  end

  defp generation_regressed?(%Task{generation: now}, %Task{generation: claimed})
       when is_integer(now) and is_integer(claimed),
       do: now < claimed

  defp generation_regressed?(%Task{generation: now}, %Task{generation: claimed})
       when is_integer(claimed) and not is_integer(now),
       do: true

  defp generation_regressed?(_current, _claimed), do: false

  # Completed form of the CURRENT stored task: checkpoint envelope and claim
  # cleared, generation bumped once past what the store holds / the envelope
  # recorded so the stale-write guard admits it.
  defp build_completed(%Task{} = current, envelope) do
    gen = max(current.generation || 1, envelope["generation"] || 1) + 1

    current
    |> Checkpoint.cleared()
    |> then(&%{&1 | generation: gen})
    |> then(&%{&1 | metadata: Map.delete(&1.metadata || %{}, @claim_key)})
    |> then(&%{&1 | status: AshA2A.Protocol.Task.Status.new(:completed)})
  end

  # Store boundary. Only the store's own `get`/`put`/`list_all` call is
  # wrapped: a raise/throw/exit from the store (e.g. Ekv WriteError) becomes an
  # `{:error, {:store_raised, _}}` value and is logged WITH its stacktrace at
  # error level. Anything raised by this module's own logic is a programming
  # error and is deliberately not caught (let it crash).
  defp store_call(op, fun) do
    timeout = Process.get(@store_timeout_key, @default_store_timeout_ms)
    bounded(fn -> guarded_store_call(op, fun) end, timeout, {:error, {:store_timeout, op}})
  end

  # Runs `fun` in a linked Task; on timeout the task is killed and `on_timeout`
  # returned, so a hung callee cannot hold the caller (or a cluster lock).
  defp bounded(fun, timeout_ms, on_timeout) do
    task = Elixir.Task.async(fun)

    case Elixir.Task.yield(task, timeout_ms) || Elixir.Task.shutdown(task, :brutal_kill) do
      {:ok, value} -> value
      nil -> on_timeout
      {:exit, reason} -> exit(reason)
    end
  end

  defp guarded_store_call(op, fun) do
    fun.()
  rescue
    error ->
      Logger.error(
        "ash_a2a handover store #{op} raised: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, {:store_raised, Exception.message(error)}}
  catch
    kind, value ->
      Logger.error(
        "ash_a2a handover store #{op} #{kind}: " <> Exception.format(kind, value, __STACKTRACE__)
      )

      {:error, {:store_raised, {kind, value}}}
  end

  defp store_get(store_mod, store_ref, task_id) do
    case store_call(:get, fn -> store_mod.get(store_ref, task_id) end) do
      {:ok, %Task{}} = ok -> ok
      {:error, _} = error -> error
      other -> {:error, {:unexpected_store_reply, other}}
    end
  end

  defp store_put(store_mod, store_ref, %Task{} = task) do
    case store_call(:put, fn -> store_mod.put(store_ref, task) end) do
      :ok -> :ok
      {:error, _} = error -> error
      other -> {:error, {:store_put_failed, other}}
    end
  end

  @doc """
  Pure, fail-closed monotonic epoch compare-and-swap (CAS) check.

  Admits `{expected_epoch, new_epoch, task_store_entry}` against `current_epoch`
  only when all epochs are integers, `current_epoch == expected_epoch`, and
  `new_epoch > expected_epoch`. Returns `{:ok, {new_epoch, task_store_entry}}`
  on admission or `{:error, :"0xE201"}` on stale, replayed, non-monotonic, or
  non-integer epochs without mutating state.
  """
  @spec cas_epoch_put(integer(), integer(), integer(), term()) ::
          {:ok, {integer(), term()}} | {:error, :"0xE201"}
  def cas_epoch_put(current_epoch, expected_epoch, new_epoch, task_store_entry)
      when is_integer(current_epoch) and is_integer(expected_epoch) and is_integer(new_epoch) and
             current_epoch == expected_epoch and new_epoch > expected_epoch do
    {:ok, {new_epoch, task_store_entry}}
  end

  def cas_epoch_put(_current_epoch, _expected_epoch, _new_epoch, _task_store_entry) do
    {:error, @stale_epoch_refusal}
  end

  @doc """
  Pure, fail-closed monotonic epoch compare-and-swap (CAS) write guard for a
  state map `%{task_id => {current_epoch, current_entry}}`.

  Accepts the current `state`, `task_id`, and transition tuple
  `{expected_epoch, new_epoch, task_store_entry}`. Delegates epoch admission to
  `cas_epoch_put/4`: returns `{:ok, updated_state}` only when `task_id` exists,
  `current_epoch == expected_epoch`, and `new_epoch > expected_epoch`; otherwise
  returns `{:error, :"0xE201"}` without mutating `state`.
  """
  @spec put_if_match(map(), term(), {integer(), integer(), term()}) ::
          {:ok, map()} | {:error, :"0xE201"}
  def put_if_match(state, task_id, {expected_epoch, new_epoch, task_store_entry})
      when is_map(state) do
    case Map.fetch(state, task_id) do
      {:ok, {current_epoch, _current_entry}} ->
        case cas_epoch_put(current_epoch, expected_epoch, new_epoch, task_store_entry) do
          {:ok, next_entry} -> {:ok, Map.put(state, task_id, next_entry)}
          {:error, @stale_epoch_refusal} -> {:error, @stale_epoch_refusal}
        end

      {:ok, _malformed_entry} ->
        {:error, @stale_epoch_refusal}

      :error ->
        {:error, @stale_epoch_refusal}
    end
  end

  def put_if_match(_state, _task_id, _transition), do: {:error, @stale_epoch_refusal}

  @doc "`{:ok, result}` when `task` was rehydrated to completion, else `:error`."
  @spec result(Task.t()) :: {:ok, term()} | :error
  def result(%Task{metadata: metadata}) when is_map(metadata),
    do: Map.fetch(metadata, @result_metadata_key)

  def result(_other), do: :error

  defp put_result(%{metadata: metadata} = task, result),
    do: %{task | metadata: Map.put(metadata || %{}, @result_metadata_key, result)}

  defp safe_resume(resume_fun, task, frame) do
    resume_fun.(task, frame)
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, value -> {:error, {kind, value}}
  end

  defp pubsub do
    case Application.get_env(:ash_a2a, :cluster_pubsub) do
      {pubsub_name, topic} -> {pubsub_name, topic}
      pubsub_name when is_atom(pubsub_name) -> {pubsub_name, @default_topic}
      _other -> nil
    end
  end
end
