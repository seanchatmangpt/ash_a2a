defmodule AshA2A.GRPCFixes12Test.Handler do
  @moduledoc """
  Real `AshA2A.Protocol.JSONRPC` handler that, like `AshA2A.Transport.Plug`,
  reads `ctx.principal` (strict map access) and asks the real EchoAgent. A
  gRPC call context without `:principal` raises `KeyError` here.
  """

  @behaviour AshA2A.Protocol.JSONRPC

  alias AshA2A.Transport.Runtime

  @impl AshA2A.Protocol.JSONRPC
  def handle_send(message, _params, %{agent: agent}), do: AshA2A.Protocol.call(agent, message)

  @impl AshA2A.Protocol.JSONRPC
  def handle_get(task_id, _params, ctx) do
    GenServer.call(ctx.agent, {:ash_a2a_get_task, ctx.principal, task_id})
  end

  @impl AshA2A.Protocol.JSONRPC
  def handle_cancel(task_id, _params, ctx) do
    GenServer.call(ctx.agent, {:ash_a2a_get_task, ctx.principal, task_id})
  end

  @impl AshA2A.Protocol.JSONRPC
  def handle_list(params, ctx) do
    {:ok, %{tasks: tasks} = result} =
      GenServer.call(ctx.agent, {:ash_a2a_list_tasks, ctx.principal, params})

    {:ok, %{result | tasks: Enum.map(tasks, &Runtime.wire_task/1)}}
  end
end

defmodule AshA2A.GRPCFixes12Test do
  @moduledoc """
  gRPC fixes: (3) anonymous calls carry `principal: :anonymous` so ListTasks
  does not raise KeyError; (11) request-bridge failures never echo exception
  text to the client. Real cowboy listener, real Mint gRPC client, real agent.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Test.Fixture.EchoAgent
  alias Lf.A2a.V1, as: Pb

  @endpoint AshA2A.Transport.GRPC.Server.Endpoint

  setup do
    {_sup, _registry} =
      AshA2A.Test.AgentSupervisorCase.start_supervised_agents!(__MODULE__, [EchoAgent])

    transport = Module.concat(__MODULE__, Transport)
    start_supervised!({AshA2A.A2ATransport, name: transport})

    Application.put_env(:ash_a2a, AshA2A.Transport.GRPC.Server,
      handler: AshA2A.GRPCFixes12Test.Handler,
      ctx: %{agent: EchoAgent, opts: [], transport: transport}
    )

    prior = Application.fetch_env(:ash_a2a, @endpoint)
    Application.put_env(:ash_a2a, @endpoint, allow_anonymous: true)

    on_exit(fn ->
      Application.delete_env(:ash_a2a, AshA2A.Transport.GRPC.Server)

      case prior do
        {:ok, v} -> Application.put_env(:ash_a2a, @endpoint, v)
        :error -> Application.delete_env(:ash_a2a, @endpoint)
      end
    end)

    {:ok, _} =
      DynamicSupervisor.start_link(
        strategy: :one_for_one,
        name: Module.concat(__MODULE__, ClientSup)
      )

    {:ok, _pid, port} = GRPC.Server.start_endpoint(@endpoint, 0)

    on_exit(fn ->
      try do
        GRPC.Server.stop_endpoint(@endpoint)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, channel} = GRPC.Stub.connect("localhost:#{port}", adapter: GRPC.Client.Adapters.Mint)
    {:ok, %{channel: channel}}
  end

  test "anonymous ListTasks returns an empty list, not INTERNAL", %{channel: channel} do
    assert {:ok, %Pb.ListTasksResponse{tasks: []}} =
             Lf.A2a.V1.A2AService.Stub.list_tasks(channel, %Pb.ListTasksRequest{})
  end

  test "request-bridge failures never carry exception text", %{channel: channel} do
    req = %Pb.SendMessageRequest{
      message: %Pb.Message{
        message_id: AshA2A.Protocol.ID.generate("fx12"),
        role: :ROLE_USER,
        parts: [%Pb.Part{content: nil}]
      }
    }

    case Lf.A2a.V1.A2AService.Stub.send_message(channel, req) do
      {:error, %GRPC.RPCError{status: 3, message: message}} ->
        refute message =~ "bad request:"
        refute message =~ "** ("
        refute message =~ "%"

      {:error, %GRPC.RPCError{message: message}} ->
        refute message =~ "** ("

      {:ok, _} ->
        :ok
    end
  end
end
