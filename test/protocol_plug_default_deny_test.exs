defmodule AshA2AProtocolPlugDefaultDenyTest.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2AProtocolPlugDefaultDenyTest.Domain,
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

      run(fn input, _context ->
        {:ok, %{say: input.arguments.say}}
      end)
    end
  end

  a2a do
    skill(:converse, :converse, consequence: :observe)
  end
end

defmodule AshA2AProtocolPlugDefaultDenyTest.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2AProtocolPlugDefaultDenyTest.Converse)
  end
end

defmodule AshA2AProtocolPlugDefaultDenyTest.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2AProtocolPlugDefaultDenyTest.Converse,
    name: "plug_default_deny_agent",
    execution: [mode: :inline]
end

defmodule AshA2AProtocolPlugDefaultDenyTest do
  @moduledoc """
  V2611-760 phase 1: `AshA2A.Protocol.Plug` task authorization. A real owner
  function isolates alice's task from bob; the app-env default
  `:default_authorize_task` set to `:deny` refuses an unconfigured plug.
  Real agent, real JSON-RPC over `Plug.Test`, no mocks. `async: false`
  because one test mutates application env.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Plug, as: ProtocolPlug

  setup do
    agent = :"plug_default_deny_#{System.unique_integer([:positive])}"
    start_supervised!({AshA2AProtocolPlugDefaultDenyTest.Agent, name: agent})
    %{agent: agent}
  end

  # Owner rule: a task created under principal "alice" is visible only to alice.
  # Ownership is recorded in the task's own history-free state via the owners
  # table passed by closure (an Elixir Agent holding the owned task ids).
  defp owner_authorizer(owners) do
    fn _op, task, ctx ->
      owner = Elixir.Agent.get(owners, &Map.get(&1, task.id))

      if owner == nil or owner == get_in(ctx, [:metadata, "user"]), do: :ok, else: :deny
    end
  end

  defp rpc(plug, user, method, params) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => method,
        "params" => params
      })

    Plug.Test.conn(:post, "/", body)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> ProtocolPlug.put_metadata(%{"user" => user})
    |> ProtocolPlug.call(plug)
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  defp skill_message do
    alias AshA2A.Protocol.{JSON, Message, Part}
    parts = [Part.Data.new(%{"say" => "hello"})]
    msg = struct(Message.new_user(parts), metadata: %{"skill" => "converse"})
    {:ok, encoded} = JSON.encode(msg)
    %{"message" => encoded}
  end

  defp create_task(plug, user) do
    assert %{"result" => res} = rpc(plug, user, "message/send", skill_message())
    get_in(res, ["task", "id"]) || res["id"]
  end

  test "owner function: bob cannot get/cancel/list alice's task; alice can", %{agent: agent} do
    owners = start_supervised!({Elixir.Agent, fn -> %{} end})

    plug =
      ProtocolPlug.init(
        agent: agent,
        base_url: "http://x/a2a",
        allow_anonymous: true,
        authorize_task: owner_authorizer(owners)
      )

    task_id = create_task(plug, "alice")
    Elixir.Agent.update(owners, &Map.put(&1, task_id, "alice"))

    assert %{"result" => result} = rpc(plug, "alice", "tasks/get", %{"id" => task_id})
    assert (result["task"] || result)["id"] == task_id

    assert %{"error" => %{"code" => -32_001}} = rpc(plug, "bob", "tasks/get", %{"id" => task_id})

    assert %{"error" => %{"code" => -32_001}} =
             rpc(plug, "bob", "tasks/cancel", %{"id" => task_id})

    assert %{"result" => %{"tasks" => []}} = rpc(plug, "bob", "tasks/list", %{})

    assert %{"result" => %{"tasks" => [%{"id" => ^task_id}]}} =
             rpc(plug, "alice", "tasks/list", %{})
  end

  defp with_default_env(value) do
    prior = Application.fetch_env(:ash_a2a, :default_authorize_task)

    case value do
      :unset -> Application.delete_env(:ash_a2a, :default_authorize_task)
      v -> Application.put_env(:ash_a2a, :default_authorize_task, v)
    end

    on_exit(fn ->
      case prior do
        {:ok, v} -> Application.put_env(:ash_a2a, :default_authorize_task, v)
        :error -> Application.delete_env(:ash_a2a, :default_authorize_task)
      end
    end)
  end

  test "unset default with no authorize_task denies; explicit :allow_all opts in", %{
    agent: agent
  } do
    with_default_env(:unset)

    open =
      ProtocolPlug.init(
        agent: agent,
        base_url: "http://x/a2a",
        authorize_task: :allow_all,
        allow_anonymous: true
      )

    assert open.authorize_task == :allow_all
    task_id = create_task(open, "alice")

    denied = ProtocolPlug.init(agent: agent, base_url: "http://x/a2a", allow_anonymous: true)
    assert denied.authorize_task == :deny

    assert %{"error" => %{"code" => -32_001}} =
             rpc(denied, "alice", "tasks/get", %{"id" => task_id})

    assert %{"result" => _} = rpc(open, "alice", "tasks/get", %{"id" => task_id})
  end

  test "app env :default_authorize_task :allow_all is still honored", %{agent: agent} do
    with_default_env(:allow_all)
    plug = ProtocolPlug.init(agent: agent, base_url: "http://x/a2a")
    assert plug.authorize_task == :allow_all
  end

  test "anonymous JSON-RPC POST is refused 401 by default (allow_anonymous: false)", %{
    agent: agent
  } do
    plug =
      ProtocolPlug.init(
        agent: agent,
        base_url: "http://x/a2a",
        authorize_task: :allow_all,
        allow_anonymous: false
      )

    conn =
      Plug.Test.conn(
        :post,
        "/",
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tasks/list", "params" => %{}})
      )
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> ProtocolPlug.call(plug)

    assert conn.halted
    assert conn.status == 401
    assert [_ | _] = Plug.Conn.get_resp_header(conn, "www-authenticate")
  end

  describe "raw body read" do
    defp raw_post(plug, body) do
      Plug.Test.conn(:post, "/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> ProtocolPlug.call(plug)
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()
    end

    test "body over :max_body_bytes is refused with a parse error", %{agent: agent} do
      plug =
        ProtocolPlug.init(
          agent: agent,
          base_url: "http://x/a2a",
          authorize_task: :allow_all,
          allow_anonymous: true,
          max_body_bytes: 64
        )

      big =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tasks/list",
          "params" => %{"pad" => String.duplicate("x", 512)}
        })

      assert %{"error" => %{"code" => -32_700}} = raw_post(plug, big)
    end

    test "deeply nested body is refused by JSONGuard, not decoded", %{agent: agent} do
      plug =
        ProtocolPlug.init(
          agent: agent,
          base_url: "http://x/a2a",
          authorize_task: :allow_all,
          allow_anonymous: true
        )

      nested = String.duplicate("[", 10_000) <> String.duplicate("]", 10_000)
      assert %{"error" => %{"code" => -32_700}} = raw_post(plug, nested)
    end
  end
end
