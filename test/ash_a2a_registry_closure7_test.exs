# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.RegistryClosure7Test do
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.ClosureCourt
  alias AshA2A.ConsequenceKernel.Dispatch.DispatcherFence
  alias AshA2A.Protocol.Registry

  defp start_registry(name, opts \\ []) do
    start_supervised!(%{
      id: name,
      start: {Registry, :start_link, [Keyword.put(opts, :name, name)]}
    })
  end

  test "restart leaves no persistent_term entry for the disclose closure" do
    name = :closure7_reg_restart
    disclose = fn card, _p -> card end
    start_registry(name, disclose: disclose)
    assert :persistent_term.get({Registry, :disclose, name}, :none) == :none

    :ok = stop_supervised(name)
    start_registry(name, disclose: disclose)
    assert :persistent_term.get({Registry, :disclose, name}, :none) == :none
  end

  test "direct :ets.insert from a foreign process fails; GenServer writes work" do
    name = :closure7_reg_protected
    start_registry(name)

    result =
      Task.async(fn ->
        try do
          :ets.insert(name, {Forged, %{name: "forged"}})
        rescue
          e in ArgumentError -> {:error, e}
        end
      end)
      |> Task.await()

    assert {:error, %ArgumentError{}} = result
    assert {:error, :not_found} = Registry.get(name, Forged)

    :ok = Registry.register(name, Honest, %{name: "honest"})
    assert {:ok, %{name: "honest"}} = Registry.get(name, Honest)
  end

  test "all/2 filters through disclose; all/1 omits the meta row" do
    name = :closure7_reg_all2
    disclose = fn card, principal -> if principal == :admin, do: card, else: nil end
    start_registry(name, disclose: disclose)
    :ok = Registry.register(name, Secret, %{name: "secret"})

    assert [{Secret, %{name: "secret"}}] = Registry.all(name)
    assert [{Secret, _}] = Registry.all(name, :admin)
    assert [] = Registry.all(name, :guest)
  end

  test "closure court memo: concurrent cold callers compute once, new identity replaces old" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    identity = :erlang.md5("closure7-identity-a")

    compute = fn ->
      Agent.update(counter, &(&1 + 1))
      %{verdict: "closed"}
    end

    results =
      1..12
      |> Enum.map(fn _ -> Task.async(fn -> ClosureCourt.memoized(identity, compute) end) end)
      |> Task.await_many(10_000)

    assert Enum.all?(results, &(&1 == %{verdict: "closed"}))
    assert Agent.get(counter, & &1) == 1

    identity_b = :erlang.md5("closure7-identity-b")
    assert %{verdict: "closed"} = ClosureCourt.memoized(identity_b, compute)
    assert Agent.get(counter, & &1) == 2

    # Replaced, not accumulated: identity A recomputes.
    ClosureCourt.memoized(identity, compute)
    assert Agent.get(counter, & &1) == 3
  end

  test "fence is restored after a raising function and can be propagated into a Task" do
    refute DispatcherFence.admitted?()

    assert_raise RuntimeError, "boom", fn ->
      DispatcherFence.enter(fn ->
        assert DispatcherFence.admitted?()
        raise "boom"
      end)
    end

    refute DispatcherFence.admitted?()

    inside =
      DispatcherFence.enter(fn ->
        admitted = DispatcherFence.admitted?()
        bare = Task.async(&DispatcherFence.admitted?/0) |> Task.await()

        carried =
          Task.async(fn -> DispatcherFence.with_fence(admitted, &DispatcherFence.admitted?/0) end)
          |> Task.await()

        {bare, carried}
      end)

    assert inside == {false, true}
  end
end
