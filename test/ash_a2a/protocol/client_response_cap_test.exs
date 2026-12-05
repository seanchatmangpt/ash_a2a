# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Protocol.ClientResponseCapTest do
  @moduledoc """
  W364 court: REST-binding client calls refuse oversized response bodies with a
  typed error, against a real loopback Bandit server (`AshA2A.Test.EphemeralHttp`).
  """

  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Client
  alias AshA2A.Test.EphemeralHttp

  defmodule BigBody do
    @moduledoc "Answers every request with a 64 KiB JSON-looking body."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      body = ~s({"pad":") <> String.duplicate("a", 65_536) <> ~s("})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, body)
    end
  end

  defmodule NotFound do
    @moduledoc "Answers every request with a small 404 JSON body."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(404, ~s({"error":{"message":"no such task"}}))
    end
  end

  defmodule HugeError do
    @moduledoc "Answers every request with a 500 and a 1 MiB body."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(500, String.duplicate("e", 1_048_576))
    end
  end

  defmodule GzipBomb do
    @moduledoc "Answers with a gzip JSON body: ~1 MiB inflated, a few KiB on the wire."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      raw = ~s({"pad":") <> String.duplicate("a", 1_048_576) <> ~s("})

      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("content-encoding", "gzip")
      |> send_resp(200, :zlib.gzip(raw))
    end
  end

  defmodule TruncatedGzip do
    @moduledoc "Answers with a gzip body cut off mid-stream."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      pad = Base.encode64(:crypto.strong_rand_bytes(4096))
      raw = ~s({"pad":") <> pad <> ~s("})
      gz = :zlib.gzip(raw)
      cut = binary_part(gz, 0, div(byte_size(gz), 2))

      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("content-encoding", "gzip")
      |> send_resp(200, cut)
    end
  end

  defmodule Unauthorized do
    @moduledoc "Answers 401 with a Bearer challenge."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_header("www-authenticate", ~s(Bearer realm="a2a"))
      |> put_resp_content_type("application/json")
      |> send_resp(401, ~s({"error":"no token"}))
    end
  end

  defmodule Forbidden do
    @moduledoc "Answers 403 with a JSON body."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(403, ~s({"error":"nope"}))
    end
  end

  test "401 through a capped call still yields {:unauthorized, challenge}" do
    %{base_url: base_url} = EphemeralHttp.start!(Unauthorized)

    for transport <- [:http_json, :jsonrpc] do
      client = Client.new(base_url, transport: transport)

      assert {:error, {:unauthorized, [%{scheme: "Bearer", params: params}]}} =
               Client.get_task(client, "t-1", max_response_bytes: 4096)

      assert params["realm"] == "a2a"
    end
  end

  test "403 through a capped call still yields {:forbidden, body}" do
    %{base_url: base_url} = EphemeralHttp.start!(Forbidden)
    client = Client.new(base_url, transport: :http_json)

    assert {:error, {:forbidden, %{"error" => "nope"}}} =
             Client.get_task(client, "t-1", max_response_bytes: 4096)
  end

  test "truncated gzip body returns a typed error within a deadline" do
    %{base_url: base_url} = EphemeralHttp.start!(TruncatedGzip)
    client = Client.new(base_url, transport: :http_json)

    task = Task.async(fn -> Client.get_task(client, "t-1") end)

    result = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
    assert {:ok, {:error, reason}} = result
    assert reason == :truncated_gzip or match?({:invalid_content_encoding, "gzip"}, reason)
  end

  test "stream call with a huge non-200 error body is bounded by :max_response_bytes" do
    %{base_url: base_url} = EphemeralHttp.start!(HugeError)
    message = AshA2A.Protocol.Message.new_user("hi")

    for transport <- [:http_json, :jsonrpc] do
      client = Client.new(base_url, transport: transport)

      assert {:error, {:refused_fetch_too_large, 4096}} =
               Client.stream_message(client, message, max_response_bytes: 4096)
    end
  end

  test "gzip body inflating past the cap (compressed under it) is refused" do
    %{base_url: base_url} = EphemeralHttp.start!(GzipBomb)
    client = Client.new(base_url, transport: :http_json)

    assert byte_size(:zlib.gzip(String.duplicate("a", 1_048_576))) < 8192

    assert {:error, {:refused_fetch_too_large, 65_536}} =
             Client.get_task(client, "t-1", max_response_bytes: 65_536)
  end

  setup do
    %{base_url: base_url} = EphemeralHttp.start!(BigBody)
    {:ok, client: Client.new(base_url, transport: :http_json), base_url: base_url}
  end

  test "get_task refuses a body over :max_response_bytes", %{client: client} do
    assert {:error, {:refused_fetch_too_large, 1024}} =
             Client.get_task(client, "t-1", max_response_bytes: 1024)
  end

  test "list_tasks refuses a body over :max_response_bytes", %{client: client} do
    assert {:error, {:refused_fetch_too_large, 1024}} =
             Client.list_tasks(client, max_response_bytes: 1024)
  end

  test "cancel_task refuses a body over :max_response_bytes", %{client: client} do
    assert {:error, {:refused_fetch_too_large, 1024}} =
             Client.cancel_task(client, "t-1", max_response_bytes: 1024)
  end

  test "configured application cap applies when no per-call option is given", %{client: client} do
    Application.put_env(:ash_a2a, :client_max_response_bytes, 2048)
    on_exit(fn -> Application.delete_env(:ash_a2a, :client_max_response_bytes) end)

    assert {:error, {:refused_fetch_too_large, 2048}} = Client.get_task(client, "t-1")
  end

  test "get_extended_card (REST) refuses a body over :max_response_bytes", %{client: client} do
    assert {:error, {:refused_fetch_too_large, 1024}} =
             Client.get_extended_card(client, max_response_bytes: 1024)
  end

  test "get_task over JSON-RPC refuses a body over :max_response_bytes", %{base_url: base_url} do
    rpc = Client.new(base_url, transport: :jsonrpc)

    assert {:error, {:refused_fetch_too_large, 1024}} =
             Client.get_task(rpc, "t-1", max_response_bytes: 1024)
  end

  test "send_message over JSON-RPC refuses a body over :max_response_bytes", %{base_url: base_url} do
    rpc = Client.new(base_url, transport: :jsonrpc)
    message = AshA2A.Protocol.Message.new_user("hi")

    assert {:error, {:refused_fetch_too_large, 1024}} =
             Client.send_message(rpc, message, max_response_bytes: 1024)
  end

  test "a small body under the default cap yields the decoded result, not a size refusal" do
    %{base_url: base_url} = EphemeralHttp.start!(NotFound)
    client = Client.new(base_url, transport: :http_json)

    assert {:error, :task_not_found} = Client.get_task(client, "t-1")
  end
end
