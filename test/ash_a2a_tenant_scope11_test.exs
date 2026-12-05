# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2ATenantScope11Test.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2ATenantScope11Test.Domain,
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

defmodule AshA2ATenantScope11Test.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2ATenantScope11Test.Converse)
  end
end

defmodule AshA2ATenantScope11Test.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2ATenantScope11Test.Converse,
    name: "tenant_scope11_agent",
    require_authenticated_caller: true,
    execution: [mode: :inline]
end

defmodule AshA2ATenantScope11Test do
  @moduledoc """
  D6/D7: HTTP+JSON read/list/cancel derive the tenant from the path segment,
  else the trusted `put_metadata` tenant (never `params.metadata`), so a task
  created under a put_metadata tenant stays visible to its own caller. A
  keyword-list init `:metadata` never crashes either transport.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{JSON, Message, Part}
  alias AshA2A.Transport.HTTPJSON

  setup do
    agent = :"tenant_scope11_#{System.unique_integer([:positive])}"
    start_supervised!({AshA2ATenantScope11Test.Agent, name: agent})
    %{agent: agent, opts: HTTPJSON.init(agent: agent, base_url: "http://x/a2a")}
  end

  defp req(method, path, opts, user, tenant, body \\ nil) do
    conn = Plug.Test.conn(method, path, body && Jason.encode!(body))

    conn =
      if body, do: Plug.Conn.put_req_header(conn, "content-type", "application/json"), else: conn

    conn = AshA2A.Protocol.Plug.Auth.put_identity(conn, %{identity: user})

    conn =
      if tenant,
        do: AshA2A.Protocol.Plug.put_metadata(conn, %{"ash_a2a.tenant" => tenant}),
        else: conn

    HTTPJSON.call(conn, opts)
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp create(opts, user, tenant) do
    msg =
      struct(Message.new_user([Part.Data.new(%{"say" => "hello"})]),
        metadata: %{"skill" => "converse"}
      )

    {:ok, encoded} = JSON.encode(msg)

    conn =
      req(:post, "/message:send", opts, user, tenant, %{
        "message" => encoded,
        "metadata" => %{"skill" => "converse"}
      })

    %{"task" => %{"id" => id}} = json(conn)
    id
  end

  defp listed(conn), do: conn |> json() |> Map.fetch!("tasks") |> Enum.map(& &1["id"])

  test "put_metadata tenant: owner reads, lists and cancels own task", %{opts: opts} do
    id = create(opts, "alice", "acme")

    assert req(:get, "/tasks/#{id}", opts, "alice", "acme").status == 200
    assert id in listed(req(:get, "/tasks", opts, "alice", "acme"))

    cancel = req(:post, "/tasks/#{id}:cancel", opts, "alice", "acme")
    refute cancel.status == 404
  end

  test "other tenant, no tenant and other owner cannot see it", %{opts: opts} do
    id = create(opts, "alice", "acme")

    for {user, tenant} <- [{"alice", "other"}, {"alice", nil}, {"mallory", "acme"}] do
      assert req(:get, "/tasks/#{id}", opts, user, tenant).status == 404
      assert req(:post, "/tasks/#{id}:cancel", opts, user, tenant).status == 404
      refute id in listed(req(:get, "/tasks", opts, user, tenant))
    end
  end

  test "path tenant still scopes reads", %{opts: opts} do
    id = create(opts, "alice", nil) |> then(fn _ -> create(opts, "alice", "acme") end)

    assert req(:get, "/acme/tasks/#{id}", opts, "alice", nil).status == 200
    assert req(:get, "/other/tasks/#{id}", opts, "alice", nil).status == 404
  end

  test "keyword init :metadata does not crash HTTP+JSON", %{agent: agent} do
    opts = HTTPJSON.init(agent: agent, base_url: "http://x/a2a", metadata: [foo: "bar"])
    id = create(opts, "alice", "acme")
    assert req(:get, "/tasks/#{id}", opts, "alice", "acme").status == 200
  end

  test "keyword init :metadata does not crash JSON-RPC read path", %{agent: agent} do
    plug =
      AshA2A.Transport.Plug.init(agent: agent, base_url: "http://x/a2a", metadata: [foo: "bar"])

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tasks/get",
        "params" => %{"id" => "nope"}
      })

    conn =
      Plug.Test.conn(:post, "/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> AshA2A.Protocol.Plug.Auth.put_identity(%{identity: "alice"})
      |> AshA2A.Transport.Plug.call(plug)

    assert %{"error" => %{"code" => -32001}} = Jason.decode!(conn.resp_body)
  end
end
