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
    now = fetch_now_ms!(opts)
    pkey = term_key(name, key)

    # Lock scoped to this node only: the lease is node-local state.
    :global.trans(
      {{__MODULE__, pkey}, self()},
      fn ->
        current = :persistent_term.get(pkey, :undefined)

        until =
          case current do
            existing when is_integer(existing) -> max(now + ttl_ms, existing)
            :undefined -> now + ttl_ms
          end

        if current != until, do: :persistent_term.put(pkey, until)
        {:ok, until}
      end,
      [node()]
    )
  end

  @doc "`{:cooling, cooldown_until_ms}` while active (node-local monotonic), else `:clear`. Lock-free."
  @spec status(term(), keyword()) :: {:cooling, integer()} | :clear
  def status(key, opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    now = fetch_now_ms!(opts)

    case :persistent_term.get(term_key(name, key), :undefined) do
      until when is_integer(until) and is_integer(now) and until > now -> {:cooling, until}
      _ -> :clear
    end
  end

  @spec now_ms() :: integer()
  def now_ms, do: System.monotonic_time(:millisecond)

  defp fetch_now_ms!(opts) do
    now = Keyword.get_lazy(opts, :now_ms, &now_ms/0)

    if is_integer(now) do
      now
    else
      raise ArgumentError, "expected :now_ms to be an integer, got: #{inspect(now)}"
    end
  end

  defp term_key(name, key), do: {__MODULE__, :cooldown, name, key}
end
