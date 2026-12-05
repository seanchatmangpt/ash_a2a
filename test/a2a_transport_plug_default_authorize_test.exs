defmodule AshA2ATransportPlugDefaultAuthorizeTest.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2ATransportPlugDefaultAuthorizeTest.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshA2A]

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end

  actions do
    defaults([:read])

    action :converse, :map do
      argument(:say, :string, allow_nil?: false)
      run(fn input, _context -> {:ok, %{say: input.arguments.say}} end)
    end
  end

  a2a do
    skill(:converse, :converse, consequence: :observe)
  end
end

defmodule AshA2ATransportPlugDefaultAuthorizeTest.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2ATransportPlugDefaultAuthorizeTest.Converse)
  end
end

defmodule AshA2ATransportPlugDefaultAuthorizeTest.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2ATransportPlugDefaultAuthorizeTest.Converse,
    name: "transport_default_authorize_agent",
    require_authenticated_caller: true,
    execution: [mode: :inline]
end

defmodule AshA2ATransportPlugDefaultAuthorizeTest do
  @moduledoc """
  V2611-1064: the wrapper `AshA2A.A2ATransport.Plug` inits `Protocol.Plug`,
  which resolves an omitted `:authorize_task` to `:deny`. An explicit
  `:allow_all` is "no extra authorizer" so the owner's own task is served
  (ownership stays enforced by the transport runtime) and a foreign principal
  is refused; the omitted default and explicit `:deny` refuse even the owner. Real bearer auth, real
  agent, real `Plug.Test`, no mocks.
  """

  use ExUnit.Case, async: true

  alias AshA2A.A2ATransport.Plug, as: TransportPlug
  alias AshA2A.Protocol.{JSON, Message, Part}

  @schemes %{"bearer" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"}}

  def verify("bearer", token, _conn), do: {:ok, %{sub: token}}

  setup do
    uniq = System.unique_integer([:positive])
    agent = :"transport_default_authorize_#{uniq}"
    transport = :"a2a_transport_default_authorize_#{uniq}"

    start_supervised!({AshA2ATransportPlugDefaultAuthorizeTest.Agent, name: agent})
    start_supervised!({AshA2A.A2ATransport, name: transport})

    base = [agent: agent, base_url: "http://x/a2a", transport: transport]

    %{
      auth: AshA2A.Protocol.Plug.Auth.init(schemes: @schemes, verify: &__MODULE__.verify/3),
      default_plug: TransportPlug.init(base),
      open_plug: TransportPlug.init(base ++ [authorize_task: :allow_all]),
      deny_plug: TransportPlug.init(base ++ [authorize_task: :deny])
    }
  end

  defp rpc(ctx, plug, user, method, params) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => method,
        "params" => params
      })

    Plug.Test.conn(:post, "/", body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> user)
    |> AshA2A.Protocol.Plug.Auth.call(ctx.auth)
    |> TransportPlug.call(plug)
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  defp create_task(ctx, user) do
    parts = [Part.Data.new(%{"say" => "hello"})]
    msg = struct(Message.new_user(parts), metadata: %{"skill" => "converse"})
    {:ok, encoded} = JSON.encode(msg)

    assert %{"result" => res} =
             rpc(ctx, ctx.open_plug, user, "message/send", %{"message" => encoded})

    get_in(res, ["task", "id"]) || res["id"]
  end

  test "explicit :allow_all serves the owner's task and refuses a foreign principal", ctx do
    task_id = create_task(ctx, "alice")

    assert %{"result" => result} =
             rpc(ctx, ctx.open_plug, "alice", "tasks/get", %{"id" => task_id})

    assert (result["task"] || result)["id"] == task_id

    assert %{"error" => %{"code" => -32_001}} =
             rpc(ctx, ctx.open_plug, "bob", "tasks/get", %{"id" => task_id})
  end

  test "omitted authorize_task defaults to :deny and refuses even the owner", ctx do
    assert ctx.default_plug.a2a.authorize_task == :deny
    task_id = create_task(ctx, "alice")

    assert %{"error" => %{"code" => -32_001}} =
             rpc(ctx, ctx.default_plug, "alice", "tasks/get", %{"id" => task_id})
  end

  test "explicit authorize_task: :deny refuses even the owner", ctx do
    task_id = create_task(ctx, "alice")

    assert %{"error" => %{"code" => -32_001}} =
             rpc(ctx, ctx.deny_plug, "alice", "tasks/get", %{"id" => task_id})
  end
end
