# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Semantic.Episode.Envelope do
  @moduledoc """
  A handle to one admitted resource envelope (RFC-SA2A-002 §83, §127, §132).

  The handle carries identity only. Ceilings and consumption live in
  `AshA2A.Semantic.Episode.Ledger`, the single source of truth, so an edited
  or stale copy of a handle (for example one captured before an episode
  consumed the envelope) can never be spent as if it were fresh: every spend,
  delegation and reissue reads the ledger, never the handle.

  `authority` is structurally `:none`: an envelope is budget, never
  permission (`Budget ⇏ Authority`).
  """

  @enforce_keys [:id, :issued_by]
  defstruct [:id, :issued_by, :parent_id, authority: :none]

  @type t :: %__MODULE__{
          id: String.t(),
          issued_by: term(),
          parent_id: String.t() | nil,
          authority: :none
        }
end

defmodule AshA2A.Semantic.Episode.Ledger do
  @moduledoc """
  Serialized, authoritative accounting for `AshA2A.Semantic.Episode`
  envelopes.

  Every mutation is one `transact/2` call executed inside this process, so a
  check-and-debit (spend, delegation, reissue) is atomic across concurrent
  episodes sharing an envelope: two episodes cannot both spend the last unit.

  The process is started on first use (unlinked, registered) rather than by
  the application supervisor. If it is unavailable, or a transaction raises,
  the caller receives a typed `:episode_ledger_unavailable` refusal -- an
  unreadable ledger is never read as headroom. A restarted ledger knows no
  envelope, so every previously issued handle fails closed as
  `:episode_envelope_unknown`.

  Entries are capped at `config :ash_a2a, :max_entries` (default 100_000);
  the oldest by insertion order are evicted, and an evicted handle fails
  closed as `:episode_envelope_unknown`.
  """

  use GenServer

  @call_timeout 30_000
  @default_max_entries 100_000

  @doc false
  def __sa2a_refusal_codes__, do: %{episode_ledger_unavailable: :blocked_resource}

  @doc "Starts the registered ledger if it is not running."
  @spec ensure_started() :: {:ok, pid()} | {:error, map()}
  def ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case GenServer.start(__MODULE__, :ok, name: __MODULE__) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> unavailable(reason)
        end

      pid ->
        {:ok, pid}
    end
  end

  @doc "The ledger entry for `id`."
  @spec fetch(String.t()) :: {:ok, map()} | {:error, map()}
  def fetch(id), do: call({:fetch, id})

  @doc "Registers a new entry. Refuses a duplicate id."
  @spec register(map()) :: :ok | {:error, map()}
  def register(%{id: id} = entry) when is_binary(id), do: call({:register, entry})

  @doc """
  Runs `fun.(%{id => entry})` atomically for the existing entries `ids`.

  `fun` returns `{:ok, %{id => entry}, reply}` (entries to write, new or
  updated) or `{:error, refusal}` (nothing is written). Returns
  `{:ok, reply}` or the refusal.
  """
  @spec transact([String.t()], (map() -> {:ok, map(), term()} | {:error, map()})) ::
          {:ok, term()} | {:error, map()}
  def transact(ids, fun) when is_list(ids) and is_function(fun, 1),
    do: call({:transact, ids, fun})

  defp call(message) do
    with {:ok, pid} <- ensure_started() do
      GenServer.call(pid, message, @call_timeout)
    end
  catch
    :exit, reason -> unavailable(reason)
  end

  defp unavailable(reason),
    do:
      {:error,
       %{code: :episode_ledger_unavailable, detail: inspect(reason, limit: 10), resource: nil}}

  @impl true
  def init(:ok) do
    max =
      case Application.get_env(:ash_a2a, :max_entries, @default_max_entries) do
        n when is_integer(n) and n > 0 -> n
        _ -> @default_max_entries
      end

    {:ok, %{entries: %{}, order: :queue.new(), max: max}}
  end

  @impl true
  def handle_call({:fetch, id}, _from, %{entries: entries} = state) do
    case Map.fetch(entries, id) do
      {:ok, entry} -> {:reply, {:ok, entry}, state}
      :error -> {:reply, unknown(id), state}
    end
  end

  def handle_call({:register, %{id: id} = entry}, _from, %{entries: entries} = state) do
    if Map.has_key?(entries, id),
      do: {:reply, {:error, %{code: :episode_envelope_unknown, detail: {:duplicate, id}}}, state},
      else: {:reply, :ok, put_entries(state, %{id => entry})}
  end

  def handle_call({:transact, ids, fun}, _from, %{entries: entries} = state) do
    case Enum.reject(ids, &Map.has_key?(entries, &1)) do
      [] ->
        try do
          case fun.(Map.take(entries, ids)) do
            {:ok, writes, reply} when is_map(writes) ->
              {:reply, {:ok, reply}, put_entries(state, writes)}

            {:error, %{code: _} = refusal} ->
              {:reply, {:error, refusal}, state}

            other ->
              {:reply, unavailable({:malformed_transaction, other}), state}
          end
        rescue
          exception ->
            {:reply, unavailable(AshA2A.Transport.SafeError.redact(exception)), state}
        end

      [missing | _] ->
        {:reply, unknown(missing), state}
    end
  end

  # Writes entries, enqueueing new ids by insertion order, then evicts the
  # oldest ids while the ledger exceeds `max`.
  defp put_entries(%{entries: entries, order: order, max: max}, writes) do
    order =
      writes
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(entries, &1))
      |> Enum.reduce(order, &:queue.in/2)

    evict(%{entries: Map.merge(entries, writes), order: order, max: max})
  end

  defp evict(%{entries: entries, order: order, max: max} = state) do
    if map_size(entries) > max do
      case :queue.out(order) do
        {{:value, oldest}, rest} ->
          evict(%{state | entries: Map.delete(entries, oldest), order: rest})

        {:empty, _} ->
          state
      end
    else
      state
    end
  end

  defp unknown(id),
    do:
      {:error,
       %{
         code: :episode_envelope_unknown,
         detail: "no envelope #{inspect(id)} was issued by this runtime's ledger",
         resource: nil
       }}
end
