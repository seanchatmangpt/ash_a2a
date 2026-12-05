# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ClusterHardening5Test do
  @moduledoc """
  Armstrong hardening courts for `AshA2A.Cluster.Handover` / `DrainManager`:
  store raises become `{:error, _}` values, the lease renewer survives store
  raises, completion is rebuilt from the current stored task, `emit/2` never
  fails the checkpoint, the drain manager restores the kernel signal handler,
  and the finished map is bounded.

  The "flaky" store is a hand-written real store (delegating to the real ETS
  store) that raises on `put/2` for a chosen task id, mirroring Ekv's
  `WriteError`. Waits are deadline-bounded polls on observables.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Cluster.{Checkpoint, DrainManager, Handover}
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore

  defmodule FlakyStore do
    @moduledoc false
    @mode {__MODULE__, :raise_put_for}
    @counter {__MODULE__, :raises}

    def arm(task_id) do
      :persistent_term.put(@counter, :counters.new(1, []))
      :persistent_term.put(@mode, task_id)
    end

    def disarm, do: :persistent_term.put(@mode, nil)

    def cleanup do
      :persistent_term.erase(@mode)
      :persistent_term.erase(@counter)
    end

    def raises do
      case :persistent_term.get(@counter, nil) do
        nil -> 0
        ref -> :counters.get(ref, 1)
      end
    end

    def get(ref, id), do: TaskStore.ETS.get(ref, id)
    def list_all(ref, opts), do: TaskStore.ETS.list_all(ref, opts)

    def put(ref, %Task{id: id} = task) do
      if :persistent_term.get(@mode, nil) == id do
        :counters.add(:persistent_term.get(@counter), 1, 1)
        raise "simulated store WriteError for #{id}"
      else
        TaskStore.ETS.put(ref, task)
      end
    end
  end

  setup do
    on_exit(&FlakyStore.cleanup/0)
    name = :"hardening5_ets_#{System.unique_integer([:positive])}"
    start_supervised!({TaskStore.ETS, [name: name]})
    {:ok, name: name}
  end

  defp checkpointed!(name, id) do
    :ok = TaskStore.ETS.put(name, Task.new(id: id))
    Checkpoint.land({TaskStore.ETS, name}, id, %{step: 1})
  end

  defp eventually(fun, budget_ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    case fun.() do
      {:ok, value} ->
        value

      :retry ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: flunk("condition not met within deadline"),
          else: poll(fun, deadline)
    end
  end

  defp claim_expiry(name, id) do
    {:ok, t} = TaskStore.ETS.get(name, id)
    get_in(t.metadata, ["a2a.cluster.claim", "expires_at_ms"])
  end

  test "F4: a raising store put is an error entry and rehydrate continues", %{name: name} do
    checkpointed!(name, "h5-a")
    checkpointed!(name, "h5-b")
    FlakyStore.arm("h5-a")

    assert {:error, failed} =
             Handover.rehydrate({FlakyStore, name}, fn _t, _f -> {:ok, :done} end)

    assert [%{task_id: "h5-a", reason: {:store_raised, _}}] = failed
    assert {:ok, %Task{status: %{state: :completed}}} = TaskStore.ETS.get(name, "h5-b")
  end

  test "F3: lease renewer survives store raises and renews afterwards", %{name: name} do
    checkpointed!(name, "h5-lease")
    FlakyStore.arm("h5-lease")
    FlakyStore.disarm()
    id = "h5-lease"

    resume = fn _t, _f ->
      before = claim_expiry(name, id)
      FlakyStore.arm(id)
      eventually(fn -> if FlakyStore.raises() >= 2, do: {:ok, :raised}, else: :retry end)
      FlakyStore.disarm()

      eventually(fn ->
        exp = claim_expiry(name, id)
        if is_integer(exp) and exp > before, do: {:ok, exp}, else: :retry
      end)

      {:ok, :renewed}
    end

    assert {:ok, [%{task_id: ^id, result: :renewed}]} =
             Handover.rehydrate({FlakyStore, name}, resume, claim_ttl_ms: 150)
  end

  test "F5: completion keeps concurrent writes made after claim time", %{name: name} do
    checkpointed!(name, "h5-lost")

    resume = fn _t, _f ->
      {:ok, cur} = TaskStore.ETS.get(name, "h5-lost")
      :ok = TaskStore.ETS.put(name, %{cur | metadata: Map.put(cur.metadata, "h5.extra", 42)})
      {:ok, :r}
    end

    assert {:ok, [%{result: :r}]} = Handover.rehydrate({TaskStore.ETS, name}, resume)
    assert {:ok, stored} = TaskStore.ETS.get(name, "h5-lost")
    assert stored.status.state == :completed
    assert stored.metadata["h5.extra"] == 42
    refute Checkpoint.checkpointed?(stored)
    assert {:ok, :r} = Handover.result(stored)
  end

  test "F7: emit with a non-running PubSub is :ok and does not fail the drain checkpoint",
       %{name: name} do
    Application.put_env(:ash_a2a, :cluster_pubsub, {:h5_missing_pubsub, "h5:topic"})
    on_exit(fn -> Application.delete_env(:ash_a2a, :cluster_pubsub) end)

    assert :ok = Handover.emit("h5-emit")

    :ok = TaskStore.ETS.put(name, Task.new(id: "h5-drain"))
    dm = :"h5_dm_#{System.unique_integer([:positive])}"

    start_supervised!(
      {DrainManager,
       [
         name: dm,
         task_store: {TaskStore.ETS, name},
         drain_timeout_ms: 100,
         install_signal_handler: false
       ]}
    )

    worker =
      spawn(fn ->
        :ok = DrainManager.track(dm, "h5-drain", frame: %{n: 1})

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn -> Process.exit(worker, :kill) end)

    eventually(fn ->
      if {:ok, ["h5-drain"]} == DrainManager.tracked(dm), do: {:ok, 1}, else: :retry
    end)

    ref = Process.monitor(dm)
    {:ok, _deadline} = DrainManager.drain(dm)
    assert_receive {:DOWN, ^ref, :process, _, _}, 3_000

    assert {:ok, stored} = TaskStore.ETS.get(name, "h5-drain")
    assert Checkpoint.checkpointed?(stored)
  end

  # Puts the signal server into a known state (kernel handler installed, ours
  # absent) whatever a previous test or a supervised app manager left behind,
  # and restores the original disposition on exit.
  defp own_kernel_handler! do
    server = :erl_signal_server
    ours = DrainManager.SignalHandler
    hs = :gen_event.which_handlers(server)

    restore =
      cond do
        ours in hs ->
          %{names: [first | rest], mode: mode} = :gen_event.call(server, ours, :snapshot)

          case mode do
            :swapped ->
              :ok = :gen_event.swap_handler(server, {ours, :test_swap}, {:erl_signal_handler, []})

              fn ->
                :ok =
                  :gen_event.swap_handler(
                    server,
                    {:erl_signal_handler, []},
                    {ours, {first, :swapped}}
                  )

                Enum.each(rest, &:gen_event.call(server, ours, {:register, &1}))
              end

            :added ->
              :ok = :gen_event.delete_handler(server, ours, :test_swap)

              fn ->
                :ok = :gen_event.add_handler(server, ours, {first, :added})
                Enum.each(rest, &:gen_event.call(server, ours, {:register, &1}))
              end
          end

        :erl_signal_handler in hs ->
          fn -> :ok end

        true ->
          :ok = :gen_event.add_handler(server, :erl_signal_handler, [])
          fn -> :gen_event.delete_handler(server, :erl_signal_handler, []) end
      end

    on_exit(restore)
    assert :erl_signal_handler in :gen_event.which_handlers(server)
    refute ours in :gen_event.which_handlers(server)
    :ok
  end

  test "F1: terminate restores the kernel signal handler" do
    handlers = fn -> :gen_event.which_handlers(:erl_signal_server) end
    own_kernel_handler!()

    dm = :"h5_sig_#{System.unique_integer([:positive])}"
    start_supervised!({DrainManager, [name: dm, install_signal_handler: true]})

    assert DrainManager.SignalHandler in handlers.()
    refute :erl_signal_handler in handlers.()

    :ok = stop_supervised(DrainManager)

    eventually(fn ->
      hs = handlers.()

      if :erl_signal_handler in hs and DrainManager.SignalHandler not in hs,
        do: {:ok, hs},
        else: :retry
    end)
  end

  test "F12: finished map is capped with FIFO eviction" do
    dm = :"h5_fin_#{System.unique_integer([:positive])}"
    start_supervised!({DrainManager, [name: dm, install_signal_handler: false]})

    for i <- 0..1_099 do
      id = "t#{i}"
      :ok = DrainManager.track(dm, id)
      :ok = DrainManager.release(dm, id)
    end

    finished = DrainManager.status(dm).finished |> Map.new()
    assert map_size(finished) == 1_000
    refute Map.has_key?(finished, "t0")
    refute Map.has_key?(finished, "t99")
    assert Map.has_key?(finished, "t100")
    assert Map.has_key?(finished, "t1099")
  end
end
