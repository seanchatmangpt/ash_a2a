# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc22DlpBypassTest do
  @moduledoc """
  ERRC-22 DLP bypass courts over `AshA2A.Security.DLPFilter.Plug`, driven with
  real `Plug.Test` conns and real inner plugs (no mocks):

    * batch (top-level array) bodies are redacted per element;
    * non-JSON POST bodies are refused 400 and never reach the inner plug;
    * PUT / PATCH bodies are redacted like POST;
    * outbound iodata `resp_body` is redacted;
    * the 64_000_000-byte body boundary: accepted at the limit, 413 one over.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Security.DLPFilter

  @dlp_key String.duplicate("k", 32)
  @ssn "123-45-6789"
  @limit 64_000_000

  defmodule ReachedInner do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)

      conn
      |> assign(:seen_body, body)
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "INNER_REACHED")
    end
  end

  defmodule LoopingInner do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {size, conn} = drain(conn, 0)

      conn
      |> assign(:seen_size, size)
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "INNER_REACHED")
    end

    defp drain(conn, acc) do
      case read_body(conn, length: 1_000_000) do
        {:ok, chunk, conn} -> {acc + byte_size(chunk), conn}
        {:more, chunk, conn} -> drain(conn, acc + byte_size(chunk))
      end
    end
  end

  defmodule ForbiddenInner do
    @moduledoc false
    @behaviour Plug

    def init(opts), do: opts
    def call(_conn, _opts), do: raise("inner plug must not be reached on a fail-closed refusal")
  end

  defmodule IodataResponder do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      payload = ["{\"result\":{\"note\":\"ssn ", "123-45-", ["6789"], "\"}}"]

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, payload)
    end
  end

  defp opts(inner), do: DLPFilter.Plug.init(inner: inner, dlp: [key: @dlp_key])

  defp rpc(text) do
    %{"jsonrpc" => "2.0", "id" => 1, "method" => "message/send", "params" => %{"t" => text}}
  end

  describe "batch bodies" do
    test "every element of a batch array is redacted" do
      batch = [rpc("ssn #{@ssn}"), rpc("card 4111 1111 1111 1111"), rpc("again #{@ssn}")]

      conn =
        :post
        |> Plug.Test.conn("/", Jason.encode!(batch))
        |> DLPFilter.Plug.call(opts(ReachedInner))

      assert conn.status == 200
      seen = conn.assigns.seen_body
      refute seen =~ @ssn
      refute seen =~ "4111 1111 1111 1111"
      assert seen =~ "dlt1_"

      decoded = Jason.decode!(seen)
      assert length(decoded) == 3
      assert Enum.all?(decoded, &(&1["method"] == "message/send"))
      assert Enum.all?(decoded, &(&1["params"]["t"] =~ "dlt1_"))
    end

    test "batch elements with array params are redacted too" do
      batch = [%{"jsonrpc" => "2.0", "method" => "m", "params" => ["ssn #{@ssn}"]}]

      conn =
        :post
        |> Plug.Test.conn("/", Jason.encode!(batch))
        |> DLPFilter.Plug.call(opts(ReachedInner))

      refute conn.assigns.seen_body =~ @ssn
      assert conn.assigns.seen_body =~ "dlt1_"
    end
  end

  describe "non-JSON bodies" do
    test "non-JSON POST body is refused 400, halted, inner plug never reached" do
      conn =
        :post
        |> Plug.Test.conn("/", "plain text containing ssn #{@ssn}")
        |> DLPFilter.Plug.call(opts(ForbiddenInner))

      assert conn.halted
      assert conn.status == 400
      resp = IO.iodata_to_binary(conn.resp_body)
      assert %{"error" => "dlp_body_not_json"} = Jason.decode!(resp)
      refute resp =~ @ssn
    end
  end

  describe "PUT and PATCH" do
    for method <- [:put, :patch] do
      test "#{method} bodies are redacted before the inner plug reads them" do
        conn =
          unquote(method)
          |> Plug.Test.conn("/", Jason.encode!(rpc("ssn #{@ssn}")))
          |> DLPFilter.Plug.call(opts(ReachedInner))

        assert conn.status == 200
        refute conn.assigns.seen_body =~ @ssn
        assert conn.assigns.seen_body =~ "dlt1_"
      end

      test "#{method} non-JSON body is refused 400 without reaching the inner plug" do
        conn =
          unquote(method)
          |> Plug.Test.conn("/", "not json #{@ssn}")
          |> DLPFilter.Plug.call(opts(ForbiddenInner))

        assert conn.halted
        assert conn.status == 400
      end
    end
  end

  describe "outbound iodata" do
    test "iodata resp_body is redacted before it leaves" do
      conn =
        :post
        |> Plug.Test.conn("/", Jason.encode!(rpc("hello")))
        |> DLPFilter.Plug.call(opts(IodataResponder))

      assert conn.status == 200
      resp = IO.iodata_to_binary(conn.resp_body)
      refute resp =~ @ssn
      assert resp =~ "dlt1_"
      assert %{"result" => %{"note" => _}} = Jason.decode!(resp)
    end
  end

  describe "64_000_000 byte boundary" do
    test "body of exactly 64_000_000 bytes is accepted" do
      body = padded_json(@limit)
      assert byte_size(body) == @limit

      conn =
        :post
        |> Plug.Test.conn("/", body)
        |> DLPFilter.Plug.call(opts(LoopingInner))

      refute conn.halted
      assert conn.status == 200
      # Redaction leaves this filler untouched, so the re-delivered body is
      # exactly the size of the JSON re-encoding of the input.
      expected = body |> Jason.decode!() |> Jason.encode!() |> byte_size()
      assert conn.assigns.seen_size == expected
      assert conn.assigns.seen_size > @limit - 100
    end

    test "body of 64_000_001 bytes is refused 413 without reaching the inner plug" do
      body = padded_json(@limit + 1)
      assert byte_size(body) == @limit + 1

      conn =
        :post
        |> Plug.Test.conn("/", body)
        |> DLPFilter.Plug.call(opts(ForbiddenInner))

      assert conn.halted
      assert conn.status == 413
      resp = IO.iodata_to_binary(conn.resp_body)
      assert %{"error" => "dlp_body_too_large"} = Jason.decode!(resp)
    end
  end

  # Valid JSON-RPC object padded with whitespace-free filler to exactly `size` bytes.
  defp padded_json(size) do
    prefix = "{\"jsonrpc\":\"2.0\",\"method\":\"m\",\"params\":{\"t\":\""
    suffix = "\"}}"
    fill = size - byte_size(prefix) - byte_size(suffix)
    prefix <> :binary.copy("a", fill) <> suffix
  end
end
