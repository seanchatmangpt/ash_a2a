# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc33WatchEventsExitTest do
  # Application env is global: not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshA2A.A2ATransport
  alias AshA2A.A2ATransport.{DetachedWatch, TaskEvents}

  setup do
    prev =
      for k <- [:task_events_call_ms, :detached_watch_call_ms, :detached_watch_retry_ms],
          do: {k, Application.get_env(:ash_a2a, k)}

    Application.put_env(:ash_a2a, :task_events_call_ms, 50)
    Application.put_env(:ash_a2a, :detached_watch_call_ms, 50)
    Application.put_env(:ash_a2a, :detached_watch_retry_ms, 2_000)

    on_exit(fn ->
      for {k, v} <- prev do
        if v == nil,
          do: Application.delete_env(:ash_a2a, k),
          else: Application.put_env(:ash_a2a, k, v)
      end
    end)

    :ok
  end

  # A real process registered under the transport's events name, suspended so
  # every call to it times out (a busy server).
  defp suspended_events(transport) do
    name = A2ATransport.events_name(transport)
    {:ok, pid} = Agent.start_link(fn -> :ok end, name: name)
    :ok = :sys.suspend(pid)
    pid
  end

  test "TaskEvents calls to a busy events server return a typed error" do
    pid = suspended_events(:errc33_busy)

    log =
      capture_log(fn ->
        assert {:error, :unavailable} = TaskEvents.publish(:errc33_busy, "t1", "task", %{})
      end)

    assert log =~ "t1"
    assert {:error, :unavailable} = TaskEvents.attempts(:errc33_busy, "t1")
    assert is_list(TaskEvents.push_opts(:errc33_busy))

    :ok = :sys.resume(pid)
  end

  test "push_opts on a missing events server returns a restrictive keyword list" do
    log =
      capture_log(fn ->
        opts = TaskEvents.push_opts(:errc33_absent)
        assert is_list(opts)
        refute Keyword.get(opts, :allow_http, false)
        assert Keyword.get(opts, :allow_cidrs, []) == []
      end)

    assert log =~ "push_opts unavailable"
  end

  test "publish on a missing events server logs and returns a typed error" do
    log =
      capture_log(fn ->
        assert {:error, :unavailable} =
                 TaskEvents.publish(:errc33_absent, "t-final", "status-update", %{}, true)
      end)

    assert log =~ "t-final"
    assert log =~ "unavailable"
  end

  test "DetachedWatch.call retries once then surfaces a typed failure, within the deadline" do
    {:ok, agent} = Agent.start_link(fn -> :ok end)
    :ok = :sys.suspend(agent)

    started = System.monotonic_time(:millisecond)
    assert {:error, :unavailable} = DetachedWatch.call(agent, {:get_task, "t"})
    elapsed = System.monotonic_time(:millisecond) - started

    # two 50ms attempts, far below the 2s retry budget
    assert elapsed < 2_000

    :ok = :sys.resume(agent)
  end

  test "start_id with an unavailable agent returns :ok" do
    {:ok, agent} = Agent.start_link(fn -> :ok end)
    :ok = :sys.suspend(agent)
    assert :ok = DetachedWatch.start_id(agent, :errc33_none, "t")
    :ok = :sys.resume(agent)
  end
end
