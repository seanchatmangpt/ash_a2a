# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.PreparedEffectStore.Memory do
  use Agent
  @behaviour AshA2A.ConsequenceKernel.PreparedEffectStore

  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Transition

  @default_max_entries 100_000

  @doc """
  Starts the store. `:max_entries` (default #{@default_max_entries}) caps each of
  records, requests and effects; at cap new keys are refused with
  `{:error, :prepared_store_full}`, never evicted. Records carry no timestamps,
  so no TTL pruning applies here.
  """
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    {max, opts} = Keyword.pop(opts, :max_entries, @default_max_entries)

    Agent.start_link(
      fn -> %{records: %{}, requests: %{}, effects: %{}, max: max} end,
      opts
    )
  end

  @doc false
  @impl AshA2A.ConsequenceKernel.PreparedEffectStore
  @spec put(GenServer.server(), map()) :: :ok | {:error, term()}
  def put(pid, %{digest: digest} = record) do
    Agent.get_and_update(pid, fn state ->
      cond do
        Map.has_key?(state.records, digest) ->
          {{:error, :prepared_duplicate}, state}

        map_size(state.records) >= state.max ->
          {{:error, :prepared_store_full}, state}

        true ->
          {:ok, put_in(state, [:records, digest], Map.put(record, :outcome, nil))}
      end
    end)
  end

  @doc false
  @impl AshA2A.ConsequenceKernel.PreparedEffectStore
  @spec fetch(GenServer.server(), binary()) :: {:ok, map()} | :not_found
  def fetch(pid, digest) do
    Agent.get(pid, fn state ->
      case Map.fetch(state.records, digest) do
        {:ok, record} -> {:ok, record}
        :error -> :not_found
      end
    end)
  end

  @doc false
  @impl AshA2A.ConsequenceKernel.PreparedEffectStore
  @spec transition(GenServer.server(), binary(), atom(), atom()) :: :ok | {:error, term()}
  def transition(pid, digest, from, to) do
    Agent.get_and_update(pid, fn state ->
      case Map.fetch(state.records, digest) do
        {:ok, %{state: ^from}} ->
          case Transition.admit(from, to) do
            :ok ->
              {:ok, put_in(state, [:records, digest, :state], to)}

            {:error, :prepared_transition_refused} ->
              {{:error, :prepared_transition_refused}, state}
          end

        {:ok, _record} ->
          {{:error, :prepared_transition_refused}, state}

        :error ->
          {{:error, :prepared_transition_refused}, state}
      end
    end)
  end

  @doc false
  @impl AshA2A.ConsequenceKernel.PreparedEffectStore
  @spec claim_request(GenServer.server(), binary(), term()) :: :ok | {:error, term()}
  def claim_request(pid, id, owner), do: claim(pid, :requests, id, owner)

  @doc false
  @impl AshA2A.ConsequenceKernel.PreparedEffectStore
  @spec claim_effect(GenServer.server(), binary(), term()) :: :ok | {:error, term()}
  def claim_effect(pid, id, owner), do: claim(pid, :effects, id, owner)

  @doc false
  @impl AshA2A.ConsequenceKernel.PreparedEffectStore
  @spec complete(GenServer.server(), binary(), term()) :: :ok | {:error, term()}
  def complete(pid, digest, outcome) do
    Agent.get_and_update(pid, fn state ->
      case Map.fetch(state.records, digest) do
        {:ok, %{state: :completed}} ->
          {:ok, put_in(state, [:records, digest, :outcome], outcome)}

        {:ok, _record} ->
          {{:error, :prepared_not_completed}, state}

        :error ->
          {{:error, :prepared_record_missing}, state}
      end
    end)
  end

  defp claim(pid, key, id, owner) do
    Agent.get_and_update(pid, fn state ->
      case get_in(state, [key, id]) do
        nil when map_size(:erlang.map_get(key, state)) >= state.max ->
          {{:error, :prepared_store_full}, state}

        nil ->
          {:ok, put_in(state, [key, id], owner)}

        ^owner ->
          {:ok, state}

        _ ->
          {{:error, :claim_conflict}, state}
      end
    end)
  end
end
