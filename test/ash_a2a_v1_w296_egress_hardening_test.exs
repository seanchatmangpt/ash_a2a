defmodule AshA2A.W296EgressHardeningTest.Receiver do
  @moduledoc false
  # Real Bandit/Plug receiver. Modes: :big (2 MB body), :small (JSON body),
  # :hang (blocks until the test process ends), :echo_host (reports Host header).
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, %{mode: :big}), do: send_resp(conn, 200, String.duplicate("x", 2_000_000))
  def call(conn, %{mode: :small}), do: send_resp(conn, 200, ~s({"ok":true}))

  def call(conn, %{mode: :hang, test: test}) do
    send(test, :hanging)

    receive do
      :release -> send_resp(conn, 200, "")
    end
  end

  def call(conn, %{mode: :echo_host}) do
    [host] = get_req_header(conn, "host")
    send_resp(conn, 200, Jason.encode!(%{"host" => host}))
  end
end

defmodule AshA2A.W296EgressHardeningTest do
  @moduledoc """
  W296 (V2611-4230): egress hardening. Webhook response bodies are discarded
  and capped, attempts have a total deadline, token header injection is refused,
  oversized URLs are refused before admission, 6to4-relay / site-local ranges
  are blocked, and fetch paths cap bodies and pin the admitted IP. Real Bandit
  receivers, no mocks, no sleeps.
  """
  use ExUnit.Case, async: true

  alias AshA2A.A2ATransport.{PushConfigRPC, PushDelivery, TaskEvents, WebhookPolicy}
  alias AshA2A.Protocol.FetchPolicy
  alias AshA2A.Test.EphemeralHttp
  alias AshA2A.W296EgressHardeningTest.Receiver

  @push [allow_http: true, allow_cidrs: ["127.0.0.1/32"]]

  setup do
    transport = :"w296_transport_#{System.unique_integer([:positive])}"
    start_supervised!({AshA2A.A2ATransport, name: transport, push: @push})
    %{transport: transport}
  end

  defp url(mode, extra \\ %{}),
    do: EphemeralHttp.start!({Receiver, Map.merge(%{mode: mode}, extra)}).base_url <> "/hook"

  defp cfg(url, extra \\ %{}),
    do:
      Map.merge(%{id: "c1", task_id: "t-w296", url: url, token: nil, authentication: nil}, extra)

  defp last_outcome(transport) do
    transport |> TaskEvents.attempts("t-w296") |> List.last() |> Map.fetch!(:outcome)
  end

  test "webhook response body past 64 KB fails the attempt; small bodies are fine", ctx do
    opts = @push ++ [max_attempts: 1]

    assert {:error, {:transport_error, msg}} =
             PushDelivery.deliver(ctx.transport, cfg(url(:big)), %{"n" => 1}, 1, opts)

    assert msg =~ "exceeds"
    assert {:transport_error, _} = last_outcome(ctx.transport)

    assert :ok = PushDelivery.deliver(ctx.transport, cfg(url(:small)), %{"n" => 2}, 2, opts)
  end

  test "a hanging receiver is cut off by the total attempt deadline", ctx do
    opts = @push ++ [max_attempts: 1, attempt_deadline: 1_000]

    assert {:error, {:transport_error, msg}} =
             PushDelivery.deliver(ctx.transport, cfg(url(:hang, %{test: self()})), %{}, 1, opts)

    assert msg =~ "attempt_deadline_exceeded"
    assert_receive :hanging, 1_000
  end

  test "a token carrying CR/LF/NUL is refused at set time" do
    for bad <- ["a\r\nX-Evil: 1", "a\nb", "a\0b"] do
      raw = %{"url" => "http://127.0.0.1:9/hook", "token" => bad}
      assert {:error, err} = PushConfigRPC.preflight(raw, @push)
      assert inspect(err) =~ "control characters"
    end

    assert :ok =
             PushConfigRPC.preflight(
               %{"url" => "http://127.0.0.1:9/hook", "token" => "ok"},
               @push
             )
  end

  test "an oversized url is refused on bounds before admission runs" do
    parent = self()

    resolver = fn _host, _family ->
      send(parent, :resolver_called)
      {:error, :nxdomain}
    end

    long = "http://" <> String.duplicate("a", 100_000) <> ".example/hook"

    assert {:error, err} =
             PushConfigRPC.preflight(%{"url" => long}, @push ++ [resolver: resolver])

    assert inspect(err) =~ "exceeds"
    refute_received :resolver_called
  end

  test "6to4 relay anycast and site-local IPv6 are blocked" do
    assert WebhookPolicy.blocked_address?({192, 88, 99, 1})
    assert WebhookPolicy.blocked_address?({0xFEC0, 0, 0, 0, 0, 0, 0, 1})
    refute WebhookPolicy.blocked_address?({8, 8, 8, 8})
  end

  test "FetchPolicy.fetch caps the body with a typed refusal" do
    assert {:error, {:refused_fetch_too_large, 1000}} =
             FetchPolicy.fetch(:get, url(:big), nil, 1000)

    assert {:ok, %{status: 200, body: %{"ok" => true}}} =
             FetchPolicy.fetch(:get, url(:small), nil, 1000)

    assert FetchPolicy.__sa2a_refusal_codes__()[:refused_fetch_too_large] == :refused_bounds
  end

  test "FetchPolicy.fetch connects to the pinned IP and keeps the hostname as Host" do
    real = url(:echo_host)
    %URI{port: port} = URI.parse(real)
    named = URI.parse("http://pinned.invalid:#{port}/hook")

    assert {:ok, %{status: 200, body: %{"host" => host}}} =
             FetchPolicy.fetch(:get, URI.to_string(named), {named, {127, 0, 0, 1}}, 1000)

    assert host == "pinned.invalid:#{port}"
  end
end
