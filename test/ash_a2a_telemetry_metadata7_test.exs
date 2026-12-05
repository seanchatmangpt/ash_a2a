defmodule AshA2ATelemetryMetadata7Test.TaskAgent do
  @moduledoc false
  use AshA2A.Protocol.Agent,
    name: "telemetry_metadata7_task_agent",
    description: "replies with a task",
    version: "0.1.0",
    skills: []

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context), do: {:reply, [AshA2A.Protocol.Part.Text.new("ok")]}
end

defmodule AshA2ATelemetryMetadata7Test.MessageAgent do
  @moduledoc false
  use AshA2A.Protocol.Agent,
    name: "telemetry_metadata7_message_agent",
    description: "replies out-of-band with a message",
    version: "0.1.0",
    skills: []

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context), do: {:message, [AshA2A.Protocol.Part.Text.new("hi")]}
end

defmodule AshA2ATelemetryMetadata7Test do
  @moduledoc """
  Catalog court: documented metadata KEYS (not only event names) are present on
  really emitted events. Attaches to the real `[:a2a, :agent, :call]` span and
  the real `[:ash_a2a, :transport, :request]` span.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Telemetry.Events
  alias AshA2ATelemetryMetadata7Test.{MessageAgent, TaskAgent}

  defp catalog_keys(event) do
    %{metadata: keys} = Enum.find(Events.all(), &(&1.event == event))
    keys
  end

  defp capture(prefix, fun) do
    id = {__MODULE__, make_ref()}
    me = self()

    events = for suffix <- [:start, :stop, :exception, :error], do: prefix ++ [suffix]

    :telemetry.attach_many(
      id,
      events,
      fn event, _m, meta, _ -> send(me, {:evt, event, meta}) end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end
  end

  defp next_meta(event) do
    receive do
      {:evt, ^event, meta} -> meta
    after
      2_000 -> flunk("no #{inspect(event)} event")
    end
  end

  defp assert_documented(event, meta, required) do
    documented = catalog_keys(event)

    for k <- required do
      assert k in Map.keys(meta), "#{inspect(event)} emitted without #{inspect(k)}"
    end

    # :telemetry.span/3 injects :telemetry_span_context itself.
    for k <- Map.keys(meta) -- [:telemetry_span_context] do
      assert k in documented, "#{inspect(event)} emitted undocumented key #{inspect(k)}"
    end
  end

  defp start_agent(mod) do
    name = :"telemetry_metadata7_#{System.unique_integer([:positive])}"
    start_supervised!({mod, [name: name, push_sender: nil]})
    name
  end

  @call [:a2a, :agent, :call]

  test "agent call span, task reply: start has agent+streaming, stop adds task keys" do
    name = start_agent(TaskAgent)
    capture(@call, fn -> assert {:ok, _task} = AshA2A.Protocol.call(name, "hello") end)

    start = next_meta(@call ++ [:start])
    assert_documented(@call ++ [:start], start, [:agent, :streaming])
    assert start.streaming == false

    stop = next_meta(@call ++ [:stop])

    assert_documented(@call ++ [:stop], stop, [:agent, :streaming, :task_id, :status, :context_id])
  end

  test "agent call span, message reply: stop carries message_id and context_id" do
    name = start_agent(MessageAgent)
    capture(@call, fn -> assert {:ok, _msg} = AshA2A.Protocol.call(name, "hello") end)

    _ = next_meta(@call ++ [:start])
    stop = next_meta(@call ++ [:stop])
    assert_documented(@call ++ [:stop], stop, [:agent, :streaming, :message_id, :context_id])
    refute Map.has_key?(stop, :task_id)
  end

  @req [:ash_a2a, :transport, :request]

  test "request span metadata is binding (+ caller keys), documented in the catalog" do
    capture(@req, fn ->
      AshA2A.Protocol.Telemetry.request_span(:http_json, %{route: "tasks"}, fn -> {:ok, true} end)

      AshA2A.Protocol.Telemetry.request_span(:grpc, %{rpc: :send_message}, fn -> {:err, false} end)
    end)

    http_start = next_meta(@req ++ [:start])
    assert_documented(@req ++ [:start], http_start, [:binding, :route])
    assert http_start.binding == :http_json
    assert_documented(@req ++ [:stop], next_meta(@req ++ [:stop]), [:binding, :route])

    grpc_start = next_meta(@req ++ [:start])
    assert_documented(@req ++ [:start], grpc_start, [:binding, :rpc])
    assert grpc_start.binding == :grpc
    assert_documented(@req ++ [:stop], next_meta(@req ++ [:stop]), [:binding, :rpc])
    assert_documented(@req ++ [:error], next_meta(@req ++ [:error]), [:binding, :rpc])
  end

  test "catalog no longer documents the stale transport/method keys" do
    for suffix <- [:start, :stop, :exception, :error] do
      keys = catalog_keys(@req ++ [suffix])
      refute :transport in keys
      refute :method in keys
      assert :binding in keys
    end
  end
end
