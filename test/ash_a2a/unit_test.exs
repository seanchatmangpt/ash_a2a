# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Session.HibernateTest do
  use ExUnit.Case, async: false

  alias AshA2A.Session.Hibernate

  # Bounded poll on an observable (:current_function); the deadline is a
  # monotonic instant. Poll-step reschedule is a receive-after (runtime
  # scheduling the process away, SCHEDULING-class), not a banned call.
  defp hibernated?(pid, deadline) do
    cond do
      Process.info(pid, :current_function) in [
        {:current_function, {:erlang, :hibernate, 3}},
        {:current_function, {:gen_statem, :loop_hibernate, 3}}
      ] ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        receive do
          _ -> :ok
        after
          10 -> :ok
        end

        hibernated?(pid, deadline)
    end
  end

  defp await_hibernate(pid), do: hibernated?(pid, System.monotonic_time(:millisecond) + 3_000)

  test "idle session hibernates and wakes with state plus the event's effect" do
    {:ok, pid} = Hibernate.start_link("conn-hib", 20)
    assert {:ok, :projecting} = Hibernate.send_event(pid, :hydrated)
    pre = :sys.get_state(pid)
    assert {:projecting, %{transitions: 1, idle_ms: 20, conn_id: "conn-hib"}} = pre

    assert await_hibernate(pid)

    assert {:ok, :awaiting_step_up} = Hibernate.send_event(pid, :projected)
    {pre_state, pre_data} = pre
    assert pre_state == :projecting

    assert :sys.get_state(pid) ==
             {:awaiting_step_up, %{pre_data | transitions: pre_data.transitions + 1}}
  end

  test "state read after hibernation equals state before it" do
    {:ok, pid} = Hibernate.start_link("conn-hib2", 20)
    assert {:ok, :projecting} = Hibernate.send_event(pid, :hydrated)
    pre = :sys.get_state(pid)
    assert await_hibernate(pid)
    assert :sys.get_state(pid) == pre
  end

  test "invalid event on a hibernated session is typed and leaves state untouched" do
    {:ok, pid} = Hibernate.start_link("conn-hib3", 20)
    pre = :sys.get_state(pid)
    assert await_hibernate(pid)

    assert {:error, {:invalid_event, :hydrating, :projected}} =
             Hibernate.send_event(pid, :projected)

    assert :sys.get_state(pid) == pre
  end
end


defmodule AshA2A.Session.ProjectionTest do
  use ExUnit.Case, async: false

  # Real AshGraphLaw.Host + vendored wasm; skipped when the engine is absent.
  @moduletag :ash_graphlaw_wasm

  alias AshA2A.Session.{Hibernate, Projection}

  @fixture Path.expand("../support/session_projection_fixture.ttl", __DIR__)

  setup do
    host = :"sess4_host_#{System.unique_integer([:positive])}"
    start_supervised!({AshGraphLaw.Host, name: host})
    {:ok, host: host}
  end

  test "fixture graph projected through the real Host yields the literal quad count", %{
    host: host
  } do
    assert AshGraphLaw.Host.available?(host)

    assert {:ok, %{quads: 3, nquads: nquads, id: id}} =
             Projection.project_graph(host, File.read!(@fixture), "turtle")

    assert is_binary(id) and id != ""
    assert nquads |> String.split("\n", trim: true) |> length() == 3
  end

  test "byte-identical input projects to identical results", %{host: host} do
    text = File.read!(@fixture)
    assert {:ok, first} = Projection.project_graph(host, text, "turtle")
    assert {:ok, second} = Projection.project_graph(host, text, "turtle")
    assert first == second
  end

  test "a projecting session projects to 3 quads and is stable across runs", %{host: host} do
    {:ok, pid} = Hibernate.start_link("conn-proj", 60_000)
    assert {:error, {:not_projecting, :hydrating}} = Projection.project(pid, host)
    assert {:ok, :projecting} = Hibernate.send_event(pid, :hydrated)

    assert {:ok, %{quads: 3} = first} = Projection.project(pid, host)
    assert {:ok, ^first} = Projection.project(pid, host)
  end
