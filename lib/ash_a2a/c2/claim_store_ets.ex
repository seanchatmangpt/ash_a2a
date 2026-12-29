# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ClaimStoreETS do
  use GenServer

  @default_max_entries 10_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @impl GenServer
  def init(opts) do
    table = :ets.new(__MODULE__, [:set, :protected])
    max_entries = Keyword.get(opts, :max_entries, @default_max_entries)
    {:ok, %{table: table, monitors: %{}, max_entries: max_entries, floor: -1}}
  end

  @call_timeout 5_000

  @spec start_link(keyword()) :: GenServer.on_start()

  @spec claim(GenServer.server(), term(), term()) ::
          :ok
          | {:error,
             :already_claimed | :invalid_generation | :stale_generation | {:already_complete, term()}}
  def claim(server, digest, generation),
    do: GenServer.call(server, {:claim, digest, generation}, @call_timeout)

  @spec complete(GenServer.server(), term(), term()) ::
          :ok | {:error, :already_complete | :not_claim_owner | :claim_monitor_mismatch}
  def complete(server, digest, result),
    do: GenServer.call(server, {:complete, digest, result}, @call_timeout)

  @impl GenServer
  def handle_call({:claim, d, g}, {caller_pid, _tag}, state) when is_integer(g) and g >= 0 do
    case :ets.lookup(state.table, d) do
      [] when g <= state.floor ->
        {:reply, {:error, :stale_generation}, state}

      [] ->
        {:reply, :ok, acquire_claim(state, d, g, caller_pid)}

      [{^d, {:released, prev_g, _ts}}] when g > prev_g ->
        {:reply, :ok, acquire_claim(state, d, g, caller_pid)}

      [{^d, {:claimed, ^g, _owner, _mref}}] ->
        {:reply, {:error, :already_claimed}, state}

      [{^d, {:complete, _ts, r}}] ->
        {:reply, {:error, {:already_complete, r}}, state}

      _ ->
        {:reply, {:error, :stale_generation}, state}
    end
  end

  def handle_call({:claim, _d, _g}, _from, state),
    do: {:reply, {:error, :invalid_generation}, state}

  def handle_call({:complete, d, r}, {caller_pid, _tag}, state) do
    case :ets.lookup(state.table, d) do
      [{^d, {:claimed, g, ^caller_pid, mref}}] ->
        case Map.get(state.monitors, mref) do
          {^d, ^caller_pid, ^g} ->
            Process.demonitor(mref, [:flush])
            :ets.insert(state.table, {d, {:complete, System.monotonic_time(), r}})
            {:reply, :ok, %{state | monitors: Map.delete(state.monitors, mref)}}

          _ ->
            {:reply, {:error, :claim_monitor_mismatch}, state}
        end

      [{^d, {:complete, _ts, _prev_r}}] ->
        {:reply, {:error, :already_complete}, state}

      _ ->
        {:reply, {:error, :not_claim_owner}, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, mref, :process, pid, _reason}, state) do
    case Map.pop(state.monitors, mref) do
      {{d, ^pid, g}, monitors} ->
        case :ets.lookup(state.table, d) do
          [{^d, {:claimed, ^g, ^pid, ^mref}}] ->
            :ets.insert(
              state.table,
              {d, {:released, g, System.unique_integer([:monotonic])}}
            )

            floor = maybe_evict_released(state.table, state.max_entries, state.floor)
            {:noreply, %{state | monitors: monitors, floor: floor}}

          _ ->
            {:noreply, %{state | monitors: monitors}}
        end

      {nil, _monitors} ->
        {:noreply, state}
    end
  end

  defp acquire_claim(state, d, g, caller_pid) do
    mref = Process.monitor(caller_pid)
    :ets.insert(state.table, {d, {:claimed, g, caller_pid, mref}})
    %{state | monitors: Map.put(state.monitors, mref, {d, caller_pid, g})}
  end

  # Bounded eviction of released tombstones: when the table exceeds max_entries,
  # drop the oldest released entry (lowest monotonic stamp). Deterministic, lazy,
  # runs on the write path (release). Claimed entries are never evicted.
  # Returns the updated high-water floor: max(floor, evicted generation).
  # Complete rows are never evicted (the already_complete guard must persist).
  defp maybe_evict_released(table, max_entries, floor) do
    if :ets.info(table, :size) > max_entries do
      oldest =
        :ets.foldl(
          fn
            {k, {:released, g, ts}}, nil -> {k, g, ts}
            {k, {:released, g, ts}}, {_bk, _bg, bts} when ts < bts -> {k, g, ts}
            _other, acc -> acc
          end,
          nil,
          table
        )

      case oldest do
        {k, g, _ts} ->
          :ets.delete(table, k)
          max(floor, g)

        nil ->
          floor
      end
    else
      floor
    end
  end
end
