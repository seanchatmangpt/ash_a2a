defmodule AshA2A.BackpressureTest do
  use ExUnit.Case, async: true
  alias AshA2A.Backpressure.{Queue, Cooldown}

  defp start_fun(_job), do: {:ok, make_ref()}

  test "total cap 64 sheds with typed error and counts every shed" do
    q =
      Enum.reduce(1..64, Queue.new(key_cap: 1), fn i, q ->
        {:ok, q} = Queue.enqueue(q, {:k, i}, i, &start_fun/1)
        q
      end)

    assert %{depth: 64, accepted: 64, shed: 0} = Queue.stats(q)
    assert {:error, :bridge_queue_full, q} = Queue.enqueue(q, {:k, 65}, 65, &start_fun/1)
    assert %{depth: 64, shed: 1, shed_total_cap: 1, shed_key_cap: 0} = Queue.stats(q)
  end

  test "per-key cap sheds and is counted separately" do
    q = Queue.new(key_cap: 1)
    {:ok, q} = Queue.enqueue(q, :a, 1, &start_fun/1)
    {:ok, q} = Queue.enqueue(q, :a, 2, &start_fun/1)
    assert {:error, :bridge_queue_full, q} = Queue.enqueue(q, :a, 3, &start_fun/1)
    assert %{shed_key_cap: 1, shed_total_cap: 0, depth: 2} = Queue.stats(q)
  end

  test "down drains depth" do
    ref = make_ref()
    {:ok, q} = Queue.enqueue(Queue.new(), :a, 1, fn _ -> {:ok, ref} end)
    assert Queue.stats(Queue.down(q, ref, &start_fun/1)).depth == 0
  end

  test "cooldown lease is visible from another process and expires by TTL" do
    name = {:bp_test, make_ref()}
    assert Cooldown.status(:p, name: name, now_ms: 0) == :clear
    assert {:ok, 1_100} = Cooldown.lease(:p, 100, name: name, now_ms: 1_000)
    parent = self()
    spawn(fn -> send(parent, Cooldown.status(:p, name: name, now_ms: 1_050)) end)
    assert_receive {:cooling, 1_100}
    assert Cooldown.status(:p, name: name, now_ms: 1_100) == :clear
    assert {:ok, 1_100} = Cooldown.lease(:p, 10, name: name, now_ms: 1_000)
  end

  test "cooldown lease extends monotonically and stays node-local on the monotonic clock" do
    name = {:bp_test, make_ref()}
    assert {:ok, 1_100} = Cooldown.lease(:p, 100, name: name, now_ms: 1_000)
    assert {:ok, 1_500} = Cooldown.lease(:p, 500, name: name, now_ms: 1_000)
    assert {:cooling, 1_500} = Cooldown.status(:p, name: name, now_ms: 1_200)
    # distinct keys do not share leases
    assert Cooldown.status(:other, name: name, now_ms: 1_200) == :clear
    # default clock is this node's monotonic clock
    assert {:ok, until} = Cooldown.lease(:live, 60_000, name: name)
    assert until > Cooldown.now_ms()
    assert {:cooling, ^until} = Cooldown.status(:live, name: name)
  end

  test "moduledoc states node-local scope, not fleet-wide" do
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(Cooldown)
    assert doc =~ "node-local"
    refute doc =~ "fleet-wide via"
  end
end
