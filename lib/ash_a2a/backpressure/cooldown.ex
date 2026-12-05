defmodule AshA2A.Backpressure.Cooldown do
  @moduledoc """
  TTL cooldown lease, **node-local**: visible to every process on the node that
  wrote it via lock-free `:persistent_term` reads (same publish pattern as
  `AshA2A.KillSwitch`). It is not replicated to other nodes. `cooldown_until_ms`
  is on this node's monotonic clock, which is meaningless on any other node and
  is not wall-clock time; values must never be compared across nodes. A lease
  can only be extended, never shortened, and expires by TTL; it has no reset
  path, so KillSwitch's authority-gated reset is untouched.
  """

  @spec lease(term(), pos_integer(), keyword()) :: {:ok, integer()}
  def lease(key, ttl_ms, opts \\ []) when is_integer(ttl_ms) and ttl_ms > 0 do
    name = Keyword.get(opts, :name, __MODULE__)
    now = Keyword.get(opts, :now_ms, now_ms())
    pkey = term_key(name, key)

    # Lock scoped to this node only: the lease is node-local state.
    :global.trans(
      {{__MODULE__, pkey}, self()},
      fn ->
        until = max(now + ttl_ms, :persistent_term.get(pkey, 0))
        if :persistent_term.get(pkey, nil) != until, do: :persistent_term.put(pkey, until)
        {:ok, until}
      end,
      [node()]
    )
  end

  @doc "`{:cooling, cooldown_until_ms}` while active (node-local monotonic), else `:clear`. Lock-free."
  @spec status(term(), keyword()) :: {:cooling, integer()} | :clear
  def status(key, opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    now = Keyword.get(opts, :now_ms, now_ms())

    case :persistent_term.get(term_key(name, key), 0) do
      until when until > now -> {:cooling, until}
      _ -> :clear
    end
  end

  @spec now_ms() :: integer()
  def now_ms, do: System.monotonic_time(:millisecond)

  defp term_key(name, key), do: {__MODULE__, :cooldown, name, key}
end
