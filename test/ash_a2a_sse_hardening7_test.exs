defmodule AshA2A.SseHardening7Test.ClosedAdapter do
  @moduledoc false
  # Real Plug.Adapters.Test.Conn behaviour except every chunk write reports a
  # reset client socket (`{:error, :closed}`).
  alias Plug.Adapters.Test.Conn, as: T

  defdelegate send_resp(s, st, h, b), to: T
  defdelegate send_file(s, st, h, f, o, l), to: T
  defdelegate send_chunked(s, st, h), to: T
  defdelegate read_req_body(s, o), to: T
  defdelegate inform(s, st, h), to: T
  defdelegate upgrade(s, p, o), to: T
  defdelegate push(s, p, h), to: T
  defdelegate get_peer_data(s), to: T
  defdelegate get_http_protocol(s), to: T

  def chunk(_state, _body), do: {:error, :closed}
end

defmodule AshA2A.SseHardening7Test.StreamAgent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "sse7-stream", description: "streams three parts"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context),
    do: {:stream, Stream.map(1..3, &AshA2A.Protocol.Part.Text.new("part #{&1}"))}
end

defmodule AshA2A.SseHardening7Test.AskAgent do
  @moduledoc false
  use AshA2A.Protocol.Agent, name: "sse7-ask", description: "leaves tasks input-required"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context),
    do: {:input_required, [AshA2A.Protocol.Part.Text.new("more?")]}
end

defmodule AshA2A.SseHardening7Test do
  @moduledoc """
  Hardening court for `AshA2A.Protocol.Plug.SSE`: a reset client socket ends
  the stream without raising, an idle timeout closes with an explicit
  StreamError frame (after SSE comment keepalives), and the stream response
  disables proxy buffering. Real agents, real Plug.Test conns.
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias AshA2A.Protocol.Plug.SSE
  alias AshA2A.SseHardening7Test.{AskAgent, ClosedAdapter, StreamAgent}

  defp closed_conn do
    %{conn(:post, "/", "") | adapter: {ClosedAdapter, elem(conn(:post, "/", "").adapter, 1)}}
  end

  defp boot(mod) do
    name = :"sse7_agent_#{System.unique_integer([:positive])}"
    start_supervised!({mod, name: name})
    name
  end

  test "stream_message on a reset socket returns without raising" do
    agent = boot(StreamAgent)
    message = AshA2A.Protocol.Message.new_user("go")

    conn = SSE.stream_message(closed_conn(), agent, message, 1)

    assert %Plug.Conn{} = conn
  end

  test "subscribe_task on a reset socket returns without raising" do
    agent = boot(AskAgent)
    {:ok, task} = AshA2A.Protocol.call(agent, "hello")

    conn = SSE.subscribe_task(closed_conn(), agent, task.id, 1, 5_000)

    assert %Plug.Conn{} = conn
  end

  test "idle timeout emits keepalives then a terminal StreamError frame" do
    agent = boot(AskAgent)
    {:ok, task} = AshA2A.Protocol.call(agent, "hello")
    old = Application.get_env(:ash_a2a, :sse_keepalive_ms)
    Application.put_env(:ash_a2a, :sse_keepalive_ms, 20)

    on_exit(fn ->
      if old,
        do: Application.put_env(:ash_a2a, :sse_keepalive_ms, old),
        else: Application.delete_env(:ash_a2a, :sse_keepalive_ms)
    end)

    conn = SSE.subscribe_task(conn(:post, "/", ""), agent, task.id, 1, 100)

    assert conn.state == :chunked
    assert conn.resp_body =~ ": keepalive\n\n"
    assert conn.resp_body =~ "STREAM_IDLE_TIMEOUT"
    # the timeout frame is last, after the keepalives
    {ka, _} = :binary.match(conn.resp_body, ": keepalive")
    {to, _} = :binary.match(conn.resp_body, "STREAM_IDLE_TIMEOUT")
    assert ka < to
  end

  test "stream responses disable proxy buffering" do
    agent = boot(AskAgent)
    {:ok, task} = AshA2A.Protocol.call(agent, "hello")

    conn = SSE.subscribe_task(conn(:post, "/", ""), agent, task.id, 1, 30)

    assert Plug.Conn.get_resp_header(conn, "x-accel-buffering") == ["no"]
  end
end
