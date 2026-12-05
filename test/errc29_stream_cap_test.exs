defmodule AshA2A.Errc29StreamCapTest.FiveChunkAgent do
  @moduledoc "Real `AshA2A.Agent` whose `handle_message/2` streams five text chunks."

  use AshA2A.Agent,
    resource_or_domain: AshA2A.Test.Fixture.Echo,
    name: "errc29_stream_cap_agent"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context) do
    {:stream, Stream.map(1..5, fn i -> AshA2A.Protocol.Part.Text.new("chunk #{i}") end)}
  end
end

defmodule AshA2A.Errc29StreamCapTest do
  @moduledoc """
  Stream cap court: `Runtime.wrap_stream/4` refuses a stream over
  `:ash_a2a, :max_stream_chunks` / `:max_stream_bytes` with
  `:stream_too_large`, emits `[:a2a, :stream, :refused]`, and the task folds
  to FAILED. Under the cap the same agent completes. Real agent, real
  transport plug, real telemetry handler; final state asserted.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Errc29StreamCapTest.FiveChunkAgent
  alias AshA2A.TestSupport.Eventually

  setup do
    for key <- [:max_stream_chunks, :max_stream_bytes] do
      prior = Application.fetch_env(:ash_a2a, key)

      on_exit(fn ->
        case prior do
          {:ok, v} -> Application.put_env(:ash_a2a, key, v)
          :error -> Application.delete_env(:ash_a2a, key)
        end
      end)
    end

    parent = self()
    handler_id = "errc29-stream-refused-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:a2a, :stream, :refused],
        fn _event, measurements, metadata, _cfg ->
          send(parent, {:refused, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    name = :"errc29_agent_#{System.unique_integer([:positive])}"
    start_supervised!({FiveChunkAgent, name: name})

    {:ok,
     plug_opts: AshA2A.Transport.Plug.init(agent: name, base_url: "http://localhost:4000/a2a")}
  end

  defp authenticate(conn) do
    opts =
      AshA2A.Protocol.Plug.Auth.init(
        schemes: %{"bearer_auth" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"}},
        verify: fn
          "bearer_auth", "errc29-token", _conn -> {:ok, %{id: "errc29-user"}}
          _scheme, _credential, _conn -> {:error, "invalid token"}
        end
      )

    conn
    |> Plug.Conn.put_req_header("authorization", "Bearer errc29-token")
    |> AshA2A.Protocol.Plug.Auth.call(opts)
  end

  defp call(plug_opts, method, params) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => method,
        "params" => params
      })

    :post
    |> Plug.Test.conn("/", body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> authenticate()
    |> AshA2A.Transport.Plug.call(plug_opts)
  end

  # Drives message/stream and returns the task id from the snapshot frame.
  defp stream_task_id(plug_opts) do
    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("go"))
    conn = call(plug_opts, "message/stream", %{"message" => encoded})
    assert conn.status == 200

    [%{"result" => %{"task" => %{"id" => task_id}}} | _] =
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.map(fn "data: " <> json -> Jason.decode!(json) end)

    task_id
  end

  defp task_state(plug_opts, task_id) do
    body = call(plug_opts, "tasks/get", %{"id" => task_id}).resp_body
    get_in(Jason.decode!(body), ["result", "status", "state"])
  end

  defp await_state(plug_opts, task_id, state) do
    Eventually.eventually(fn -> task_state(plug_opts, task_id) == state end,
      message: "task #{task_id} never reached #{state}"
    )
  end

  test "chunk cap exceeded: task folds to FAILED and refusal telemetry fires", %{plug_opts: opts} do
    Application.put_env(:ash_a2a, :max_stream_chunks, 2)
    Application.delete_env(:ash_a2a, :max_stream_bytes)

    task_id = stream_task_id(opts)

    await_state(opts, task_id, "TASK_STATE_FAILED")

    assert_receive {:refused, %{count: 2, bytes: bytes},
                    %{task_id: ^task_id, reason: :stream_too_large}},
                   5_000

    assert bytes > 0
  end

  test "byte cap exceeded: task folds to FAILED and refusal telemetry fires", %{plug_opts: opts} do
    Application.put_env(:ash_a2a, :max_stream_bytes, 1)
    Application.delete_env(:ash_a2a, :max_stream_chunks)

    task_id = stream_task_id(opts)

    await_state(opts, task_id, "TASK_STATE_FAILED")

    assert_receive {:refused, %{count: 0, bytes: 0},
                    %{task_id: ^task_id, reason: :stream_too_large}},
                   5_000
  end

  test "under both caps: task COMPLETED, all chunks stored, no refusal event", %{plug_opts: opts} do
    Application.put_env(:ash_a2a, :max_stream_chunks, 5)
    Application.put_env(:ash_a2a, :max_stream_bytes, 1_000_000)

    task_id = stream_task_id(opts)

    await_state(opts, task_id, "TASK_STATE_COMPLETED")

    body = call(opts, "tasks/get", %{"id" => task_id}).resp_body
    assert [%{"parts" => parts}] = Jason.decode!(body)["result"]["artifacts"]
    assert Enum.map(parts, & &1["text"]) == Enum.map(1..5, &"chunk #{&1}")

    refute_received {:refused, _, %{task_id: ^task_id}}
  end
end
