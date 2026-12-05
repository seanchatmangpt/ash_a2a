defmodule AshA2A.TransportFollow.Note do
  @moduledoc """
  Real ETS fixture resource: `:slow` blocks on an explicit test gate before
  answering, so a stream's handler is quiet until released.
  """

  use Ash.Resource,
    domain: AshA2A.TransportFollow.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshA2A]

  actions do
    action :slow, :map do
      argument(:gate, :string)

      run(fn input, _context ->
        # Blocked on a message the test controls: no clock decides when it returns.
        case input.arguments[:gate] do
          nil ->
            :ok

          gate ->
            case Process.whereis(String.to_existing_atom(gate)) do
              nil ->
                :ok

              owner ->
                send(owner, {:handler_started, self()})

                receive do
                  :release -> :ok
                after
                  10_000 -> :ok
                end
            end
        end

        {:ok, %{done: true}}
      end)
    end
  end

  a2a do
    skill(:slow, :slow, consequence: :observe)
  end
end

defmodule AshA2A.TransportFollow.Domain do
  @moduledoc false
  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2A.TransportFollow.Note)
  end
end

defmodule AshA2A.TransportFollow.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2A.TransportFollow.Note,
    name: "transport_follow_agent"
end

defmodule AshA2A.Transport.FollowTest do
  @moduledoc """
  The stream of one task (`AshA2A.Transport.Follow`), against a real agent
  whose handler is quiet for longer than the stream's tick: the Task is
  available before the handler returns, silence does not end the stream, and
  a configured idle bound does. The tick is shortened by option; nothing
  sleeps for the default 15 s.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Event.StatusUpdate
  alias AshA2A.Protocol.{Message, Part}
  alias AshA2A.Protocol.Task, as: T
  alias AshA2A.Transport.Follow

  setup do
    name = :"transport_follow_#{System.unique_integer([:positive])}"
    {:ok, pid} = AshA2A.TransportFollow.Agent.start_link(name: name)

    on_exit(fn ->
      try do
        AshA2A.TestSupport.SafeStop.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    %{agent: name}
  end

  defmodule TickReleaseProxy do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      {:ok,
       %{
         agent: Keyword.fetch!(opts, :agent),
         handler: Keyword.fetch!(opts, :handler),
         release_after_ticks: Keyword.get(opts, :release_after_ticks, 2),
         ticks: 0
       }}
    end

    @impl GenServer
    def handle_call({:get_task, _task_id} = req, _from, state) do
      reply = GenServer.call(state.agent, req, 5_000)
      ticks = state.ticks + 1

      if ticks == state.release_after_ticks do
        send(state.handler, :release)
      end

      {:reply, reply, %{state | ticks: ticks}}
    end

    def handle_call(req, _from, state) do
      {:reply, GenServer.call(state.agent, req, 5_000), state}
    end
  end

  defp admit_gated(agent) do
    gate = :"follow_gate_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)

    try do
      message = Message.new_user([Part.Data.new(%{"gate" => Atom.to_string(gate)})])
      assert {:ok, %T{} = task} = AshA2A.Protocol.call(agent, message, Follow.admit_opts([]))
      assert_receive {:handler_started, handler}, 2_000
      {task, handler}
    after
      if Process.whereis(gate) == self(), do: Process.unregister(gate)
    end
  end

  test "the task is answered before the handler returns, and is working", %{agent: agent} do
    # The handler is blocked until this test releases it, after the reply:
    # the Task can only have been answered before the handler returned.
    {task, handler} = admit_gated(agent)
    assert task.status.state == :working

    assert :ok = poll_state(agent, task.id, :working, 2_000)
    assert {:ok, %T{status: %{state: :working}}} = GenServer.call(agent, {:get_task, task.id})

    send(handler, :release)
    assert :ok = poll_state(agent, task.id, :completed, 2_000)
  end

  # Deadline-bounded poll on the stored task's state; no sleep.
  defp poll_state(agent, task_id, state, budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    do_poll(agent, task_id, state, deadline)
  end

  defp do_poll(agent, task_id, state, deadline) do
    case GenServer.call(agent, {:get_task, task_id}) do
      {:ok, %T{status: %{state: ^state}}} ->
        :ok

      other ->
        if System.monotonic_time(:millisecond) > deadline do
          {:timeout, other}
        else
          :erlang.yield()
          do_poll(agent, task_id, state, deadline)
        end
    end
  end

  test "a handler quiet for many ticks does not end the stream", %{agent: agent} do
    {task, handler} = admit_gated(agent)
    wired = Follow.wire(task)

    events =
      agent
      |> Follow.events(wired, [wired], :send, subscribed?: true, tick_ms: 10, keepalive: true)
      |> Stream.transform({0, false}, fn event, {keepalives, released?} ->
        keepalives = if event == :keepalive, do: keepalives + 1, else: keepalives

        released? =
          if not released? and keepalives >= 5 do
            send(handler, :release)
            true
          else
            released?
          end

        {[event], {keepalives, released?}}
      end)
      |> Enum.to_list()

    # One keepalive per silent tick while the handler was gated.
    assert Enum.count(events, &(&1 == :keepalive)) >= 5

    assert [%T{id: id} | _] = events
    assert id == task.id

    assert %StatusUpdate{status: %{state: :completed}, final: true} = List.last(events)

    generations =
      for %{generation: generation} <- Enum.reject(events, &(&1 == :keepalive)),
          do: generation

    assert generations == Enum.sort(generations)
    assert Enum.uniq(generations) == generations
  end

  test "without keepalive the same stream yields only the task's events", %{agent: agent} do
    {task, handler} = admit_gated(agent)
    wired = Follow.wire(task)

    {:ok, proxy} =
      TickReleaseProxy.start_link(agent: agent, handler: handler, release_after_ticks: 2)

    on_exit(fn ->
      try do
        AshA2A.TestSupport.SafeStop.stop(proxy)
      catch
        :exit, _ -> :ok
      end
    end)

    events =
      proxy
      |> Follow.events(wired, [wired], :send, subscribed?: true, tick_ms: 10)
      |> Enum.to_list()

    refute :keepalive in events
    assert %StatusUpdate{status: %{state: :completed}} = List.last(events)
  end

  test "a missed notification is recovered at the next tick", %{agent: agent} do
    {task, handler} = admit_gated(agent)
    wired = Follow.wire(task)
    task_id = task.id

    # Release the handler, consume the admission-time notification it produces,
    # and verify the stream still converges by reading the task on the next tick.
    stream = Follow.events(agent, wired, [wired], :send, subscribed?: true, tick_ms: 20)
    send(handler, :release)

    assert_receive {:a2a_task_event, ^task_id, %T{status: %{state: :completed}}}, 2_000
    drain_task_events(task_id)

    assert %StatusUpdate{status: %{state: :completed}} = stream |> Enum.to_list() |> List.last()
  end

  test "a configured idle bound ends a silent stream; the task keeps running", %{agent: agent} do
    {task, handler} = admit_gated(agent)
    wired = Follow.wire(task)

    events =
      agent
      |> Follow.events(wired, [wired], :send, subscribed?: true, tick_ms: 10, max_idle_ms: 30)
      |> Enum.to_list()

    assert events == [wired]
    assert Follow.running?(agent, task.id)

    send(handler, :release)
    assert :ok = poll_state(agent, task.id, :completed, 2_000)
  end

  test "stream options are read from a transport context" do
    assert Follow.stream_opts(%{stream_tick_ms: 50, stream_max_idle_ms: 900}) ==
             [tick_ms: 50, max_idle_ms: 900]

    # The earlier key is read as the bound.
    assert Follow.stream_opts(%{stream_idle_ms: 2_000}) == [max_idle_ms: 2_000]
    assert Follow.stream_opts(%{stream_tick_ms: 0}) == []
    assert Follow.stream_opts([]) == []
  end

  defp drain_task_events(task_id) do
    receive do
      {:a2a_task_event, ^task_id, _task} -> drain_task_events(task_id)
    after
      0 -> :ok
    end
  end
end
