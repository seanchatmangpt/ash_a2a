defmodule AshA2A.Protocol.Task.Generation do
  @moduledoc """
  Pure A2A v1.1 task generation and timeline semantics (spec 3.2.7 / 3.2.8).

  `Task.generation` starts at `1` and is incremented by exactly `1` on every
  state-changing mutation: a status append, a client message append, or an
  artifact add/update. Each timeline entry is stamped with the generation
  *after* its mutation, so entry generations are monotonic but not contiguous
  (artifact mutations leave gaps).

  The deprecated `history` field is kept in sync for 1.0 clients.
  """

  alias AshA2A.Protocol.{Artifact, Message, TimelineEntry}
  alias AshA2A.Protocol.Task, as: T
  alias AshA2A.Protocol.Task.Status

  @doc "The generation of a freshly created task."
  @spec initial() :: pos_integer()
  def initial, do: 1

  @doc "The task's current generation."
  @spec generation_of(T.t()) :: non_neg_integer()
  def generation_of(%{generation: gen}) when is_integer(gen), do: gen
  def generation_of(_task), do: initial()

  @doc """
  Records an agent status: bumps generation by 1, sets `task.status`, appends a
  `{:status, status}` timeline entry stamped with the new generation, and
  mirrors `status.message` (when present) into the legacy `history`.
  """
  @spec append_status(T.t(), Status.t()) :: T.t()
  def append_status(task, %Status{} = status) do
    gen = generation_of(task) + 1

    %{
      task
      | status: status,
        generation: gen,
        timeline: cap_timeline(timeline_of(task) ++ [entry({:status, status}, gen)], cap()),
        history: sync_history(task.history, status.message)
    }
  end

  @doc """
  Records a client message: bumps generation by 1, appends a `{:message, m}`
  timeline entry and appends the message to the legacy `history`.
  """
  @spec append_message(T.t(), Message.t()) :: T.t()
  def append_message(task, %Message{} = message) do
    gen = generation_of(task) + 1

    %{
      task
      | generation: gen,
        timeline: cap_timeline(timeline_of(task) ++ [entry({:message, message}, gen)], cap()),
        history: sync_history(task.history, message)
    }
  end

  @doc """
  Records an artifact add/update: bumps generation by 1. `start_generation`
  is set the first time an artifact id is seen (preserved afterwards);
  `end_generation` is set when `completed?` is true. A chunk whose id is
  already present follows append semantics (parts concatenated). A new
  artifact without a role is a client-written artifact only if the caller set
  `role: :user`; this function never overwrites an explicit role.

  Returns `{task, artifact}` with the stored (stamped) artifact.
  """
  @spec record_artifact(T.t(), Artifact.t(), boolean()) :: {T.t(), Artifact.t()}
  def record_artifact(task, %Artifact{} = artifact, completed?) do
    gen = generation_of(task) + 1
    existing = Enum.find(task.artifacts, &(&1.artifact_id == artifact.artifact_id))

    stored =
      case existing do
        nil ->
          %{artifact | start_generation: gen, end_generation: end_gen(nil, gen, completed?)}

        prior ->
          %{
            prior
            | parts: prior.parts ++ artifact.parts,
              metadata: Map.merge(prior.metadata || %{}, artifact.metadata || %{}),
              start_generation: prior.start_generation || gen,
              end_generation: end_gen(prior.end_generation, gen, completed?)
          }
      end

    artifacts =
      case existing do
        nil ->
          task.artifacts ++ [stored]

        _ ->
          Enum.map(
            task.artifacts,
            &if(&1.artifact_id == stored.artifact_id, do: stored, else: &1)
          )
      end

    {%{task | generation: gen, artifacts: artifacts}, stored}
  end

  @max_guard 9_223_372_036_854_775_807

  @doc """
  True when `expected` is a valid guard (non-negative integer within int64)
  that is, a `nil` guard, or equals the task's generation. Total: any other
  term (float, negative, oversized, string, ...) is a mismatch, never a raise.
  """
  @spec matches?(T.t(), term()) :: boolean()
  def matches?(_task, nil), do: true

  def matches?(task, expected) when is_integer(expected) and expected >= 0,
    do: valid_guard?(expected) and generation_of(task) == expected

  def matches?(_task, _invalid), do: false

  @doc """
  True only for a non-negative integer no greater than 2^63 - 1. `nil` (no
  guard) is not a valid guard value; callers treat `nil` as "absent" first.
  """
  @spec valid_guard?(term()) :: boolean()
  def valid_guard?(value) when is_integer(value), do: value >= 0 and value <= @max_guard
  def valid_guard?(_value), do: false

  @doc """
  Truncates the timeline to the last `n` entries (nil keeps all, 0 none).
  """
  @spec truncate_timeline(T.t(), non_neg_integer() | nil) :: T.t()
  def truncate_timeline(task, nil), do: task
  def truncate_timeline(task, 0), do: %{task | timeline: []}

  def truncate_timeline(task, n) when is_integer(n) and n > 0 do
    %{task | timeline: Enum.take(timeline_of(task), -n)}
  end

  def truncate_timeline(task, _), do: task

  defp entry(entry, gen), do: %TimelineEntry{entry: entry, generation: gen}

  defp timeline_of(%{timeline: tl}) when is_list(tl), do: tl
  defp timeline_of(_), do: []

  defp end_gen(prior, _gen, false), do: prior
  defp end_gen(_prior, gen, true), do: gen

  defp sync_history(history, nil), do: history

  defp sync_history(history, %Message{message_id: id} = message) do
    case List.last(history) do
      %Message{message_id: ^id} when not is_nil(id) -> history
      _ -> cap_history(history ++ [message], cap())
    end
  end

  @default_cap 10_000
  @marker_key "ash_a2a_history_truncated"

  @doc """
  The configured cap on `history` / `timeline` length
  (`config :ash_a2a, :history_cap, n`; default #{@default_cap}; values below 3
  fall back to the default).
  """
  @spec cap() :: pos_integer()
  def cap do
    case Application.get_env(:ash_a2a, :history_cap, @default_cap) do
      n when is_integer(n) and n >= 3 -> n
      _ -> @default_cap
    end
  end

  @doc """
  Bounds a history list to `cap` entries: keeps the first message, a typed
  marker message (`metadata["#{@marker_key}"]` = total dropped count) and the
  newest `cap - 2` entries. Lists within the cap are returned unchanged.

      iex> msgs = for i <- 1..6, do: %AshA2A.Protocol.Message{role: :user, parts: [], message_id: "m\#{i}"}
      iex> out = AshA2A.Protocol.Task.Generation.cap_history(msgs, 4)
      iex> Enum.map(out, & &1.message_id)
      ["m1", nil, "m5", "m6"]
      iex> Enum.at(out, 1).metadata["#{@marker_key}"]
      3
  """
  @spec cap_history([Message.t()], pos_integer()) :: [Message.t()]
  def cap_history(history, cap) when length(history) <= cap, do: history

  def cap_history([first | rest], cap) do
    {prior_dropped, rest} =
      case rest do
        [%Message{metadata: %{@marker_key => n}} | tail] when is_integer(n) -> {n, tail}
        _ -> {0, rest}
      end

    keep = cap - 2
    dropped = prior_dropped + max(length(rest) - keep, 0)
    marker = %Message{role: :agent, parts: [], metadata: %{@marker_key => dropped}}
    [first, marker | Enum.take(rest, -keep)]
  end

  defp cap_timeline(timeline, cap), do: Enum.take(timeline, -cap)
end
