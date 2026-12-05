defmodule AshA2ATransportPlugTenantDropTest.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2ATransportPlugTenantDropTest.Domain,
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

defmodule AshA2ATransportPlugTenantDropTest.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2ATransportPlugTenantDropTest.Converse)
  end
end

defmodule AshA2ATransportPlugTenantDropTest.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2ATransportPlugTenantDropTest.Converse,
    name: "transport_tenant_drop_agent",
    require_authenticated_caller: true,
    execution: [mode: :inline]
end

defmodule AshA2ATransportPlugTenantDropTest do
  @moduledoc """
  V2611-3703: a caller-supplied `params.message`-level `metadata` carrying
  `"ash_a2a.tenant"` / `"a2a.tenant"` must not scope the created task to that
  tenant on the JSON-RPC transport plug (parity with `http_json.ex`). Observed
  through the wire: an untenanted `tasks/get` by the same principal finds the
  task only when no forged tenant was recorded. Real bearer auth, real agent,
  real `Plug.Test`, no mocks.
  """

  use ExUnit.Case, async: true

  alias AshA2A.A2ATransport.Plug, as: TransportPlug
  alias AshA2A.Protocol.{JSON, Message, Part}

  @schemes %{"bearer" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"}}

  def verify("bearer", token, _conn), do: {:ok, %{sub: token}}

  setup do
    uniq = System.unique_integer([:positive])
    agent = :"transport_tenant_drop_#{uniq}"
    transport = :"a2a_transport_tenant_drop_#{uniq}"

    start_supervised!({AshA2ATransportPlugTenantDropTest.Agent, name: agent})
    start_supervised!({AshA2A.A2ATransport, name: transport})

    %{
      auth: AshA2A.Protocol.Plug.Auth.init(schemes: @schemes, verify: &__MODULE__.verify/3),
      plug:
        TransportPlug.init(
          agent: agent,
          base_url: "http://x/a2a",
          transport: transport,
          authorize_task: :allow_all
        )
    }
  end

  defp rpc(ctx, user, method, params) do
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
    |> TransportPlug.call(ctx.plug)
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  defp send_with(ctx, user, forged_metadata) do
    msg =
      struct(Message.new_user([Part.Data.new(%{"say" => "hello"})]),
        metadata: %{"skill" => "converse"}
      )

    {:ok, encoded} = JSON.encode(msg)

    assert %{"result" => res} =
             rpc(ctx, user, "message/send", %{
               "message" => encoded,
               "metadata" => Map.put(forged_metadata, "skill", "converse")
             })

    get_in(res, ["task", "id"]) || res["id"]
  end

  for key <- ["ash_a2a.tenant", "a2a.tenant"] do
    test "forged #{key} in params.metadata does not tenant-scope the task", ctx do
      task_id = send_with(ctx, "alice", %{unquote(key) => "victim"})

      assert %{"result" => result} = rpc(ctx, "alice", "tasks/get", %{"id" => task_id})
      assert (result["task"] || result)["id"] == task_id
    end
  end
end