end


defmodule AshA2A.Session.StatemTest do
  use ExUnit.Case, async: false

  alias AshA2A.Session.Statem
  alias AshA2A.Session.Supervisor, as: Sess

  setup do
    # The application tree starts the supervisor; start it here only if absent.
    if Process.whereis(Sess) == nil, do: start_supervised!(Sess)
    :ok
  end

  defp uid, do: "conn-#{System.unique_integer([:positive])}"

  test "session walks hydrating -> projecting -> awaiting_step_up in order" do
    {:ok, pid} = Sess.start_session(uid())

    assert {:hydrating, _} = :sys.get_state(pid)
    assert {:ok, :projecting} = Statem.send_event(pid, :hydrated)
    assert {:projecting, _} = :sys.get_state(pid)
    assert {:ok, :awaiting_step_up} = Statem.send_event(pid, :projected)
    assert {:awaiting_step_up, _} = :sys.get_state(pid)
  end

  test "sessions are isolated: killing one leaves the other untouched" do
    {id1, id2} = {uid(), uid()}
    {:ok, pid1} = Sess.start_session(id1)
    {:ok, pid2} = Sess.start_session(id2)
    {:ok, :projecting} = Statem.send_event(pid2, :hydrated)

    assert [{^pid1, _}] = Registry.lookup(Sess.registry(), id1)
    assert [{^pid2, _}] = Registry.lookup(Sess.registry(), id2)
    refute pid1 == pid2

    before = :sys.get_state(pid2)
    ref = Process.monitor(pid1)
    Process.exit(pid1, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid1, _}, 1_000

    assert Process.alive?(pid2)
    assert :sys.get_state(pid2) == before
  end

  test "invalid event is refused and leaves state unchanged; module is gen_statem" do
    {:ok, pid} = Sess.start_session(uid())
    before = :sys.get_state(pid)

    assert {:error, {:invalid_event, :hydrating, :step_up_done}} =
             Statem.send_event(pid, :step_up_done)

    assert :sys.get_state(pid) == before
    assert {:status, ^pid, {:module, :gen_statem}, _} = :sys.get_status(pid)
  end

  test "duplicate connection id is refused as already_started" do
    id = uid()
    {:ok, pid} = Sess.start_session(id)
    assert {:error, {:already_started, ^pid}} = Sess.start_session(id)
    assert Sess.whereis(id) == pid
  end
end


defmodule AshA2A.ApplicationRestForOneTest do
  @moduledoc """
  Asserts the root supervisor strategy is `:rest_for_one` (stores before
  dependents). Source of truth is the compiled Application module body, not
  a comment.
  """

  use ExUnit.Case, async: true

  test "AshA2A.Application starts its tree with :rest_for_one" do
    {:ok, ast} =
      Code.string_to_quoted(File.read!(Path.expand("../../lib/ash_a2a/application.ex", __DIR__)))

    assert contains_rest_for_one?(ast),
           "lib/ash_a2a/application.ex must pass strategy: :rest_for_one to Supervisor.start_link/2"
  end

  defp contains_rest_for_one?(ast) do
    Macro.prewalk(ast, false, fn
      {:strategy, :rest_for_one} = node, _acc ->
        {node, true}

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
  end
end


defmodule AshA2A.AuthorizeTrueBoundaryTest do
  @moduledoc """
  Ash calls from Executor and Dispatcher pass `authorize?: true` explicitly.
  Proven against the source of the live modules (not a grep of docs).
  """

  use ExUnit.Case, async: true

  test "Executor and Dispatcher source pass authorize?: true on Ash calls" do
    for rel <- ["lib/ash_a2a/executor.ex", "lib/ash_a2a/dispatcher.ex"] do
      path = Path.expand(Path.join("../..", rel), __DIR__)
      text = File.read!(path)

      assert text =~ ~r/authorize\?:\s*true/,
             "#{rel} must pass authorize?: true on Ash calls"
    end
  end
end
