defmodule AshA2A.BridgeQueueSheddingTest do
  # Runnable standalone: elixir -pa <ebin> test/bridge_queue_shedding_test.exs
  # (needs only AshA2A.Backpressure.{Queue,Cooldown} and AshA2A.A2ATransport.PushQueue compiled).
  use ExUnit.Case, async: true

  alias AshA2A.Backpressure.{Cooldown, Queue}

  defp start_fun do
    parent = self()

    fn job ->
      ref = make_ref()
      send(parent, {:started, job, ref})
      {:ok, ref}
    end
  end

  defp fill(q, keys_jobs, sf) do
    Enum.reduce(keys_jobs, {q, []}, fn {k, j}, {q, outs} ->
      case Queue.enqueue(q, k, j, sf) do
        {:ok, q2} -> {q2, outs ++ [:ok]}
        {:error, :bridge_queue_full, q2} -> {q2, outs ++ [:shed]}
      end
    end)
  end

  describe "queue shedding" do
    test "per-key cap sheds with typed error and counts it" do
      q = Queue.new(max_pending: 100, key_cap: 2)
      {q, outs} = fill(q, for(j <- 1..4, do: {:a, j}), start_fun())

      # job 1 runs, jobs 2-3 queue (cap 2), job 4 shed
      assert outs == [:ok, :ok, :ok, :shed]
      s = Queue.stats(q)
      assert %{accepted: 3, shed: 1, shed_key_cap: 1, shed_total_cap: 0, depth: 3} = s
    end

    test "falsifier: a different key is not shed by another key's cap" do
      q = Queue.new(max_pending: 100, key_cap: 2)
      {q, _} = fill(q, for(j <- 1..4, do: {:a, j}), start_fun())
      {q, outs} = fill(q, [{:b, 1}], start_fun())
      assert outs == [:ok]
      assert Queue.stats(q).shed == 1
    end

    test "total cap sheds across keys and is counted separately" do
      q = Queue.new(max_pending: 3, key_cap: 10)
      {q, outs} = fill(q, for(k <- 1..5, do: {k, :job}), start_fun())

      assert outs == [:ok, :ok, :ok, :shed, :shed]
      assert %{accepted: 3, shed_total_cap: 2, shed_key_cap: 0, depth: 3} = Queue.stats(q)
    end

    test "falsifier: below caps nothing is shed" do
      q = Queue.new(max_pending: 10, key_cap: 10)
      {q, outs} = fill(q, for(k <- 1..5, do: {k, :job}), start_fun())
      assert Enum.all?(outs, &(&1 == :ok))
      assert %{shed: 0, accepted: 5} = Queue.stats(q)
    end

    test "completion frees capacity: shed key accepts again after down" do
      sf = start_fun()
      q = Queue.new(max_pending: 2, key_cap: 10)
      {q, [:ok, :ok]} = fill(q, [{:a, 1}, {:b, 1}], sf)
      assert {:error, :bridge_queue_full, q} = Queue.enqueue(q, :c, 1, sf)
      assert Queue.stats(q).depth == 2

      assert_received {:started, 1, ref_a}
      q = Queue.down(q, ref_a, sf)
      assert Queue.stats(q).depth == 1
      assert {:ok, q} = Queue.enqueue(q, :c, 1, sf)
      assert %{depth: 2, shed: 1} = Queue.stats(q)
    end

    test "falsifier: down with an unknown ref leaves depth unchanged" do
      sf = start_fun()
      q = Queue.new()
      {:ok, q} = Queue.enqueue(q, :a, 1, sf)
      q2 = Queue.down(q, make_ref(), sf)
      assert Queue.stats(q2).depth == 1
    end
  end

  describe "cooldown lease" do
    setup do
      name = {:b16, System.unique_integer([:positive])}
      on_exit(fn -> :persistent_term.erase({Cooldown, :cooldown, name, :k}) end)
      {:ok, name: name}
    end

    test "lease is cooling until TTL then clears", %{name: name} do
      assert Cooldown.status(:k, name: name, now_ms: 0) == :clear
      assert {:ok, 1_000} = Cooldown.lease(:k, 1_000, name: name, now_ms: 0)
      assert Cooldown.status(:k, name: name, now_ms: 999) == {:cooling, 1_000}
      assert Cooldown.status(:k, name: name, now_ms: 1_000) == :clear
    end

    test "falsifier: a shorter lease never shortens an active one", %{name: name} do
      {:ok, 5_000} = Cooldown.lease(:k, 5_000, name: name, now_ms: 0)
      assert {:ok, 5_000} = Cooldown.lease(:k, 10, name: name, now_ms: 0)
      assert Cooldown.status(:k, name: name, now_ms: 4_999) == {:cooling, 5_000}
      assert {:ok, 9_000} = Cooldown.lease(:k, 9_000, name: name, now_ms: 0)
    end

    test "falsifier: other names/keys are unaffected", %{name: name} do
      {:ok, _} = Cooldown.lease(:k, 1_000, name: name, now_ms: 0)
      assert Cooldown.status(:other, name: name, now_ms: 1) == :clear
      assert Cooldown.status(:k, name: {:b16, :absent}, now_ms: 1) == :clear
    end
  end
end

defmodule BridgeQueueSheddingTest.RequiredModule do
  use ExUnit.Case, async: true

  test "AshA2A.Backpressure.Queue is compiled and loadable" do
    unless Code.ensure_loaded?(AshA2A.Backpressure.Queue) do
      flunk("AshA2A.Backpressure.Queue not compiled; pass -pa <ebin>")
    end
  end
end
