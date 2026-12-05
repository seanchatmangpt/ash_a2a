# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.A2ATransport.PushQueue do
  @moduledoc """
  Pure per-key serial work queue used to keep webhook deliveries ordered.

  A2A requires push notifications for one task/config to reach the receiver
  in event order. Each `{task_id, config_id}` key owns a FIFO queue with at
  most one job running. `enqueue/5` starts a job immediately only when the key
  is idle; `down/3` (called when the running job's monitor fires) starts the
  next. A head job that exhausts its retries therefore delays -- but never
  reorders -- the events behind it.

  The structure is owned by `AshA2A.A2ATransport.TaskEvents`; `start_fun`
  receives a job and returns `{:ok, monitor_ref}` or `:error` (job dropped,
  proceed to the next).
  """

  defstruct keys: %{}, refs: %{}, pending: 0

  @type t :: %__MODULE__{keys: map(), refs: map(), pending: non_neg_integer()}

  @doc "An empty queue set."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @default_max_pending 100_000

  @doc "Default bound on total pending jobs (running + queued) across all keys."
  @spec default_max_pending() :: pos_integer()
  def default_max_pending, do: @default_max_pending

  @doc """
  Total pending jobs (running + queued) across all keys.

      iex> AshA2A.A2ATransport.PushQueue.pending(AshA2A.A2ATransport.PushQueue.new())
      0
  """
  @spec pending(t()) :: non_neg_integer()
  def pending(%__MODULE__{pending: pending}), do: pending

  @doc """
  Queues `job` under `key`; returns `{queues, :ok | :dropped | {:error, :queue_full}}`.

  `:dropped` when the per-key `cap` is reached (checked first); `{:error, :queue_full}`
  when the total pending jobs across all keys reached `max_pending` (default
  `default_max_pending/0`). Either way the queue is returned unchanged. The total is
  a running counter, so the check is O(1).
  """
  @spec enqueue(
          t(),
          term(),
          term(),
          (term() -> {:ok, reference()} | :error),
          pos_integer(),
          pos_integer()
        ) :: {t(), :ok | :dropped | {:error, :queue_full}}
  def enqueue(pq, key, job, start_fun, cap, max_pending \\ @default_max_pending)

  def enqueue(%__MODULE__{} = pq, key, job, start_fun, cap, max_pending) do
    case Map.get(pq.keys, key) do
      {q, _ref} = entry ->
        cond do
          :queue.len(q) >= cap -> {pq, :dropped}
          pq.pending >= max_pending -> {pq, {:error, :queue_full}}
          true -> {push(pq, key, entry, job), :ok}
        end

      nil ->
        if pq.pending >= max_pending,
          do: {pq, {:error, :queue_full}},
          else: {run(%{pq | pending: pq.pending + 1}, key, :queue.new(), job, start_fun), :ok}
    end
  end

  defp push(pq, key, {q, ref}, job),
    do: %{pq | keys: Map.put(pq.keys, key, {:queue.in(job, q), ref}), pending: pq.pending + 1}

  @doc "Handles the monitor `ref` of a finished job: starts the key's next job, if any."
  @spec down(t(), reference(), (term() -> {:ok, reference()} | :error)) :: t()
  def down(%__MODULE__{} = pq, ref, start_fun) do
    case Map.pop(pq.refs, ref) do
      {nil, _} ->
        pq

      {key, refs} ->
        {q, _} = Map.fetch!(pq.keys, key)
        advance(%{pq | refs: refs, pending: pq.pending - 1}, key, q, start_fun)
    end
  end

  @doc "Number of keys with a running or queued job."
  @spec active_keys(t()) :: non_neg_integer()
  def active_keys(%__MODULE__{keys: keys}), do: map_size(keys)

  defp advance(pq, key, q, start_fun) do
    case :queue.out(q) do
      {:empty, _} -> %{pq | keys: Map.delete(pq.keys, key)}
      {{:value, job}, rest} -> run(pq, key, rest, job, start_fun)
    end
  end

  defp run(pq, key, q, job, start_fun) do
    case start_fun.(job) do
      {:ok, ref} ->
        %{pq | keys: Map.put(pq.keys, key, {q, ref}), refs: Map.put(pq.refs, ref, key)}

      :error ->
        advance(%{pq | pending: pq.pending - 1}, key, q, start_fun)
    end
  end
end
