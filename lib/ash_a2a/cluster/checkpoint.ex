# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Cluster.Checkpoint do
  @moduledoc """
  Durable landing of an in-flight task's execution frame at drain time.

  The execution call frame and pending steps of a task that cannot finish
  inside the drain window are serialized into the same durable storage the
  task already lives in -- `AshA2A.TaskStore.Ekv`'s on-disk EKV instance
  (whose `put/2` returns error tuples such as `{:error, :terminal_immutable}`
  and `{:error, :stale_generation}` on guarded refusals and raises
  `AshA2A.TaskStore.Ekv.WriteError` on EKV failures, never a silent
  non-durable success).

  The landed record is a real `AshA2A.Protocol.Task` whose metadata carries
  the `"a2a.cluster.checkpoint"` envelope:

      %{
        "version" => 1,
        "frame" => term(),
        "sequence" => pos_integer(),
        "generation" => pos_integer(),
        "checkpointed_at" => %DateTime{},
        "source_node" => node(),
        "reason" => :drain_deadline,
        "drain_manager" => atom()
      }

  A surviving peer rehydrates the task through `AshA2A.Cluster.Handover`.
  """

  alias AshA2A.Protocol.Task

  @version 1
  @metadata_key "a2a.cluster.checkpoint"
  @claim_key "a2a.cluster.claim"
  @stale_generation_refusal :"0xE201"

  @type store :: {module(), term()}

  @doc "Metadata key under which the checkpoint envelope is stored."
  @spec metadata_key() :: String.t()
  def metadata_key, do: @metadata_key

  @doc """
  Lands `frame` for `task_id` durably, failing closed.

  Reads the task from the store (a task admitted before dispatch is already
  there; a task the store has never seen is synthesized in `:working` so the
  frame is never lost for lack of a prior record), stamps the checkpoint
  envelope into its metadata, and writes through the store. Store `put`
  error tuples fail closed (`:terminal_immutable` skips cleanly as terminal,
  `:stale_generation` maps to `{:error, :"0xE201"}`, and other errors
  propagate), and readback verification raises if an `:ok` write was dropped --
  the drain must not report a checkpoint it does not have.
  """
  @spec land(store(), String.t(), term(), keyword()) :: Task.t() | {:error, term()}
  def land(store, task_id, frame, opts \\ []) when is_binary(task_id) do
    {store_mod, store_ref} = store

    with {:ok, task} <- fetch_or_synthesize(store_mod, store_ref, task_id, opts) do
      if Task.terminal?(task) do
        skip_terminal(task)
      else
        do_land(store_mod, store_ref, task, frame, opts)
      end
    end
  end

  defp do_land(store_mod, store_ref, task, frame, opts) do
    sequence = Keyword.get(opts, :sequence, 1)
    next_generation = (task.generation || 0) + 1

    status =
      if AshA2A.Protocol.Task.Status.interrupted?(task.status) do
        task.status
      else
        AshA2A.Protocol.Task.Status.new(:working)
      end

    envelope = %{
      "version" => @version,
      "frame" => frame,
      "sequence" => sequence,
      "generation" => next_generation,
      "checkpointed_at" => DateTime.utc_now(),
      "source_node" => Keyword.get(opts, :source_node, node()),
      "reason" => Keyword.get(opts, :reason, :drain_deadline),
      "drain_manager" => Keyword.get(opts, :drain_manager, nil)
    }

    drop_keys =
      if active_claim?(task.metadata) do
        ["a2a.auth", :stream]
      else
        ["a2a.auth", @claim_key, :stream]
      end

    checkpointed = %{
      task
      | status: status,
        generation: next_generation,
        metadata:
          Map.put(task.metadata || %{}, @metadata_key, envelope)
          |> Map.drop(drop_keys)
    }

    case store_mod.put(store_ref, checkpointed) do
      :ok ->
        verify_landed!(store_mod, store_ref, checkpointed, envelope)
        checkpointed

      {:error, :terminal_immutable} ->
        skip_terminal_from_store(store_mod, store_ref, task.id)

      {:error, :stale_generation} ->
        {:error, @stale_generation_refusal}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:unexpected_store_put, other}}
    end
  end

  defp active_claim?(metadata) when is_map(metadata) do
    case Map.get(metadata, @claim_key) do
      %{"expires_at_ms" => exp} when is_integer(exp) ->
        exp > System.system_time(:millisecond)

      _other ->
        false
    end
  end

  defp active_claim?(_metadata), do: false

  defp skip_terminal(%Task{} = task) do
    # A task that already finished must never be resurrected to :working
    # by a late drain: nothing is written and the terminal task is returned
    # without an envelope (see `checkpointed?/1`).
    :telemetry.execute([:ash_a2a, :cluster, :checkpoint, :terminal_skipped], %{count: 1}, %{
      task_id: task.id,
      state: task.status.state
    })

    task
  end

  defp skip_terminal_from_store(store_mod, store_ref, task_id) do
    case store_mod.get(store_ref, task_id) do
      {:ok, %Task{} = current} ->
        if Task.terminal?(current) do
          skip_terminal(current)
        else
          {:error, :terminal_immutable}
        end

      {:error, _} = error ->
        error

      other ->
        {:error, {:unexpected_store_get, other}}
    end
  end

  # A store may drop a write silently (e.g. a stale-generation guard answers
  # `:ok` without storing). Read the task back and require OUR envelope, so a
  # discarded checkpoint is never reported as landed.
  defp verify_landed!(store_mod, store_ref, task, envelope) do
    expected_generation = task.generation
    expected_status = task.status

    case store_mod.get(store_ref, task.id) do
      {:ok,
       %Task{
         generation: ^expected_generation,
         status: ^expected_status,
         metadata: %{@metadata_key => ^envelope}
       }} ->
        :ok

      _ ->
        raise "checkpoint for task #{inspect(task.id)} was not stored " <>
                "(store dropped the write; stale generation?)"
    end
  end

  @doc "`true` when `task` carries a drain checkpoint envelope."
  @spec checkpointed?(Task.t()) :: boolean()
  def checkpointed?(%Task{metadata: %{@metadata_key => envelope}}) when is_map(envelope),
    do: true

  def checkpointed?(_other), do: false

  @doc "The checkpoint envelope of a checkpointed task, or `:error`."
  @spec envelope(Task.t()) :: {:ok, map()} | :error
  def envelope(%Task{metadata: %{@metadata_key => envelope}}) when is_map(envelope),
    do: {:ok, envelope}

  def envelope(_other), do: :error

  @doc """
  Removes the checkpoint envelope from a rehydrated task's metadata (the
  rehydrating node calls this when it writes the completed task back).
  """
  @spec cleared(Task.t()) :: Task.t()
  def cleared(%Task{metadata: metadata} = task) when is_map(metadata),
    do: %{task | metadata: Map.delete(metadata, @metadata_key)}

  def cleared(task), do: task

  @doc """
  The task generation recorded in the envelope (`nil` for envelopes written
  before generations were carried).
  """
  @spec generation(Task.t()) :: pos_integer() | nil
  def generation(%Task{} = task) do
    case envelope(task) do
      {:ok, %{"generation" => g}} when is_integer(g) -> g
      _ -> nil
    end
  end

  defp fetch_or_synthesize(store_mod, store_ref, task_id, opts) do
    case store_mod.get(store_ref, task_id) do
      {:ok, %Task{} = task} ->
        {:ok, task}

      {:error, :not_found} ->
        {:ok,
         Task.new(
           id: task_id,
           context_id: Keyword.get(opts, :context_id),
           metadata: Keyword.get(opts, :metadata, %{})
         )
         |> then(&%{&1 | status: AshA2A.Protocol.Task.Status.new(:working)})}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:unexpected_store_get, other}}
    end
  end
end
