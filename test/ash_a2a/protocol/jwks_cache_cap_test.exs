defmodule AshA2A.Protocol.JwksCacheCapTest do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Plug.SecurityValidators, as: SV

  @table :a2a_jwks_cache

  setup do
    SV.cache_jwks("http://seed.invalid/jwks", %{}, now: 1, ttl: 1_000_000)
    :ets.delete_all_objects(@table)
    :ok
  end

  defp keys, do: @table |> :ets.tab2list() |> Enum.map(&elem(&1, 0))

  test "table size never exceeds the cap and the newest entries are retained" do
    cap = 8

    for i <- 0..(cap + 9) do
      SV.cache_jwks("http://h#{i}.invalid/jwks", %{"i" => i},
        now: 1_000 + i,
        ttl: 1_000_000,
        max: cap
      )

      assert :ets.info(@table, :size) <= cap
    end

    assert :ets.info(@table, :size) == cap
    newest = for i <- (cap + 10 - cap)..(cap + 9), do: "http://h#{i}.invalid/jwks"
    assert Enum.sort(keys()) == Enum.sort(newest)
  end

  test "expired entries are dropped on insert, honouring the per-call ttl" do
    SV.cache_jwks("http://old.invalid/jwks", %{}, now: 100, ttl: 50, max: 64)
    SV.cache_jwks("http://fresh.invalid/jwks", %{}, now: 120, ttl: 50, max: 64)
    assert "http://old.invalid/jwks" in keys()

    SV.cache_jwks("http://newest.invalid/jwks", %{}, now: 200, ttl: 50, max: 64)
    refute "http://old.invalid/jwks" in keys()
    refute "http://fresh.invalid/jwks" in keys()
    assert keys() == ["http://newest.invalid/jwks"]
  end

  test "cap defaults to app env :jwks_cache_max_entries" do
    prev = Application.get_env(:ash_a2a, :jwks_cache_max_entries)
    Application.put_env(:ash_a2a, :jwks_cache_max_entries, 3)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ash_a2a, :jwks_cache_max_entries, prev),
        else: Application.delete_env(:ash_a2a, :jwks_cache_max_entries)
    end)

    for i <- 1..10, do: SV.cache_jwks("http://e#{i}.invalid/jwks", %{}, now: 500 + i, ttl: 10_000)
    assert :ets.info(@table, :size) == 3
  end
end
