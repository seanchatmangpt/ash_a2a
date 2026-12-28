# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.MemoryClaimStore do
  @behaviour AshA2A.C2.ClaimStore
  @spec start_link() :: Agent.on_start()
  def start_link, do: Agent.start_link(fn -> %{claims: %{}, fence: -1} end, name: __MODULE__)

  @impl true
  def claim(d, g) when is_integer(g) and g >= 0 do
    caller = self()

    Agent.get_and_update(__MODULE__, fn s ->
      cond do
        g < s.fence ->
          {{:error, :stale_generation}, s}

        Map.has_key?(s.claims, d) ->
          {{:error, :already_claimed}, s}

        true ->
          {:ok, %{s | claims: Map.put(s.claims, d, {g, {:claimed, caller}}), fence: g}}
      end
    end)
  end

  def claim(_d, _g), do: {:error, :invalid_generation}

  @impl true
  def complete(d, r) do
    caller = self()

    Agent.get_and_update(__MODULE__, fn s ->
      case Map.get(s.claims, d) do
        {_, {:completed, prior}} ->
          {{:error, {:already_complete, prior}}, s}

        {g, {:claimed, ^caller}} ->
          {:ok, %{s | claims: Map.put(s.claims, d, {g, {:completed, r}})}}

        _ ->
          {{:error, :not_claim_owner}, s}
      end
    end)
  end
end
