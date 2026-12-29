defmodule AshA2A.Email.TokenLedger do
  @moduledoc """
  Single-use ledger for email reply tokens plus a bounded per-sender rate limiter.

  State is owned by one GenServer, so `reserve/4` is atomic: all `(brief_id, n, token)` keys
  of one reply are consumed together or not at all.

    * First use of every key -> `:ok` (keys are consumed, tied to the inbound `message_id`).
    * Any key already consumed -> `{:error, :already_consumed}`, except an exact replay: a
      non-nil `message_id` identical to the one that consumed every key returns
      `{:replay, cached_body | nil}` so the caller can answer idempotently without
      re-dispatching.
    * Capacity: past `:max_entries` consumed keys, new reservations are refused
      (`{:error, :ledger_full}`); eviction would silently re-open replay.

  Rate limit: `rate_check/4` allows at most `max` hits per sender per `window_ms` (sliding,
  timestamps pruned on every call, so memory is bounded by `max` per active sender).

  Authentication and this ledger confer no authority; dispatch stays behind the kernel/grant.

  Options: `:name`, `:max_entries` (default 100_000), `:now` (zero-arity ms clock, default
  monotonic).
  """

  use GenServer

  @type ledger :: GenServer.server()

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    gen_opts = if opts[:name], do: [name: opts[:name]], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Atomically consume `[{n, token}]` for `brief_id`."
  @spec reserve(ledger(), String.t(), [{integer(), term()}], String.t() | nil) ::
          :ok | {:replay, map() | nil} | {:error, :already_consumed | :ledger_full}
  def reserve(ledger, brief_id, pairs, message_id),
    do: GenServer.call(ledger, {:reserve, brief_id, pairs, message_id})

  @doc "Cache the response body for an idempotent replay of `message_id`."
  @spec record_result(ledger(), String.t(), String.t() | nil, map()) :: :ok
  def record_result(_ledger, _brief_id, nil, _body), do: :ok

  def record_result(ledger, brief_id, message_id, body),
    do: GenServer.call(ledger, {:record, brief_id, message_id, body})

  @doc "Sliding-window rate check for `sender`."
  @spec rate_check(ledger(), String.t(), pos_integer(), pos_integer()) ::
          :ok | {:error, :rate_limited}
  def rate_check(ledger, sender, max, window_ms),
    do: GenServer.call(ledger, {:rate, sender, max, window_ms})

  # -- server ------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       consumed: %{},
       results: %{},
       hits: %{},
       calls: 0,
       max: Keyword.get(opts, :max_entries, 100_000),
       now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)
     }}
  end

  @impl GenServer
  def handle_call({:reserve, brief_id, pairs, mid}, _from, st) do
    # Hold/reject replies approve zero tokens; record a per-message sentinel so replays hit dedup.
    keys =
      if pairs == [] and is_binary(mid) do
        [{brief_id, :__envelope__, mid}]
      else
        Enum.map(pairs, fn {n, token} -> {brief_id, n, token} end)
      end

    used = Enum.filter(keys, &Map.has_key?(st.consumed, &1))

    cond do
      used == [] ->
        if map_size(st.consumed) + length(keys) > st.max do
          {:reply, {:error, :ledger_full}, st}
        else
          consumed = Enum.reduce(keys, st.consumed, &Map.put(&2, &1, mid))
          {:reply, :ok, %{st | consumed: consumed}}
        end

      is_binary(mid) and length(used) == length(keys) and
          Enum.all?(used, &(Map.fetch!(st.consumed, &1) == mid)) ->
        {:reply, {:replay, Map.get(st.results, {brief_id, mid})}, st}

      true ->
        {:reply, {:error, :already_consumed}, st}
    end
  end

  # The result cache is bounded like `consumed`. Declining to cache only degrades an exact
  # replay to `{:replay, nil}`; it never re-opens a consumed token.
  def handle_call({:record, brief_id, mid, body}, _from, st) do
    key = {brief_id, mid}

    if Map.has_key?(st.results, key) or map_size(st.results) < st.max do
      {:reply, :ok, %{st | results: Map.put(st.results, key, body)}}
    else
      {:reply, :ok, st}
    end
  end

  def handle_call({:rate, sender, max, window_ms}, _from, st) do
    now = st.now.()
    st = prune_hits(st, now)
    entry = Map.get(st.hits, sender, %{ts: [], exp: 0, last: now})
    recent = Enum.filter(entry.ts, &(now - &1 < window_ms))
    exp = Kernel.max(entry.exp, now + window_ms)

    if length(recent) >= max do
      {:reply, {:error, :rate_limited},
       %{st | hits: Map.put(st.hits, sender, %{entry | ts: recent, exp: exp})}}
    else
      {:reply, :ok,
       %{st | hits: Map.put(st.hits, sender, %{ts: [now | recent], exp: exp, last: now})}}
    end
  end

  # Sender is attacker-controlled. Each sender carries its own expiry (the largest
  # now + window_ms seen for it), so pruning is correct whatever window each caller used.
  # Pruning runs only while the table exceeds the cap, at most once per @prune_every
  # calls (or immediately past 2x the cap, a hard bound); if live senders still exceed
  # the cap, the least recently hit are evicted down to it.
  @max_tracked_senders 10_000
  @prune_every 256
  defp prune_hits(%{hits: hits} = st, now) when map_size(hits) > @max_tracked_senders do
    calls = Map.get(st, :calls, 0)

    if calls == 0 or calls >= @prune_every or map_size(hits) > 2 * @max_tracked_senders do
      evicted = hits |> Map.reject(fn {_s, e} -> e.exp <= now end) |> evict_oldest()
      next_calls = if map_size(evicted) < @max_tracked_senders, do: 0, else: 1
      %{st | hits: evicted, calls: next_calls}
    else
      %{st | calls: calls + 1}
    end
  end

  defp prune_hits(st, _now), do: st

  defp evict_oldest(hits) when map_size(hits) <= @max_tracked_senders, do: hits

  defp evict_oldest(hits) do
    hits
    |> Enum.sort_by(fn {_s, e} -> e.last end, :desc)
    |> Enum.take(@max_tracked_senders)
    |> Map.new()
  end
end
