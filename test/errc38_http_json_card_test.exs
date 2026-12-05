defmodule AshA2A.Errc38HttpJsonCardTest.Agent do
  @moduledoc false
  use GenServer

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.fetch!(opts, :name))

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call(:get_agent_card, _from, state) do
    {:reply, %{name: "errc38", description: "card", version: "1", skills: []}, state}
  end

  def handle_call(_other, _from, state), do: {:reply, {:error, :not_found}, state}
end

defmodule AshA2A.Errc38HttpJsonCardTest do
  @moduledoc """
  A dead agent on the HTTP+JSON card paths answers a typed 503 UNAVAILABLE:
  the card route, and requests that need the card (`message:live` streaming
  gate, `artifactUpdates` gate) never read a dead agent as "no card" (a
  capability refusal). Real plug, real conns, a real killed agent process.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Errc38HttpJsonCardTest.Agent, as: CardAgent
  alias AshA2A.Transport.HTTPJSON

  setup do
    name = :"errc38_card_#{System.unique_integer([:positive])}"
    pid = start_supervised!({CardAgent, name: name}, restart: :temporary)
    opts = HTTPJSON.init(agent: name, base_url: "http://localhost/rest")
    %{opts: opts, pid: pid}
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
  end

  defp post(opts, path, body) do
    :post
    |> Plug.Test.conn(path, Jason.encode!(body))
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> AshA2A.Protocol.Plug.Auth.put_identity(%{identity: "alice"})
    |> HTTPJSON.call(opts)
  end

  defp assert_unavailable(conn) do
    assert conn.status == 503

    assert %{"error" => %{"code" => 503, "status" => "UNAVAILABLE", "details" => details}} =
             Jason.decode!(conn.resp_body)

    assert Enum.any?(details, &(&1["reason"] == "UNAVAILABLE"))
  end

  test "live agent: card GET is 200", %{opts: opts} do
    conn = HTTPJSON.call(Plug.Test.conn(:get, "/.well-known/agent-card.json"), opts)
    assert conn.status == 200
  end

  test "dead agent: card GET is 503 typed UNAVAILABLE", %{opts: opts, pid: pid} do
    kill(pid)
    conn = HTTPJSON.call(Plug.Test.conn(:get, "/.well-known/agent-card.json"), opts)
    assert_unavailable(conn)
  end

  test "dead agent: message:live is 503, not a streaming capability refusal",
       %{opts: opts, pid: pid} do
    kill(pid)
    assert_unavailable(post(opts, "/message:live", %{}))
  end

  test "dead agent: artifactUpdates is 503, not a user_artifacts refusal",
       %{opts: opts, pid: pid} do
    kill(pid)

    body = %{
      "message" => %{
        "messageId" => "m-1",
        "role" => "ROLE_USER",
        "parts" => [%{"text" => "hi"}]
      },
      "artifactUpdates" => [%{"artifactId" => "a1"}]
    }

    assert_unavailable(post(opts, "/message:send", body))
  end

  test "live agent without streaming: message:live is still a capability refusal (400)",
       %{opts: opts} do
    conn = post(opts, "/message:live", %{})
    assert conn.status == 400
  end
end
