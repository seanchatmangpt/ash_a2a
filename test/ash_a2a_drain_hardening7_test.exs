# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.DrainHardening7Test do
  @moduledoc """
  Armstrong-audit hardening of `AshA2A.Cluster.DrainManager`:

    * H5a -- a checkpoint store call that never returns cannot wedge the drain:
      the force-halt watcher is armed before checkpointing and each checkpoint
      runs under a per-task deadline.
    * H6 -- the manager is `restart: :transient`; a crash is restarted and
      `/healthz` recovers.
    * H5 -- a drain with zero tracked workers emits a typed warning event.

  Real processes and a hand-written store implementation (not a mock); no
  fixed sleeps -- waits are message receives or deadline-bounded polls.
  """

  use ExUnit.Case, async: false

  import Plug.Test, only: [conn: 2]

  alias AshA2A.Cluster.DrainManager
  alias AshA2A.Cluster.HealthPlug

  defmodule HungStore do
    @moduledoc false
    # Real store-behaviour implementation whose reads never return.
    def get(_ref, _task_id), do: block()
    def put(_ref, _task), do: block()

    defp block do
      receive do
        :never_sent -> :ok
      end
    end
  end

  defp unique_name(tag), do: :"drain7_#{tag}_#{System.unique_integer([:positive])}"

  defp spawn_tracked_worker(name, task_id) do
    parent = self()

    pid =
      spawn(fn ->
        :ok = DrainManager.track(name, task_id, frame: %{step: 1})
        send(parent, {:tracked, task_id})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:tracked, ^task_id}, 2_000
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # The one bounded poll: re-evaluates `fun` until it returns truthy or the
  # monotonic deadline passes. POLL-STEP: the 5ms receive is the scheduler yield.
  defp eventually(fun, budget_ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    case fun.() do
      v when v in [nil, false] ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition not met within budget")
        else
          receive do
          after
            5 -> do_eventually(fun, deadline)
          end
        end

      v ->
        v
    end
  end

  defp healthz(name) do
    conn(:get, "/healthz")
    |> HealthPlug.call(HealthPlug.init(drain_manager: name))
  end

  describe "H5a bounded checkpoint" do
    test "hung store in container mode: force-halt still fires and the drain finishes" do
      name = unique_name("halt")
      test_pid = self()

      start_supervised!(
        {DrainManager,
         name: name,
         install_signal_handler: false,
         task_store: {HungStore, :unused},
         halt_after_drain: true,
         drain_timeout_ms: 50,
         checkpoint_timeout_ms: 150,
         exit_grace_ms: 50,
         stop_fun: fn code -> send(test_pid, {:stopped, code}) end,
         halt_fun: fn code -> send(test_pid, {:halted, code}) end}
      )

      spawn_tracked_worker(name, "hung-task")
      assert {:ok, _deadline} = DrainManager.drain(name)

      # Backstop budget = checkpoint 150 + 50 + grace 50 from drain end.
      assert_receive {:halted, 0}, 3_000
      assert_receive {:stopped, 0}, 3_000

      status = DrainManager.status(name)
      assert status.phase == :exiting
      assert status.tracked == []
      assert status.checkpointed == []
    end

    test "hung store, non-halt mode: manager stops within the checkpoint deadline" do
      name = unique_name("stop")
      handler = "drain7-skip-#{name}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:ash_a2a, :cluster, :drain, :task_skipped],
        fn _event, _m, meta, _cfg -> send(test_pid, {:skipped, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      pid =
        start_supervised!(
          {DrainManager,
           name: name,
           install_signal_handler: false,
           task_store: {HungStore, :unused},
           drain_timeout_ms: 50,
           checkpoint_timeout_ms: 150}
        )

      ref = Process.monitor(pid)
      spawn_tracked_worker(name, "hung-task-2")
      assert {:ok, _deadline} = DrainManager.drain(name)

      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}, 3_000

      assert_received {:skipped,
                       %{
                         task_id: "hung-task-2",
                         reason: :checkpoint_timeout,
                         drain_manager: ^name
                       }}
    end
  end

  describe "H6 transient restart" do
    test "a crashed manager is restarted and /healthz recovers" do
      name = unique_name("restart")

      old_pid =
        start_supervised!(
          Supervisor.child_spec(
            {DrainManager, name: name, install_signal_handler: false},
            id: name
          )
        )

      assert healthz(name).status == 200

      ref = Process.monitor(old_pid)
      Process.exit(old_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old_pid, :killed}, 2_000

      new_pid = eventually(fn -> Process.whereis(name) |> restarted(old_pid) end)
      assert new_pid != old_pid

      eventually(fn -> healthz(name).status == 200 end)
    end

    test "unavailable manager answers a typed 503, not a drain claim" do
      conn = healthz(unique_name("absent"))
      assert conn.status == 503
      assert %{"status" => "unavailable"} = Jason.decode!(conn.resp_body)
      assert Plug.Conn.get_resp_header(conn, "retry-after") == ["30"]
    end

    test "a cordoned manager still answers status draining" do
      name = unique_name("cordon")

      start_supervised!(
        {DrainManager, name: name, install_signal_handler: false, drain_timeout_ms: 60_000}
      )

      spawn_tracked_worker(name, "long-task")
      assert {:ok, _} = DrainManager.drain(name)

      conn = healthz(name)
      assert conn.status == 503
      assert %{"status" => "draining"} = Jason.decode!(conn.resp_body)
    end
  end

  describe "H5 zero tracked workers" do
    test "drain start with nothing tracked emits no_workers_tracked telemetry" do
      name = unique_name("zero")
      handler = "drain7-zero-#{name}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:ash_a2a, :cluster, :drain, :no_workers_tracked],
        fn _event, _m, meta, _cfg -> send(test_pid, {:no_workers, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      start_supervised!({DrainManager, name: name, install_signal_handler: false})
      assert {:ok, _} = DrainManager.drain(name)

      assert_receive {:no_workers, %{drain_manager: ^name, reason: :explicit}}, 2_000
    end
  end

  defp restarted(pid, old) when is_pid(pid) and pid != old, do: pid
  defp restarted(_pid, _old), do: nil
end
