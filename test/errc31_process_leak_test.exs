defmodule AshA2A.Errc31ProcessLeakTest.PlainAgent do
  @moduledoc "Real AshA2A.Agent returning a non-streaming reply."

  use AshA2A.Agent,
    resource_or_domain: AshA2A.Test.Fixture.Echo,
    name: "errc31_process_leak_agent"

  @impl AshA2A.Protocol.Agent
  def handle_message(_message, _context) do
    {:reply, [AshA2A.Protocol.Part.Text.new("ok")]}
  end
end

defmodule AshA2A.Errc31ProcessLeakTest do
  @moduledoc """
  ERRC-31 court: no process-count leak across repeated real Protocol round
  trips, and a CPU-bound process does not starve a concurrent real request
  (BEAM reduction preemption). Real agent GenServer, real Transport.Plug,
  real codec. Bounded polls only (AshA2A.TestSupport.Eventually).
  """

  # Serial: process_count is a VM-global observable.
  use ExUnit.Case, async: false

  alias AshA2A.TestSupport.Eventually
  alias AshA2A.Errc31ProcessLeakTest.PlainAgent

  defp start_agent! do
    name = :"errc31_leak_#{System.unique_integer([:positive])}"
    start_supervised!({PlainAgent, name: name})
    AshA2A.Transport.Plug.init(agent: name, base_url: "http://localhost:4000/a2a")
  end

  defp authenticate(conn) do
    opts =
      AshA2A.Protocol.Plug.Auth.init(
        schemes: %{"bearer_auth" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"}},
        verify: fn
          "bearer_auth", "errc31-token", _conn -> {:ok, %{id: "errc31-user"}}
          _scheme, _credential, _conn -> {:error, "invalid token"}
        end
      )

    conn
    |> Plug.Conn.put_req_header("authorization", "Bearer errc31-token")
    |> AshA2A.Protocol.Plug.Auth.call(opts)
  end

  defp send_message(plug_opts) do
    {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user("go"))

    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => "message/send",
        "params" => %{"message" => encoded}
      })

    resp =
      :post
      |> Plug.Test.conn("/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> authenticate()
      |> AshA2A.Transport.Plug.call(plug_opts)

    assert resp.status == 200
    assert %{"jsonrpc" => "2.0", "result" => result} = Jason.decode!(resp.resp_body)
    result
  end

  test "200 real round trips leave process_count within baseline+10" do
    plug_opts = start_agent!()

    # warm-up: lazy-started supervisors/pools settle before the baseline
    for _ <- 1..5, do: send_message(plug_opts)

    baseline = :erlang.system_info(:process_count)

    for _ <- 1..200 do
      assert is_map(send_message(plug_opts))
    end

    Eventually.eventually(
      fn -> :erlang.system_info(:process_count) <= baseline + 10 end,
      timeout: 5_000,
      message: "process_count did not return to baseline(#{baseline})+10"
    )

    assert :erlang.system_info(:process_count) <= baseline + 10
  end

  defp burn(0), do: :done
  defp burn(n), do: burn(n - 1)

  test "a CPU-bound process does not starve a concurrent real request" do
    plug_opts = start_agent!()
    parent = self()

    # ~200k reductions per pass, repeated so the hog stays runnable while
    # the request is served; preemption must interleave them.
    hog =
      spawn_link(fn ->
        loop = fn loop ->
          burn(200_000)

          receive do
            :stop -> send(parent, :hog_stopped)
          after
            0 -> loop.(loop)
          end
        end

        loop.(loop)
      end)

    task = Task.async(fn -> send_message(plug_opts) end)

    result = Task.await(task, 5_000)
    assert is_map(result)

    send(hog, :stop)
    assert_receive :hog_stopped, 5_000
  end
end
