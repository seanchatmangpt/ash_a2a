# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SubscriberBackpressure10Test do
  @moduledoc """
  Armstrong/McCord M3: a stalled subscriber's mailbox must not grow without
  bound. Real agent, real subscriber processes. The stalled subscriber sits
  in a selective `receive` (other messages queue), is dropped once its queue
  exceeds the bound, and is told so; a healthy subscriber keeps receiving.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Message

  @key {__MODULE__, :test_pid}

  defmodule GateAgent do
    use AshA2A.Agent,
      resource_or_domain: AshA2A.Test.Fixture.Echo,
      name: "subscriber_backpressure10_agent"

    @impl AshA2A.Protocol.Agent
    def handle_message(_m, ctx) do
      case :persistent_term.get({AshA2A.SubscriberBackpressure10Test, :test_pid}, nil) do
        nil ->
          :ok

        pid ->
          send(pid, {:handler_started, ctx.task_id, self()})

          receive do
            :go -> :ok
          end
      end

      {:reply, [AshA2A.Protocol.Part.Text.new("done")]}
    end
  end

  setup do
    :persistent_term.put(@key, self())
    on_exit(fn -> :persistent_term.erase(@key) end)

    {:ok, agent} =
      GateAgent.start_link(name: :"bp10_agent_#{System.unique_integer([:positive])}")

    on_exit(fn -> if Process.alive?(agent), do: GenServer.stop(agent) end)
    %{agent: agent}
  end

  defp start_subscriber(agent, task_id, opts, tag) do
    test = self()

    spawn_link(fn ->
      {:ok, _} = GenServer.call(agent, {:subscribe, task_id, opts})
      send(test, {:subscribed, tag})
      subscriber_loop(test, tag, task_id, tag == :healthy)
    end)
  end

  # Healthy: forwards every event. Stalled: blocked until the drop notice
  # arrives (selective receive), everything else just queues.
  defp subscriber_loop(test, :healthy, task_id, _) do
    receive do
      {:a2a_task_event, ^task_id, task} ->
        send(test, {:healthy_event, task.status.state})
        subscriber_loop(test, :healthy, task_id, true)
    end
  end

  defp subscriber_loop(test, :stalled, task_id, _) do
    receive do
      {:a2a_subscriber_dropped, ^task_id, reason} -> send(test, {:stalled_dropped, reason})
    end
  end

  test "stalled subscriber is dropped over the bound; healthy subscriber keeps receiving",
       %{agent: agent} do
    # Root cause of the old failure: without `admit_first: true` the task is
    # stored only after the handler returns, so `{:subscribe, task_id}` during
    # the handler got `:not_found` and the subscriber never registered.
    caller =
      Elixir.Task.async(fn ->
        GenServer.call(agent, {:message, Message.new_user("hi"), [admit_first: true]})
      end)

    assert_receive {:handler_started, task_id, handler}, 5_000

    stalled = start_subscriber(agent, task_id, [max_queue: 2], :stalled)
    _healthy = start_subscriber(agent, task_id, [], :healthy)
    assert_receive {:subscribed, :stalled}, 5_000
    assert_receive {:subscribed, :healthy}, 5_000

    # Fill the stalled subscriber's mailbox past its bound of 2.
    for n <- 1..5, do: send(stalled, {:noise, n})
    {:message_queue_len, len} = Process.info(stalled, :message_queue_len)
    assert len > 2

    send(handler, :go)

    assert {:ok, _task} = Elixir.Task.await(caller, 5_000)
    assert_receive {:stalled_dropped, :overflow}, 5_000
    assert_receive {:healthy_event, _state}, 5_000
  end
end
