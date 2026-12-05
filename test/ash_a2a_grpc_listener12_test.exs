defmodule AshA2A.GrpcListener12Test do
  # Shares the global endpoint env key with other gRPC tests.
  use ExUnit.Case, async: false

  alias AshA2A.Transport.GRPC.Supervisor, as: Sup

  @key AshA2A.Transport.GRPC.Server.Endpoint

  setup do
    saved = Application.get_env(:ash_a2a, @key)
    saved_reg = Application.get_env(:ash_a2a, :grpc_listener_registry)
    Application.delete_env(:ash_a2a, :grpc_listener_registry)
    Application.put_env(:ash_a2a, @key, allow_anonymous: :prior)

    on_exit(fn ->
      if saved == nil,
        do: Application.delete_env(:ash_a2a, @key),
        else: Application.put_env(:ash_a2a, @key, saved)

      if saved_reg == nil,
        do: Application.delete_env(:ash_a2a, :grpc_listener_registry),
        else: Application.put_env(:ash_a2a, :grpc_listener_registry, saved_reg)
    end)
  end

  defp env, do: Application.get_env(:ash_a2a, @key, [])

  test "two listeners keep independent settings; global value is fail-closed" do
    a = make_ref()
    b = make_ref()
    Sup.register_listener(a, A.Endpoint, allow_anonymous: true)
    Sup.bind_listener(a, 1111)
    assert env()[:allow_anonymous] == true

    Sup.register_listener(b, B.Endpoint, allow_anonymous: false)
    Sup.bind_listener(b, 2222)

    # B does not make A anonymous-capable globally; A's own entry is intact.
    assert env()[:allow_anonymous] == false
    assert env()[:listeners][{A.Endpoint, 1111}].allow_anonymous == true
    assert env()[:listeners][{B.Endpoint, 2222}].allow_anonymous == false

    # Stopping B leaves A's setting, not the prior env.
    Sup.unregister_listener(b)
    assert env()[:allow_anonymous] == true
    assert Sup.live_listeners() == 1

    # The last listener restores the env that existed before any registered.
    Sup.unregister_listener(a)
    assert env()[:allow_anonymous] == :prior
    assert env()[:listeners] == nil
    assert Sup.live_listeners() == 0
  end

  test "a listener without the flag does not delete another's value until it is alone" do
    a = make_ref()
    b = make_ref()
    Sup.register_listener(a, A.Endpoint, allow_anonymous: true)
    Sup.register_listener(b, B.Endpoint, [])
    assert env()[:allow_anonymous] == false
    Sup.unregister_listener(b)
    assert env()[:allow_anonymous] == true
    Sup.unregister_listener(a)
  end

  test "terminate stops the listener before restoring env, and frees the port" do
    {:ok, pid} =
      Sup.start_link(port: 0, ip: {127, 0, 0, 1}, allow_anonymous: true, name: nil)

    port = Sup.port(pid)
    assert env()[:allow_anonymous] == true
    assert {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, port, [])
    :gen_tcp.close(s)

    :ok = GenServer.stop(pid)
    assert env()[:allow_anonymous] == :prior
    assert {:error, _} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 500)
  end

  test "start options carry the 4 MiB default and honor config" do
    assert Sup.listener_start_opts([])[:max_body_size] == 4 * 1024 * 1024
    assert Sup.listener_start_opts(max_message_bytes: 1024)[:max_body_size] == 1024

    Application.put_env(:ash_a2a, :grpc_max_message_bytes, 8192)

    try do
      assert Sup.listener_start_opts([])[:max_body_size] == 8192
    after
      Application.delete_env(:ash_a2a, :grpc_max_message_bytes)
    end
  end

  defmodule EndpointOpen do
    @moduledoc false
    use GRPC.Endpoint
    run AshA2A.Transport.GRPC.Server
  end

  test "anonymous call is accepted on the allow_anonymous listener and refused on the other" do
    {:ok, open} =
      Sup.start_link(
        endpoint: EndpointOpen,
        port: 0,
        ip: {127, 0, 0, 1},
        allow_anonymous: true,
        name: nil
      )

    {:ok, closed} =
      Sup.start_link(port: 0, ip: {127, 0, 0, 1}, allow_anonymous: false, name: nil)

    open_port = Sup.port(open)
    closed_port = Sup.port(closed)
    assert open_port != closed_port

    # Global derived value is fail-closed; only the per-listener entry admits.
    assert env()[:allow_anonymous] == false

    call = fn port ->
      {:ok, channel} =
        GRPC.Stub.connect("127.0.0.1:#{port}", adapter: GRPC.Client.Adapters.Mint)

      Lf.A2a.V1.A2AService.Stub.get_task(channel, %Lf.A2a.V1.GetTaskRequest{id: "nope"})
    end

    assert {:error, %GRPC.RPCError{status: 16}} = call.(closed_port)

    case call.(open_port) do
      {:error, %GRPC.RPCError{status: status}} -> assert status != 16
      {:ok, _} -> :ok
    end

    GenServer.stop(open)
    GenServer.stop(closed)
  end
end
