defmodule AshA2AL07ProtocolPlugAuthTest.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2AL07ProtocolPlugAuthTest.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshA2A]

  attributes do
    uuid_primary_key(:id)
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

defmodule AshA2AL07ProtocolPlugAuthTest.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2AL07ProtocolPlugAuthTest.Converse)
  end
end

defmodule AshA2AL07ProtocolPlugAuthTest.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2AL07ProtocolPlugAuthTest.Converse,
    name: "l07_plug_auth_agent",
    execution: [mode: :inline]
end

defmodule AshA2AL07ProtocolPlugAuthTest do
  @moduledoc """
  L07 (M4-01/05/06): `AshA2A.Protocol.Plug` JSON-RPC route fails closed without
  an identity or explicit `allow_anonymous: true`, refuses non-JSON content
  types with 415, and halts every response it sends. Real agent, real plug,
  `Plug.Test` conns. `async: false`: the default-path test reads app env.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Plug, as: ProtocolPlug

  setup do
    prior = Application.get_env(:ash_a2a, :allow_anonymous)
    Application.put_env(:ash_a2a, :allow_anonymous, false)

    on_exit(fn ->
      case prior do
        nil -> Application.delete_env(:ash_a2a, :allow_anonymous)
        v -> Application.put_env(:ash_a2a, :allow_anonymous, v)
      end
    end)

    agent = :"l07_plug_auth_#{System.unique_integer([:positive])}"
    start_supervised!({AshA2AL07ProtocolPlugAuthTest.Agent, name: agent})
    %{agent: agent}
  end

  defp post(plug, content_type) do
    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tasks/list", "params" => %{}})

    conn = Plug.Test.conn(:post, "/", body)

    conn =
      if content_type,
        do: Plug.Conn.put_req_header(conn, "content-type", content_type),
        else: conn

    ProtocolPlug.call(conn, plug)
  end

  test "default is fail-closed: anonymous POST gets 401 and the conn is halted", %{agent: agent} do
    plug = ProtocolPlug.init(agent: agent, base_url: "http://x/a2a")
    conn = post(plug, "application/json")

    assert conn.status == 401
    assert conn.halted
    assert Plug.Conn.get_resp_header(conn, "www-authenticate") == [~s(Bearer realm="a2a")]
  end

  test "explicit allow_anonymous: false is refused too", %{agent: agent} do
    plug = ProtocolPlug.init(agent: agent, base_url: "http://x/a2a", allow_anonymous: false)
    assert post(plug, "application/json").status == 401
  end

  test "allow_anonymous: true admits the caller and the reply is halted", %{agent: agent} do
    plug =
      ProtocolPlug.init(
        agent: agent,
        base_url: "http://x/a2a",
        allow_anonymous: true,
        authorize_task: :allow_all
      )

    conn = post(plug, "application/json")

    assert conn.status == 200
    assert conn.halted
    assert %{"result" => _} = Jason.decode!(conn.resp_body)
  end

  test "a bound identity admits the caller without allow_anonymous", %{agent: agent} do
    plug =
      ProtocolPlug.init(agent: agent, base_url: "http://x/a2a", authorize_task: :allow_all)

    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tasks/list", "params" => %{}})

    conn =
      Plug.Test.conn(:post, "/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_private(:a2a, %{auth: %{identity: %{sub: "u1"}}})
      |> ProtocolPlug.call(plug)

    assert conn.status == 200
  end

  test "non-JSON content type is refused with 415 and halted", %{agent: agent} do
    plug = ProtocolPlug.init(agent: agent, base_url: "http://x/a2a", allow_anonymous: true)
    conn = post(plug, "text/plain")

    assert conn.status == 415
    assert conn.halted
  end

  test "application/json with charset parameter is accepted", %{agent: agent} do
    plug =
      ProtocolPlug.init(
        agent: agent,
        base_url: "http://x/a2a",
        allow_anonymous: true,
        authorize_task: :allow_all
      )

    assert post(plug, "application/json; charset=utf-8").status == 200
  end

  for ct <- [
        "application/a2a+json",
        "application/json-rpc",
        "Application/JSONRequest; charset=utf-8"
      ] do
    test "content type #{ct} is admitted", %{agent: agent} do
      plug =
        ProtocolPlug.init(
          agent: agent,
          base_url: "http://x/a2a",
          allow_anonymous: true,
          authorize_task: :allow_all
        )

      assert post(plug, unquote(ct)).status == 200
    end
  end

  test "404 and 405 fallbacks are halted", %{agent: agent} do
    plug = ProtocolPlug.init(agent: agent, base_url: "http://x/a2a")

    not_found = ProtocolPlug.call(Plug.Test.conn(:get, "/nope"), plug)
    assert not_found.status == 404
    assert not_found.halted

    card_path = "/" <> Enum.join([".well-known", "agent-card.json"], "/")
    not_allowed = ProtocolPlug.call(Plug.Test.conn(:post, card_path), plug)
    assert not_allowed.status == 405
    assert not_allowed.halted
  end
end
