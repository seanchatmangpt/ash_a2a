# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.EffectClaimStore.Memory do
  use Agent
  @behaviour AshA2A.ConsequenceKernel.EffectClaimStore
  alias AshA2A.ConsequenceKernel.Claims.Transition, as: ClaimTransition
  alias AshA2A.ConsequenceKernel.Claims.EffectClaim

  @default_max_entries 100_000

  @doc """
  Starts the store. Options besides Agent options:

    * `:max_entries` - claim cap (default #{@default_max_entries}); at cap `put/2`
      returns `{:error, :effect_claim_store_full}`; nothing is evicted to make room.
    * `:ttl_ms` - when set, claims whose `issued_at_ms` is older than the TTL are
      pruned (with their effect index and receipts) before the cap is checked.
      Default `:infinity` (no pruning; claims are idempotency evidence).
  """
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    {max, opts} = Keyword.pop(opts, :max_entries, @default_max_entries)
    {ttl, opts} = Keyword.pop(opts, :ttl_ms, :infinity)

    Agent.start_link(
      fn -> %{claims: %{}, effects: %{}, receipts: %{}, max: max, ttl: ttl} end,
      opts
    )
  end

  defp prune(%{ttl: :infinity} = s), do: s

  defp prune(%{ttl: ttl} = s) do
    cutoff = System.system_time(:millisecond) - ttl

    expired =
      for {id, %{issued_at_ms: at}} <- s.claims, is_integer(at), at < cutoff, do: id

    Enum.reduce(expired, s, fn id, acc ->
      eid = acc.claims[id].effect_id

      %{
        acc
        | claims: Map.delete(acc.claims, id),
          effects: Map.delete(acc.effects, eid),
          receipts: Map.delete(acc.receipts, id)
      }
    end)
  end

  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec put(GenServer.server(), struct()) :: :ok | {:error, term()}
  def put(pid, %EffectClaim{} = c),
    do:
      Agent.get_and_update(pid, fn s ->
        s = prune(s)

        cond do
          map_size(s.claims) >= s.max and not Map.has_key?(s.claims, c.claim_id) and
              not Map.has_key?(s.effects, c.effect_id) ->
            {{:error, :effect_claim_store_full}, s}

          Map.has_key?(s.claims, c.claim_id) ->
            {{:error, :effect_claim_duplicate}, s}

          Map.has_key?(s.effects, c.effect_id) ->
            {{:error, :effect_already_claimed}, s}

          true ->
            n =
              s
              |> put_in([:claims, c.claim_id], c)
              |> put_in([:effects, c.effect_id], c.claim_id)
              |> put_in([:receipts, c.claim_id], [])

            {:ok, n}
        end
      end)

  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec fetch(GenServer.server(), binary()) :: {:ok, struct()} | :not_found
  def fetch(pid, id),
    do:
      Agent.get(pid, fn s ->
        case Map.fetch(s.claims, id) do
          {:ok, c} -> {:ok, c}
          :error -> :not_found
        end
      end)

  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec fetch_effect(GenServer.server(), binary()) :: {:ok, struct()} | :not_found
  def fetch_effect(pid, id),
    do:
      Agent.get(pid, fn s ->
        case Map.fetch(s.effects, id) do
          {:ok, cid} ->
            case Map.fetch(s.claims, cid) do
              {:ok, c} -> {:ok, c}
              :error -> :not_found
            end

          :error ->
            :not_found
        end
      end)

  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec transition(GenServer.server(), binary(), atom(), atom()) :: :ok | {:error, term()}
  def transition(pid, id, from, to),
    do:
      Agent.get_and_update(pid, fn s ->
        case Map.fetch(s.claims, id) do
          {:ok, c} ->
            if c.state == from do
              case ClaimTransition.admit(from, to) do
                :ok ->
                  {:ok, put_in(s, [:claims, id], %{c | state: to})}

                {:error, :effect_claim_transition_refused} ->
                  {{:error, :effect_claim_transition_refused}, s}
              end
            else
              {{:error, :effect_claim_transition_refused}, s}
            end

          :error ->
            {{:error, :effect_claim_transition_refused}, s}
        end
      end)

  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec append_receipt(GenServer.server(), binary(), map()) :: :ok | {:error, term()}
  def append_receipt(pid, id, r) when is_map(r),
    do:
      Agent.get_and_update(pid, fn s ->
        if Map.has_key?(s.claims, id),
          do: {:ok, put_in(s, [:receipts, id], Map.get(s.receipts, id, []) ++ [r])},
          else: {{:error, :effect_claim_not_found}, s}
      end)

  @doc false
  @impl AshA2A.ConsequenceKernel.EffectClaimStore
  @spec receipts(GenServer.server(), binary()) :: {:ok, [map()]} | :not_found
  def receipts(pid, id),
    do:
      Agent.get(pid, fn s ->
        if Map.has_key?(s.claims, id), do: {:ok, Map.get(s.receipts, id, [])}, else: :not_found
      end)
end
