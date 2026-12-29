defmodule AshA2A.Backpressure.Queue do
  @moduledoc """
  Bounded shedding queue (default 64 total, per-key cap) over
  `AshA2A.A2ATransport.PushQueue`. Over-cap work is shed with the typed
  `{:error, :bridge_queue_full, queue}` and every shed is counted (never silent).
  """
  alias AshA2A.A2ATransport.PushQueue

  @default_max 64
  @default_key_cap 8

  defstruct pq: PushQueue.new(),
            max_pending: @default_max,
            key_cap: @default_key_cap,
            accepted: 0,
            shed_key_cap: 0,
            shed_total_cap: 0

  @type t :: %__MODULE__{}

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    max_pending =
      opts |> Keyword.get(:max_pending, @default_max) |> validate_pos_int!(:max_pending)

    key_cap = opts |> Keyword.get(:key_cap, @default_key_cap) |> validate_pos_int!(:key_cap)

    %__MODULE__{
      max_pending: max_pending,
      key_cap: key_cap
    }
  end

  @spec enqueue(t(), term(), term(), (term() -> {:ok, reference()} | :error)) ::
          {:ok, t()}
          | {:error, :bridge_queue_full, t()}
  def enqueue(%__MODULE__{} = q, key, job, start_fun) do
    validate_pos_int!(q.max_pending, :max_pending)
    validate_pos_int!(q.key_cap, :key_cap)
    prev_pending = PushQueue.pending(q.pq)

    case PushQueue.enqueue(q.pq, key, job, start_fun, q.key_cap, q.max_pending) do
      {pq, :ok} ->
        accepted =
          if PushQueue.pending(pq) > prev_pending,
            do: q.accepted + 1,
            else: q.accepted

        {:ok, %{q | pq: pq, accepted: accepted}}

      {pq, :dropped} ->
        {:error, :bridge_queue_full, %{q | pq: pq, shed_key_cap: q.shed_key_cap + 1}}

      {pq, {:error, :queue_full}} ->
        {:error, :bridge_queue_full, %{q | pq: pq, shed_total_cap: q.shed_total_cap + 1}}
    end
  end

  @spec down(t(), reference(), (term() -> {:ok, reference()} | :error)) :: t()
  def down(%__MODULE__{} = q, ref, start_fun),
    do: %{q | pq: PushQueue.down(q.pq, ref, start_fun)}

  @doc "Telemetry counters: depth and shed totals."
  @spec stats(t()) :: %{
          depth: non_neg_integer(),
          accepted: non_neg_integer(),
          shed: non_neg_integer(),
          shed_key_cap: non_neg_integer(),
          shed_total_cap: non_neg_integer()
        }
  def stats(%__MODULE__{} = q) do
    %{
      depth: PushQueue.pending(q.pq),
      accepted: q.accepted,
      shed: q.shed_key_cap + q.shed_total_cap,
      shed_key_cap: q.shed_key_cap,
      shed_total_cap: q.shed_total_cap
    }
  end

  defp validate_pos_int!(value, _name) when is_integer(value) and value > 0, do: value

  defp validate_pos_int!(value, name) do
    raise ArgumentError,
          "expected #{inspect(name)} to be a positive integer, got: #{inspect(value)}"
  end
end
