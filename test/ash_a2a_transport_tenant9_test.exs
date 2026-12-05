# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2ATransportTenant9Test.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2ATransportTenant9Test.Domain,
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

defmodule AshA2ATransportTenant9Test.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2ATransportTenant9Test.Converse)
  end
end

defmodule AshA2ATransportTenant9Test.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2ATransportTenant9Test.Converse,
    name: "transport_tenant9_agent",
    require_authenticated_caller: true,
    execution: [mode: :inline]
end

defmodule AshA2ATransportTenant9Test do
  @moduledoc """
  McCord audit #8: a task created under a transport-bound tenant must stay
  visible (get/cancel/list/resubscribe) to its own tenant+owner, and invisible
  (-32001 / empty list) to another tenant and to a tenantless caller. Untenanted
  behaviour is unchanged. Real bearer auth, real agent, real `Plug.Test`.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{JSON, Message, Part}
  alias AshA2A.Transport.Plug, as: Transport

  @schemes %{"bearer" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"}}

  def verify("bearer", token, _conn), do: {:ok, %{sub: token}}

  setup do
    agent = :"transport_tenant9_#{System.unique_integer([:positive])}"
    start_supervised!({AshA2ATransportTenant9Test.Agent, name: agent})

    %{
      auth: AshA2A.Protocol.Plug.Auth.init(schemes: @schemes, verify: &__MODULE__.verify/3),
      plug: Transport.init(agent: agent, base_url: "http://x/a2a", resubscribe_timeout: 500)
    }
  end

  defp call(ctx, user, tenant, method, params) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => method,
        "params" => params
      })

    conn =
      Plug.Test.conn(:post, "/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> user)
      |> AshA2A.Protocol.Plug.Auth.call(ctx.auth)

    conn =
      if tenant,
        do: AshA2A.Protocol.Plug.put_metadata(conn, %{"ash_a2a.tenant" => tenant}),
        else: conn

    Transport.call(conn, ctx.plug)
  end

  defp rpc(ctx, user, tenant, method, params) do
    ctx |> call(user, tenant, method, params) |> Map.fetch!(:resp_body) |> Jason.decode!()
  end

  defp send_task(ctx, user, tenant) do
    msg =
      struct(Message.new_user([Part.Data.new(%{"say" => "hello"})]),
        metadata: %{"skill" => "converse"}
      )

    {:ok, encoded} = JSON.encode(msg)

    assert %{"result" => res} =
             rpc(ctx, user, tenant, "message/send", %{
               "message" => encoded,
               "metadata" => %{"skill" => "converse"}
             })

    get_in(res, ["task", "id"]) || res["id"]
  end

  defp task_id_of(%{"result" => result}), do: (result["task"] || result)["id"]

  defp listed_ids(%{"result" => %{"tasks" => tasks}}), do: Enum.map(tasks, & &1["id"])

  test "tenant A sees its own task on get, list, resubscribe and cancel", ctx do
    id = send_task(ctx, "alice", "A")

    assert task_id_of(rpc(ctx, "alice", "A", "tasks/get", %{"id" => id})) == id
    assert id in listed_ids(rpc(ctx, "alice", "A", "tasks/list", %{}))

    conn = call(ctx, "alice", "A", "tasks/resubscribe", %{"id" => id})
    refute conn.resp_body =~ "-32001"

    # Terminal task: cancel is typed not-cancelable (-32002), never not-found.
    assert %{"error" => %{"code" => code}} =
             rpc(ctx, "alice", "A", "tasks/cancel", %{"id" => id})

    assert code != -32001
  end

  test "tenant B and tenantless callers get -32001 / empty list for tenant A's task", ctx do
    id = send_task(ctx, "alice", "A")

    for tenant <- ["B", nil] do
      assert %{"error" => %{"code" => -32001}} =
               rpc(ctx, "alice", tenant, "tasks/get", %{"id" => id})

      assert %{"error" => %{"code" => -32001}} =
               rpc(ctx, "alice", tenant, "tasks/cancel", %{"id" => id})

      assert %{"error" => %{"code" => -32001}} =
               rpc(ctx, "alice", tenant, "tasks/resubscribe", %{"id" => id})

      refute id in listed_ids(rpc(ctx, "alice", tenant, "tasks/list", %{}))
    end
  end

  test "another owner under the same tenant cannot see the task", ctx do
    id = send_task(ctx, "alice", "A")

    assert %{"error" => %{"code" => -32001}} =
             rpc(ctx, "mallory", "A", "tasks/get", %{"id" => id})
  end

  test "non-tenanted behaviour is unchanged", ctx do
    id = send_task(ctx, "alice", nil)

    assert task_id_of(rpc(ctx, "alice", nil, "tasks/get", %{"id" => id})) == id
    assert id in listed_ids(rpc(ctx, "alice", nil, "tasks/list", %{}))

    # A tenanted caller never sees an untenanted task.
    assert %{"error" => %{"code" => -32001}} =
             rpc(ctx, "alice", "A", "tasks/get", %{"id" => id})
  end
end
