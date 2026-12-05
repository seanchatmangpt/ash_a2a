# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2ATenantPin13Test.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2ATenantPin13Test.Domain,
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

defmodule AshA2ATenantPin13Test.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2ATenantPin13Test.Converse)
  end
end

defmodule AshA2ATenantPin13Test.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2ATenantPin13Test.Converse,
    name: "tenant_pin13_agent",
    require_authenticated_caller: true,
    execution: [mode: :inline]
end

defmodule AshA2ATenantPin13Test do
  @moduledoc """
  A host-pinned tenant (put_metadata / init metadata) wins over the client
  controlled URL path tenant: a differing path tenant is refused with 404.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Protocol.{JSON, Message, Part}
  alias AshA2A.Transport.HTTPJSON

  setup do
    agent = :"tenant_pin13_#{System.unique_integer([:positive])}"
    start_supervised!({AshA2ATenantPin13Test.Agent, name: agent})
    %{opts: HTTPJSON.init(agent: agent, base_url: "http://x/a2a")}
  end

  defp req(method, path, opts, tenant, body \\ nil) do
    conn = Plug.Test.conn(method, path, body && Jason.encode!(body))

    conn =
      if body, do: Plug.Conn.put_req_header(conn, "content-type", "application/json"), else: conn

    conn = AshA2A.Protocol.Plug.Auth.put_identity(conn, %{identity: "alice"})

    conn =
      if tenant,
        do: AshA2A.Protocol.Plug.put_metadata(conn, %{"ash_a2a.tenant" => tenant}),
        else: conn

    HTTPJSON.call(conn, opts)
  end

  defp send_body do
    msg =
      struct(Message.new_user([Part.Data.new(%{"say" => "hello"})]),
        metadata: %{"skill" => "converse"}
      )

    {:ok, encoded} = JSON.encode(msg)
    %{"message" => encoded, "metadata" => %{"skill" => "converse"}}
  end

  test "pinned A + path /B is refused with 404", %{opts: opts} do
    conn = req(:post, "/B/message:send", opts, "A", send_body())
    assert conn.status == 404
  end

  test "pinned A + path /A succeeds", %{opts: opts} do
    conn = req(:post, "/A/message:send", opts, "A", send_body())
    assert conn.status == 200
    assert %{"task" => %{"id" => _}} = Jason.decode!(conn.resp_body)
  end

  test "no pin + path /B succeeds", %{opts: opts} do
    conn = req(:post, "/B/message:send", opts, nil, send_body())
    assert conn.status == 200
  end
end
