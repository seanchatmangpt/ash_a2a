defmodule AshA2A.ERRC24GRPCUplinkTest.Adapter do
  @moduledoc false
  # Hand-written adapter exposing the call's metadata (payload is the header map),
  # as the real cowboy adapter does. Not a mock: it holds no expectations.
  def get_headers(headers), do: headers
  def set_headers(_headers, _new), do: :ok
end

defmodule AshA2A.ERRC24GRPCUplinkTest do
  @moduledoc """
  ERRC-24 courts for `AshA2A.Transport.GRPC.Server.send_live_message/2`'s uplink
  reader.

  Why not over the wire: the request enumerable is produced by the HTTP/2 adapter,
  and no client behaviour makes it raise mid-read (a cancel kills the handler, an
  undecodable frame arrives as a typed marker). So the RPC function is driven
  directly with a real `GRPC.Server.Stream` (hand-written adapter + reply
  interface that delivers each frame to this process), a real `Live` session on a
  real agent, and a request enumerable that really raises. Everything observed is
  final state: the returned/raised outcome, the frames written, and the registered
  live sessions. No sleeps, no mocks.
  """

  use ExUnit.Case, async: false

  alias AshA2A.ERRC24GRPCUplinkTest.Adapter
  alias Lf.A2a.V1, as: Pb

  @server AshA2A.Transport.GRPC.Server
  @endpoint AshA2A.Transport.GRPC.Server.Endpoint

  defmodule LiveAgent do
    use AshA2A.Protocol.Agent,
      name: "errc24-live",
      description: "streaming; 'done' completes",
      capabilities: %{streaming: true}

    @impl AshA2A.Protocol.Agent
    def handle_message(message, _ctx) do
      case AshA2A.Protocol.Message.text(message) do
        "done" -> {:reply, [AshA2A.Protocol.Part.Text.new("ok")]}
        _ -> {:input_required, [AshA2A.Protocol.Part.Text.new("more?")]}
      end
    end
  end

  setup do
    saved =
      for key <- [@server, @endpoint] do
        case Application.fetch_env(:ash_a2a, key) do
          {:ok, v} -> {key, {:ok, v}}
          :error -> {key, :error}
        end
      end

    on_exit(fn ->
      for {key, prior} <- saved do
        case prior do
          {:ok, v} -> Application.put_env(:ash_a2a, key, v)
          :error -> Application.delete_env(:ash_a2a, key)
        end
      end
    end)

    start_supervised!({LiveAgent, []})

    unless Process.whereis(AshA2A.Transport.Live.Registry),
      do: start_supervised!(AshA2A.Transport.Live.Supervisor)

    transport = Module.concat(__MODULE__, Transport)
    start_supervised!({AshA2A.A2ATransport, name: transport})

    Application.put_env(:ash_a2a, @server,
      ctx: %{agent: LiveAgent, opts: %{}, transport: transport, principal: :anonymous}
    )

    Application.put_env(:ash_a2a, @endpoint, allow_anonymous: true)
    :ok
  end

  defp live_stream do
    me = self()

    %GRPC.Server.Stream{
      adapter: Adapter,
      payload: %{"a2a-version" => "1.1"},
      __interface__: %{
        send_reply: fn stream, reply, _opts ->
          send(me, {:frame, reply})
          stream
        end
      }
    }
  end

  defp frames(acc \\ []) do
    receive do
      {:frame, f} -> frames([f | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp session_pids do
    Registry.select(AshA2A.Transport.Live.registry(), [{{{:session, :_}, :"$1", :_}, [], [:"$1"]}])
  end

  defp request(text) do
    %Pb.StreamRequest{
      payload:
        {:send_message,
         %Pb.SendMessageRequest{
           message: %Pb.Message{
             message_id: AshA2A.Protocol.ID.generate("e24"),
             role: :ROLE_USER,
             parts: [%Pb.Part{content: {:text, text}}]
           }
         }}
    }
  end

  defp assert_no_new_sessions(before) do
    AshA2A.TestSupport.Eventually.eventually(fn -> session_pids() -- before == [] end,
      message: "live session leaked"
    )
  end

  test "a request stream that raises mid-read ends the RPC INTERNAL(13) 'live uplink failed'" do
    before = session_pids()
    mat = live_stream()

    # First element is accepted (opens real work), the second raises mid-read.
    reqs =
      Stream.concat([request("ask")], Stream.map([:boom], fn _ -> raise "uplink boom" end))

    error =
      assert_raise GRPC.RPCError, fn -> @server.send_live_message(reqs, mat) end

    assert error.status == 13
    assert error.message == "live uplink failed"
    assert_no_new_sessions(before)
  end

  test "a request stream that raises before yielding anything is INTERNAL(13) too" do
    before = session_pids()
    reqs = Stream.map([:boom], fn _ -> raise "first-read boom" end)

    error = assert_raise GRPC.RPCError, fn -> @server.send_live_message(reqs, live_stream()) end

    assert error.status == 13
    assert error.message == "live uplink failed"
    assert_no_new_sessions(before)
  end

  test "a normal end-of-stream half-closes cleanly with no error and releases the session" do
    before = session_pids()
    mat = live_stream()

    assert {:ok, ^mat, :noreply} = @server.send_live_message([request("done")], mat)

    written = frames()
    assert written != [], "the accepted request must have produced downlink frames"
    assert Enum.all?(written, &match?(%Pb.StreamResponse{}, &1))
    refute Enum.any?(written, &match?(%Pb.StreamResponse{payload: {:error, _}}, &1))
    assert_no_new_sessions(before)
  end

  test "an empty request stream (immediate half-close) ends the RPC cleanly" do
    before = session_pids()
    mat = live_stream()

    assert {:ok, ^mat, :noreply} = @server.send_live_message([], mat)

    assert frames() == []
    assert_no_new_sessions(before)
  end
end
