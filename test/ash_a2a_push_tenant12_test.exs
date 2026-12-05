# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule PushTenant12Test.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: PushTenant12Test.Domain,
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

defmodule PushTenant12Test.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(PushTenant12Test.Converse)
  end
end

defmodule PushTenant12Test.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: PushTenant12Test.Converse,
    name: "push_tenant12_agent",
    require_authenticated_caller: true,
    execution: [mode: :inline]
end

defmodule PushTenant12Test do
  @moduledoc """
  McCord findings 5 and 15.

  Push-config REST routes derive the caller from the tenant-scoped principal
  (`scoped_caller/1`), so a task created under `/acme/` is reachable for push
  configuration only under `/acme/`; and the unauthenticated
  `skills.schema.json` never leaks Elixir module names.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{JSON, Message, Part}
  alias AshA2A.Transport.HTTPJSON
  alias AshA2A.Transport.SchemaEndpoints

  @hook "http://127.0.0.1:9/hook"

  setup do
    uniq = System.unique_integer([:positive])
    agent = :"push_tenant12_#{uniq}"
    transport = :"push_tenant12_transport_#{uniq}"
    start_supervised!({PushTenant12Test.Agent, name: agent})

    start_supervised!(
      {AshA2A.A2ATransport,
       name: transport,
       push: [allow_http: true, allow_cidrs: ["127.0.0.1/32"], signing_secret: "push-tenant12"]}
    )

    opts =
      HTTPJSON.init(
        agent: agent,
        base_url: "http://x/a2a",
        transport: transport,
        push_notifications: true,
        serve_schemas: true,
        schema_index: PushTenant12Test.Domain
      )

    %{opts: opts}
  end

  defp req(method, path, opts, body \\ nil) do
    conn = Plug.Test.conn(method, path, body && Jason.encode!(body))

    conn =
      if body, do: Plug.Conn.put_req_header(conn, "content-type", "application/json"), else: conn

    conn
    |> AshA2A.Protocol.Plug.Auth.put_identity(%{identity: "alice"})
    |> HTTPJSON.call(opts)
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp create(prefix, opts) do
    msg =
      struct(Message.new_user([Part.Data.new(%{"say" => "hello"})]),
        metadata: %{"skill" => "converse"}
      )

    {:ok, encoded} = JSON.encode(msg)

    conn =
      req(:post, prefix <> "/message:send", opts, %{
        "message" => encoded,
        "metadata" => %{"skill" => "converse"}
      })

    %{"task" => %{"id" => id}} = json(conn)
    id
  end

  defp set_cfg(prefix, id, opts, cfg_id),
    do:
      req(:post, prefix <> "/tasks/#{id}/pushNotificationConfigs", opts, %{
        "pushNotificationConfig" => %{"id" => cfg_id, "url" => @hook}
      })

  test "tenant-acme task push config is reachable under /acme/ only", %{opts: opts} do
    id = create("/acme", opts)

    assert set_cfg("/acme", id, opts, "cfg-a").status == 200
    assert req(:get, "/acme/tasks/#{id}/pushNotificationConfigs", opts).status == 200
    assert req(:get, "/acme/tasks/#{id}/pushNotificationConfigs/cfg-a", opts).status == 200

    assert set_cfg("", id, opts, "cfg-none").status == 404
    assert req(:get, "/tasks/#{id}/pushNotificationConfigs", opts).status == 404

    assert set_cfg("/other", id, opts, "cfg-other").status == 404
    assert req(:get, "/other/tasks/#{id}/pushNotificationConfigs", opts).status == 404
  end

  test "an untenanted task cannot be configured through a /{tenant}/ prefix", %{opts: opts} do
    id = create("", opts)

    assert set_cfg("", id, opts, "cfg-n").status == 200
    assert set_cfg("/acme", id, opts, "cfg-x").status == 404
    assert req(:get, "/acme/tasks/#{id}/pushNotificationConfigs", opts).status == 404
  end

  test "skills schema document leaks no Elixir module names", %{opts: opts} do
    conn = Plug.Test.conn(:get, "/.well-known/skills.schema.json") |> HTTPJSON.call(opts)
    assert conn.status == 200
    refute conn.resp_body =~ "Elixir."
    refute conn.resp_body =~ "AshA2A."

    skills = [
      %AshA2A.Skill{id: "s1", name: "s1", resource: nil}
    ]

    doc = skills |> SchemaEndpoints.skills_schema() |> Jason.encode!()
    refute doc =~ "Elixir."
  end

  test "json_type_name/1 maps through a fixed table with an object fallback" do
    assert SchemaEndpoints.json_type_name(Ash.Type.String) == "string"
    assert SchemaEndpoints.json_type_name(Ash.Type.Integer) == "integer"
    assert SchemaEndpoints.json_type_name({:array, Ash.Type.String}) == "array"
    assert SchemaEndpoints.json_type_name(SomeCustom.Type) == "object"
  end
end
