# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.MemoryClaimStore do
  @behaviour AshA2A.C2.ClaimStore
  @spec start_link() :: Agent.on_start()
  def start_link, do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  @impl true
  def claim(d, g),
    do:
      Agent.get_and_update(__MODULE__, fn s ->
        if Map.has_key?(s, d),
          do: {{:error, :already_claimed}, s},
          else: {:ok, Map.put(s, d, {g, :claimed})}
      end)

  @impl true
  def complete(d, r),
    do:
      Agent.get_and_update(__MODULE__, fn s ->
        case Map.get(s, d) do
          {_, {:completed, prior}} -> {{:error, {:already_complete, prior}}, s}
          {g, _} -> {:ok, Map.put(s, d, {g, {:completed, r}})}
          nil -> {:ok, Map.put(s, d, {0, {:completed, r}})}
        end
      end)
end
