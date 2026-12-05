# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.DrainRearm11Test do
  @moduledoc """
  The force-halt fuse re-armed after checkpointing must cover the sequential
  handover loop: with several stubborn workers (ignoring `:shutdown`), every
  worker's handover event is emitted before `halt_fun` fires.

  Real DrainManager, real workers, hand-written store; waits are message
  receives under deadlines, no sleeps.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Cluster.DrainManager

  defmodule MapStore do
    @moduledoc false
    def start, do: Agent.start_link(fn -> %{} end)

    def get(agent, id) do
      case Agent.get(agent, &Map.get(&1, id)) do
        nil -> {:error, :not_found}
        task -> {:ok, task}
      end
    end

    def put(agent, task), do: Agent.update(agent, &Map.put(&1, task.id, task))
  end

  defp collect_until_halt(acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:ev, :halt} -> Enum.reverse([:halt | acc])
      {:ev, {:handover, id}} -> collect_until_halt([{:handover, id} | acc], deadline)
    after
      remaining -> flunk("halt_fun did not fire within budget; saw #{inspect(Enum.reverse(acc))}")
    end
  end

  test "halt_fun fires only after all stubborn workers' handover events" do
    {:ok, store} = MapStore.start()
    name = :"drain_rearm11_#{System.unique_integer([:positive])}"
    test_pid = self()
    handler = "drain-rearm11-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ash_a2a, :cluster, :handover],
      fn _e, _m, %{task_id: id}, _ -> send(test_pid, {:ev, {:handover, id}}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    start_supervised!(
      {DrainManager,
       name: name,
       install_signal_handler: false,
       task_store: {MapStore, store},
       halt_after_drain: true,
       drain_timeout_ms: 50,
       checkpoint_timeout_ms: 1_000,
       exit_grace_ms: 500,
       stop_fun: fn _ -> :ok end,
       halt_fun: fn _ -> send(test_pid, {:ev, :halt}) end}
    )

    ids = for n <- 1..3, do: "stubborn-#{n}"

    for id <- ids do
      pid =
        spawn(fn ->
          # Trapping exits turns :shutdown into an ignored message.
          Process.flag(:trap_exit, true)
          :ok = DrainManager.track(name, id, frame: %{step: 1})
          send(test_pid, {:tracked, id})

          receive do
            :never_sent -> :ok
          end
        end)

      assert_receive {:tracked, ^id}, 2_000
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    assert {:ok, _deadline} = DrainManager.drain(name)

    events = collect_until_halt([], System.monotonic_time(:millisecond) + 10_000)

    assert List.last(events) == :halt
    handed = for {:handover, id} <- events, do: id
    assert Enum.sort(handed) == Enum.sort(ids)
  end
end
