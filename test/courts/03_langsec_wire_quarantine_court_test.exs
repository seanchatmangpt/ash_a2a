defmodule AshA2A.Courts.LangsecWireQuarantineCourtTest do
  @moduledoc """
  Court C03: language-security quarantine at the wire boundary.

  Hostile bytes are driven through the real `AshA2A.Protocol.Plug` with
  `Plug.Test` against a real inline agent. Each refusal must carry the typed
  JSON-RPC error code and leave the agent's task store empty (asserted through
  a real `tasks/list` call afterwards). A static scan asserts no unsafe atom
  minting or unsafe term deserialization on wire modules under
  `lib/ash_a2a/protocol`.

  Harvested vectors (table-driven) extend the court to the gRPC length-prefixed
  framing codec, the gRPC dispatch status table, the HTTP+JSON binding's error
  envelope, the credential validators (API key, HS256/RS256 JWT) and the agent
  registry's disclosure and criteria matching.

  Red witnesses: the same request that succeeds creates a task, and its
  one-field mutation creates none; a frame within the bound decodes while the
  same frame declaring more is refused; a valid JWT is admitted while a
  payload-tampered one is refused; the scanner is shown to flag a synthetic
  violating source.

  The FM Hard Amplitude Limiter describe appends the PRD capability 1 court
  (`ARDPRD_FM_REVOPS_ENGINE.md`): seven AM-band noise filters evaluated in
  order over one payload by `AshA2A.FM.Limiter.evaluate/2`, every clip
  refusing at W=0 with zero pages sent, zero queue writes, the clipping
  filter name, and the content-addressed payload digest.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Courts.Fixtures.C03.Agent, as: CourtAgent
  alias AshA2A.Protocol.JSONRPC.Error
  alias AshA2A.Protocol.Plug.Auth
  alias AshA2A.Protocol.Plug, as: ProtocolPlug
  alias AshA2A.Protocol.Plug.SecurityValidators
  alias AshA2A.Protocol.Registry
  alias AshA2A.Transport.Grpc.Dispatch
  alias AshA2A.Transport.Grpc.Framing
  alias AshA2A.Transport.HTTPJSON

  setup do
    agent = start_supervised!({CourtAgent, name: nil})

    plug =
      ProtocolPlug.init(
        agent: agent,
        base_url: "http://x/a2a",
        authorize_task: :allow_all,
        allow_anonymous: true,
        max_body_bytes: 4_096
      )

    rest = HTTPJSON.init(agent: agent, base_url: "http://x/rest", max_body_bytes: 1_024)

    %{plug: plug, rest: rest}
  end

  defp post(plug, body) do
    conn =
      Plug.Test.conn(:post, "/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> ProtocolPlug.call(plug)

    {:ok, decoded} = Jason.decode(conn.resp_body)
    decoded
  end

  defp envelope(overrides) do
    Map.merge(%{"jsonrpc" => "2.0", "id" => 1, "method" => "tasks/list", "params" => %{}}, overrides)
  end

  defp send_params do
    alias AshA2A.Protocol.{JSON, Message, Part}
    parts = [Part.Data.new(%{"say" => "hello"})]
    msg = struct(Message.new_user(parts), metadata: %{"skill" => "converse"})
    {:ok, encoded} = JSON.encode(msg)
    %{"message" => encoded}
  end

  defp send_request(overrides) do
    envelope(Map.merge(%{"method" => "message/send", "params" => send_params()}, overrides))
  end

  defp task_ids(plug) do
    assert %{"result" => %{"tasks" => tasks}} =
             post(plug, Jason.encode!(envelope(%{"id" => "census"})))

    Enum.map(tasks, & &1["id"])
  end

  defp assert_refused(plug, body, code) do
    assert %{"jsonrpc" => "2.0", "error" => %{"code" => ^code, "message" => message}} =
             post(plug, body)

    assert is_binary(message)
    assert task_ids(plug) == []
  end

  test "valid JSON-RPC 2.0 request succeeds and creates exactly one task (red witness)",
       %{plug: plug} do
    assert task_ids(plug) == []

    assert %{"jsonrpc" => "2.0", "id" => 7, "result" => result} =
             post(plug, Jason.encode!(send_request(%{"id" => 7})))

    created = get_in(result, ["task", "id"]) || result["id"]
    assert is_binary(created)
    assert task_ids(plug) == [created]
  end

  test "red witness: the valid request minus jsonrpc is refused and creates no task",
       %{plug: plug} do
    body = send_request(%{}) |> Map.delete("jsonrpc") |> Jason.encode!()
    assert_refused(plug, body, -32_600)
  end

  test "oversize body is refused with parse error and no task", %{plug: plug} do
    padded = send_request(%{"params" => Map.put(send_params(), "pad", String.duplicate("x", 8_192))})
    assert_refused(plug, Jason.encode!(padded), -32_700)
  end

  test "malformed JSON is refused with parse error and no task", %{plug: plug} do
    for body <- ["{", "{\"jsonrpc\":\"2.0\",", "not json", "{\"a\":}", "\"\\ud800\"x"] do
      assert_refused(plug, body, -32_700)
    end
  end

  test "nesting deeper than 64 is refused with parse error and no task", %{plug: plug} do
    depth = 100
    nested = String.duplicate("[", depth) <> String.duplicate("]", depth)
    assert_refused(plug, nested, -32_700)

    nested_params =
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"message/send\",\"params\":" <>
        String.duplicate("{\"a\":", depth) <> "1" <> String.duplicate("}", depth) <> "}"

    assert_refused(plug, nested_params, -32_700)
  end

  test "unknown method is refused with -32601 and no task", %{plug: plug} do
    for method <- ["no/such/method", "message/sendx", "tasks/gett"] do
      assert_refused(plug, Jason.encode!(envelope(%{"method" => method})), -32_601)
    end
  end

  test "missing jsonrpc field or wrong version is refused with -32600 and no task",
       %{plug: plug} do
    assert_refused(plug, Jason.encode!(envelope(%{}) |> Map.delete("jsonrpc")), -32_600)
    assert_refused(plug, Jason.encode!(envelope(%{"jsonrpc" => "1.0"})), -32_600)
    assert_refused(plug, Jason.encode!(envelope(%{"jsonrpc" => 2})), -32_600)
  end

  test "wrong id type is refused with -32600 and no task", %{plug: plug} do
    for id <- [[1], %{"a" => 1}, true, 1.5] do
      assert_refused(plug, Jason.encode!(send_request(%{"id" => id})), -32_600)
    end
  end

  test "non-string method is refused and creates no task", %{plug: plug} do
    assert_refused(plug, Jason.encode!(envelope(%{"method" => 5})), -32_600)
  end

  # -- gRPC length-prefixed framing: hostile bytes ---------------------------------

  defp frame_vectors do
    [
      {"compressed flag without a negotiated encoding", <<1, 3::32, "abc">>, [],
       {:error, :compression_unsupported}},
      {"unknown compressed flag", <<2, 3::32, "abc">>, [], {:error, :bad_compressed_flag}},
      {"hostile 4 GiB length prefix", <<0, 4_294_967_295::32>>, [],
       {:error, {:frame_too_large, 4_294_967_295}}},
      {"declared length above the configured bound", <<0, 9::32, "123456789">>,
       [max_frame_bytes: 8], {:error, {:frame_too_large, 9}}},
      {"decompressor that raises", <<1, 3::32, "abc">>,
       [decompress: fn _ -> raise "boom" end], {:error, :decompress_failed}},
      {"decompressor answering a non-binary", <<1, 3::32, "abc">>,
       [decompress: fn _ -> :weird end], {:error, :decompress_failed}},
      {"decompressor typed error passes through", <<1, 3::32, "abc">>,
       [decompress: fn _ -> {:error, :custom} end], {:error, :custom}},
      {"inflated payload above the bound", <<1, 3::32, "abc">>,
       [decompress: fn _ -> "123456789" end, max_frame_bytes: 8],
       {:error, {:frame_too_large, 9}}},
      {"partial payload is returned as rest, not an error", <<0, 10::32, "abc">>, [],
       {:ok, [], <<0, 10::32, "abc">>}},
      {"truncated header is returned as rest, not an error", <<0, 0, 0>>, [],
       {:ok, [], <<0, 0, 0>>}},
      {"empty buffer", <<>>, [], {:ok, [], <<>>}},
      {"two frames and a trailing partial header", <<0, 2::32, "hi", 0, 2::32, "yo", 0, 0>>, [],
       {:ok, ["hi", "yo"], <<0, 0>>}}
    ]
  end

  test "framing decoder: every hostile vector yields its typed result" do
    for {name, bytes, opts, expected} <- frame_vectors() do
      assert Framing.decode_frames(bytes, opts) == expected, name
    end
  end

  test "red witness: a frame within the bound decodes, the same frame declaring more is refused" do
    frame = Framing.encode_frame("hello")
    assert Framing.decode_frames(frame, max_frame_bytes: 5) == {:ok, ["hello"], ""}
    assert Framing.decode_frames(frame, max_frame_bytes: 4) == {:error, {:frame_too_large, 5}}
  end

  test "framing: gzip bomb is cut off at the bound and a legal gzip frame inflates" do
    bomb = :zlib.gzip(String.duplicate("a", 100_000))
    frame = Framing.encode_frame(bomb, compressed: true)

    assert {:error, {:frame_too_large, n}} =
             Framing.decode_frames(frame, decompress: Framing.gzip_decompressor(1_000))

    assert n > 1_000

    ok = Framing.encode_frame(:zlib.gzip("legal"), compressed: true)
    assert Framing.decode_frames(ok, decompress: Framing.gzip_decompressor()) == {:ok, ["legal"], ""}

    garbage = Framing.encode_frame("not gzip at all", compressed: true)

    assert Framing.decode_frames(garbage, decompress: Framing.gzip_decompressor()) ==
             {:error, :decompress_failed}
  end

  @trailer_vectors [
    {"non-integer grpc-status", "grpc-status: abc\r\n", {:error, {:bad_grpc_status, "abc"}}},
    {"line without a colon", "garbage\r\n", {:error, {:bad_trailer_line, "garbage"}}},
    {"status and message", "grpc-status: 5\r\ngrpc-message: gone\r\n",
     {:ok, %{"grpc-status" => 5, "grpc-message" => "gone"}}},
    {"LF-only line endings", "grpc-status: 0\n", {:ok, %{"grpc-status" => 0}}}
  ]

  test "trailer parser: every vector yields its typed result and encode round-trips" do
    for {name, data, expected} <- @trailer_vectors do
      assert Framing.parse_trailers(data) == expected, name
    end

    trailers = Dispatch.trailers({:error, 5, "gone"})

    assert trailers |> Framing.encode_trailers() |> IO.iodata_to_binary() |> Framing.parse_trailers() ==
             {:ok, trailers}
  end

  # -- gRPC dispatch / binding status table ------------------------------------------

  @dispatch_vectors [
    {:task_not_found, 5, "NOT_FOUND"},
    {:task_not_cancelable, 9, "FAILED_PRECONDITION"},
    {:push_notification_not_supported, 9, "FAILED_PRECONDITION"},
    {:unsupported_operation, 9, "FAILED_PRECONDITION"},
    {:invalid_params, 3, "INVALID_ARGUMENT"},
    {:task_generation_mismatch, 10, "ABORTED"}
  ]

  test "dispatch maps every typed A2A error to its binding-table gRPC status" do
    for {constructor, grpc, name} <- @dispatch_vectors do
      error = apply(Error, constructor, [])
      assert {:error, ^grpc, message, _details} = Dispatch.error_to_grpc(error)
      assert is_binary(message)
      assert Dispatch.status_name(grpc) == name
      assert Error.bindings(:all)[error.code] == {Error.http_status(error.code), grpc, name}
    end

    assert Dispatch.status_name(999) == "UNKNOWN"
  end

  test "dispatch refuses unknown RPCs UNIMPLEMENTED and maps raw send-path reasons" do
    assert {:error, 12, "Method not found: " <> _} =
             Dispatch.call("/lf.a2a.v1.A2AService/NoSuchRpc", %{}, nil)

    assert {:error, 10, _, [_]} = Dispatch.reason_error(:generation_mismatch)
    assert {:error, 3, _, _} = Dispatch.reason_error(:context_mismatch)
    assert {:error, 9, _, _} = Dispatch.reason_error(:not_continuable)
    assert Dispatch.reason_error(:something_unmapped) == nil

    assert Dispatch.trailers({:ok, %{}}) == %{"grpc-status" => 0}
    assert Dispatch.trailers({:error, 5, "gone"}) == %{"grpc-status" => 5, "grpc-message" => "gone"}
  end

  # -- HTTP+JSON binding: typed error envelopes ---------------------------------------

  defp rest_call(rest, method, path, body \\ nil, identity? \\ true) do
    conn =
      Plug.Test.conn(method, path, body)
      |> Plug.Conn.put_req_header("content-type", "application/json")

    conn = if identity?, do: Auth.put_identity(conn, %{identity: "alice"}), else: conn
    HTTPJSON.call(conn, rest)
  end

  defp error_body(conn), do: Jason.decode!(conn.resp_body)["error"]

  defp reasons(conn), do: for(d <- error_body(conn)["details"] || [], do: d["reason"])

  @rest_vectors [
    {"unknown task", :get, "/tasks/no-such-task", nil, 404, "NOT_FOUND", nil},
    {"cancel of unknown task", :post, "/tasks/no-such-task:cancel", "{}", 404, "NOT_FOUND", nil},
    {"unknown route", :get, "/nope/x/y", nil, 404, nil, nil},
    {"push routes while push is off", :post, "/tasks/t1/pushNotificationConfigs", "{}", 400,
     "FAILED_PRECONDITION", "PUSH_NOTIFICATION_NOT_SUPPORTED"},
    {"extended card with no provider", :get, "/extendedAgentCard", nil, 400,
     "FAILED_PRECONDITION", "EXTENDED_AGENT_CARD_NOT_CONFIGURED"},
    {"malformed JSON body", :post, "/message:send", "{", 400, "INVALID_ARGUMENT", nil}
  ]

  test "HTTP+JSON binding answers each hostile request with its table row", %{rest: rest} do
    for {name, method, path, body, status, grpc_name, reason} <- @rest_vectors do
      conn = rest_call(rest, method, path, body)
      assert conn.status == status, name

      if grpc_name, do: assert(error_body(conn)["status"] == grpc_name, name)
      if reason, do: assert(reason in reasons(conn), name)
    end
  end

  test "HTTP+JSON: unknown method/path is 404, oversize body is refused, extended card needs identity",
       %{rest: rest} do
    assert rest_call(rest, :delete, "/tasks").status == 404

    padded = Jason.encode!(%{"pad" => String.duplicate("x", 4_096)})
    assert rest_call(rest, :post, "/message:send", padded).status in [400, 413]

    assert rest_call(rest, :get, "/extendedAgentCard", nil, false).status == 400
  end

  test "red witness: refused HTTP+JSON requests leave the task store empty", %{rest: rest} do
    assert rest_call(rest, :post, "/message:send", "{").status == 400
    assert rest_call(rest, :post, "/tasks/no-such-task:cancel", "{}").status == 404

    conn = rest_call(rest, :get, "/tasks")
    assert conn.status == 200
    assert %{"tasks" => []} = Jason.decode!(conn.resp_body)
  end

  # -- pinned fuzzy statuses (lib/ash_a2a/transport/http_json.ex) -----------------------
  #
  # `DELETE /tasks`: only `GET /tasks` is routed for the one-segment path, so a
  # DELETE falls through every `dispatch/2` clause to `not_found/1` (404, never
  # 405). `GET /extendedAgentCard` with no `:extended_card` configured answers
  # `authenticated_extended_card_not_configured` as 400 BEFORE the identity
  # check; the identity-less 401 branch is reachable only when a card is
  # configured, which this court's REST plug never does.

  test "pinned statuses: DELETE /tasks is exactly 404; extended card without identity is exactly 400",
       %{rest: rest} do
    conn = rest_call(rest, :delete, "/tasks")
    assert conn.status == 404
    assert error_body(conn)["status"] == "NOT_FOUND"

    conn = rest_call(rest, :get, "/extendedAgentCard", nil, false)
    assert conn.status == 400
    assert error_body(conn)["status"] == "FAILED_PRECONDITION"
    assert "EXTENDED_AGENT_CARD_NOT_CONFIGURED" in reasons(conn)
  end

  # -- version gating and ifGenerationMatch validation -----------------------------------

  @gated_keys [
    "generation",
    "timeline",
    "startGeneration",
    "endGeneration",
    "protocolVersion",
    "messageUpdate"
  ]

  @versions [nil, "0.3", "1.0", "1.1"]

  defp walk_keys(%{} = map), do: Enum.flat_map(map, fn {k, v} -> [k | walk_keys(v)] end)
  defp walk_keys(list) when is_list(list), do: Enum.flat_map(list, &walk_keys/1)
  defp walk_keys(_other), do: []

  defp gated_keys_in(term), do: term |> walk_keys() |> Enum.filter(&(&1 in @gated_keys)) |> Enum.uniq()

  defp with_version(conn, nil), do: conn
  defp with_version(conn, version), do: Plug.Conn.put_req_header(conn, "a2a-version", version)

  defp rpc(plug, body, version) do
    conn =
      Plug.Test.conn(:post, "/", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> with_version(version)
      |> ProtocolPlug.call(plug)

    Jason.decode!(conn.resp_body)
  end

  defp rest_v(rest, method, path, body, version) do
    conn =
      Plug.Test.conn(method, path, body && Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> with_version(version)
      |> Auth.put_identity(%{identity: "alice"})

    HTTPJSON.call(conn, rest)
  end

  defp task_of(%{"task" => %{} = task}), do: task
  defp task_of(%{} = task), do: task

  defp continue_params(task, configuration) do
    message =
      send_params()["message"]
      |> Map.put("taskId", task["id"])
      |> Map.put("contextId", task["contextId"])

    %{"message" => message, "configuration" => configuration}
  end

  defp seed_rpc_task(plug) do
    assert %{"result" => result} = rpc(plug, send_request(%{"id" => "seed"}), "1.1")
    task_of(result)
  end

  defp seed_rest_task(rest) do
    conn = rest_v(rest, :post, "/message:send", %{"message" => send_params()["message"]}, "1.1")
    assert conn.status == 200
    task_of(Jason.decode!(conn.resp_body))
  end

  test "JSON-RPC version gating: no header, 0.3 and 1.0 carry no v1.1 fields; 1.1 does",
       %{plug: plug} do
    task = seed_rpc_task(plug)

    for version <- @versions do
      get = rpc(plug, envelope(%{"id" => 1, "method" => "tasks/get", "params" => %{"id" => task["id"]}}), version)
      assert %{"result" => got} = get, inspect(version)

      list = rpc(plug, envelope(%{"id" => 2}), version)
      assert %{"result" => %{"tasks" => [_ | _]} = listed} = list, inspect(version)

      sent = rpc(plug, send_request(%{"id" => 3}), version)
      assert %{"result" => _} = sent, inspect(version)

      if version == "1.1" do
        assert "generation" in gated_keys_in(got)
        assert "generation" in gated_keys_in(listed)
      else
        assert gated_keys_in(got) == [], inspect(version)
        assert gated_keys_in(listed) == [], inspect(version)
        assert gated_keys_in(sent) == [], inspect(version)
      end
    end
  end

  test "HTTP+JSON version gating: no header, 0.3 and 1.0 carry no v1.1 fields; 1.1 does",
       %{rest: rest} do
    task = seed_rest_task(rest)

    for version <- @versions do
      got = rest_v(rest, :get, "/tasks/#{task["id"]}", nil, version)
      assert got.status == 200, inspect(version)
      got_body = Jason.decode!(got.resp_body)

      listed = rest_v(rest, :get, "/tasks", nil, version)
      assert listed.status == 200, inspect(version)
      listed_body = Jason.decode!(listed.resp_body)

      sent = rest_v(rest, :post, "/message:send", %{"message" => send_params()["message"]}, version)
      assert sent.status == 200, inspect(version)
      sent_body = Jason.decode!(sent.resp_body)

      if version == "1.1" do
        assert "generation" in gated_keys_in(got_body)
        assert "generation" in gated_keys_in(listed_body)
      else
        assert gated_keys_in(got_body) == [], inspect(version)
        assert gated_keys_in(listed_body) == [], inspect(version)
        assert gated_keys_in(sent_body) == [], inspect(version)
      end
    end
  end

  # A PRESENT non-integer, negative, float, boolean or > int64 value is invalid
  # params; absent/null is "no guard".
  @malformed_generation_matches [
    "abc",
    "-1",
    "1.5",
    -1,
    1.5,
    true,
    false,
    9_223_372_036_854_775_808,
    [1],
    %{"a" => 1}
  ]

  test "JSON-RPC: malformed ifGenerationMatch is -32602 and leaves the task unchanged",
       %{plug: plug} do
    task = seed_rpc_task(plug)
    get = envelope(%{"id" => "g", "method" => "tasks/get", "params" => %{"id" => task["id"]}})
    assert %{"result" => before} = rpc(plug, get, "1.1")

    for value <- @malformed_generation_matches do
      request =
        send_request(%{
          "id" => "m",
          "params" => continue_params(task, %{"ifGenerationMatch" => value})
        })

      assert %{"error" => %{"code" => -32_602}} = rpc(plug, request, "1.1"), inspect(value)
      assert %{"result" => ^before} = rpc(plug, get, "1.1"), inspect(value)
    end

    # red witness: absent and null are no guard, never invalid params
    for configuration <- [%{}, %{"ifGenerationMatch" => nil}] do
      request = send_request(%{"id" => "n", "params" => continue_params(task, configuration)})
      message = get_in(rpc(plug, request, "1.1"), ["error", "message"]) || ""
      refute message =~ "ifGenerationMatch", inspect(configuration)
    end
  end

  test "HTTP+JSON: malformed ifGenerationMatch is 400 INVALID_ARGUMENT and leaves the task unchanged",
       %{rest: rest} do
    task = seed_rest_task(rest)
    before = rest_v(rest, :get, "/tasks/#{task["id"]}", nil, "1.1").resp_body

    for value <- @malformed_generation_matches do
      conn =
        rest_v(rest, :post, "/message:send", continue_params(task, %{"ifGenerationMatch" => value}), "1.1")

      assert conn.status == 400, inspect(value)
      assert error_body(conn)["status"] == "INVALID_ARGUMENT", inspect(value)
      assert rest_v(rest, :get, "/tasks/#{task["id"]}", nil, "1.1").resp_body == before, inspect(value)
    end

    # red witness: absent and null are no guard, never invalid params
    for configuration <- [%{}, %{"ifGenerationMatch" => nil}] do
      conn = rest_v(rest, :post, "/message:send", continue_params(task, configuration), "1.1")
      message = get_in(Jason.decode!(conn.resp_body), ["error", "message"]) || ""
      refute message =~ "ifGenerationMatch", inspect(configuration)
    end
  end

  # -- credential validators ----------------------------------------------------------

  @secret "c03-hs256-secret-c03-hs256-secret"

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  defp jwt(header, claims, secret) do
    h = b64(Jason.encode!(header))
    p = b64(Jason.encode!(claims))
    sig = :crypto.mac(:hmac, :sha256, secret, h <> "." <> p)
    h <> "." <> p <> "." <> b64(sig)
  end

  defp jwt_config(extra \\ []) do
    Keyword.merge(
      [secret: @secret, issuer: "https://iss", audience: "agent", required_scopes: ["read"]],
      extra
    )
  end

  defp claims(overrides) do
    now = System.system_time(:second)

    Map.merge(
      %{"sub" => "user-1", "exp" => now + 600, "iss" => "https://iss", "aud" => "agent", "scope" => "read write"},
      overrides
    )
  end

  test "bearer JWT validator: every hostile token yields its typed refusal code" do
    now = System.system_time(:second)
    hs = %{"alg" => "HS256", "typ" => "JWT"}

    vectors = [
      {"expired", jwt(hs, claims(%{"exp" => now - 1_000}), @secret), jwt_config(), :token_expired},
      {"not yet valid", jwt(hs, claims(%{"nbf" => now + 1_000}), @secret), jwt_config(),
       :token_not_yet_valid},
      {"no exp", jwt(hs, Map.delete(claims(%{}), "exp"), @secret), jwt_config(), :missing_claim},
      {"wrong issuer", jwt(hs, claims(%{"iss" => "https://evil"}), @secret), jwt_config(),
       :invalid_issuer},
      {"wrong audience", jwt(hs, claims(%{"aud" => "other"}), @secret), jwt_config(),
       :invalid_audience},
      {"scope shortfall", jwt(hs, claims(%{"scope" => "write"}), @secret), jwt_config(),
       :insufficient_scope},
      {"signed with another secret", jwt(hs, claims(%{}), "another-secret-another-secret!!"),
       jwt_config(), :bad_signature},
      {"alg none", jwt(%{"alg" => "none"}, claims(%{}), @secret), jwt_config(),
       :unsupported_algorithm},
      {"alg outside the configured allowlist", jwt(%{"alg" => "HS512"}, claims(%{}), @secret),
       jwt_config(algorithms: "HS256"), :algorithm_mismatch},
      {"missing alg header", jwt(%{"typ" => "JWT"}, claims(%{}), @secret), jwt_config(),
       :malformed_token},
      {"two segments", "only.two", jwt_config(), :malformed_token},
      {"non-base64url segments", "!!!.!!!.!!!", jwt_config(), :malformed_token},
      {"payload is not a JSON object", b64(~s({"alg":"HS256"})) <> "." <> b64("[1]") <> ".c2ln",
       jwt_config(), :malformed_token},
      {"RS256 kid absent from JWKS",
       jwt(%{"alg" => "RS256", "kid" => "k1"}, claims(%{}), @secret),
       jwt_config(jwks: %{"keys" => []}), :unknown_kid},
      {"RS256 with no JWKS source", jwt(%{"alg" => "RS256"}, claims(%{}), @secret), jwt_config(),
       :missing_jwks}
    ]

    for {name, token, config, code} <- vectors do
      assert {:error, %{code: ^code}} = SecurityValidators.validate(:bearer, token, config), name
    end

    assert {:error, %{code: :invalid_token}} = SecurityValidators.validate(:bearer, 5, jwt_config())
  end

  test "red witness: a valid HS256 JWT is admitted, the payload-tampered one is refused" do
    hs = %{"alg" => "HS256", "typ" => "JWT"}
    token = jwt(hs, claims(%{}), @secret)

    assert {:ok, %{"iss" => "https://iss", scheme_kind: :bearer}} =
             SecurityValidators.validate(:bearer, token, jwt_config())

    [h, _p, s] = String.split(token, ".")
    tampered = Enum.join([h, b64(Jason.encode!(claims(%{"scope" => "read admin"}))), s], ".")

    assert {:error, %{code: :bad_signature}} =
             SecurityValidators.validate(:bearer, tampered, jwt_config())
  end

  test "API key, mTLS and scheme-routing validators refuse with typed codes" do
    key_vectors = [
      {"wrong key", "nope", [keys: ["good-key"]], :invalid_api_key},
      {"empty credential", "", [keys: ["good-key", ""]], :invalid_api_key},
      {"non-binary credential", 42, [keys: ["good-key"]], :invalid_api_key},
      {"no keys configured", "good-key", [keys: []], :unconfigured_scheme}
    ]

    for {name, credential, config, code} <- key_vectors do
      assert {:error, %{code: ^code}} = SecurityValidators.validate(:key, credential, config), name
    end

    assert {:ok, %{scheme_kind: :key, authenticated: true}} =
             SecurityValidators.validate(:key, "good-key", keys: ["good-key"])

    assert {:error, %{code: :unconfigured_scheme}} =
             SecurityValidators.validate(:mtls, %{fingerprint: "ab"}, [])

    assert {:error, %{code: :invalid_client_cert}} =
             SecurityValidators.validate(:mtls, %{fingerprint: "ab"}, fingerprints: ["cd"])

    verify = SecurityValidators.verifier(%{"known" => [kind: :key, keys: ["good-key"]]})
    conn = Plug.Test.conn(:get, "/")
    assert {:error, %{code: :unconfigured_scheme}} = verify.("unknown", "good-key", conn)
    assert {:ok, %{scheme_kind: :key}} = verify.("known", "good-key", conn)
    assert {:error, %{code: :invalid_api_key}} = verify.("known", "bad-key", conn)
  end

  # -- agent registry: disclosure and criteria matching -------------------------------

  @card_a %{
    name: "a",
    provider: "Acme",
    capabilities: %{streaming: true},
    default_input_modes: ["text/plain"],
    skills: [%{id: "s1", tags: ["pricing"]}]
  }
  @card_b %{name: "b", provider: %{organization: "Globex"}, skills: [%{"id" => "s2", "tags" => ["risk"]}]}

  test "registry: lookups, criteria and per-principal disclosure answer typed results" do
    name = AshA2A.Courts.LangsecWireQuarantineCourtTest.RegistryDisclosure

    start_supervised!(
      {Registry,
       name: name, disclose: fn card, principal -> if principal == "admin", do: card, else: nil end}
    )

    mod_a = AshA2A.Courts.Fixtures.C03.RegistryA
    mod_b = AshA2A.Courts.Fixtures.C03.RegistryB
    assert Registry.get(name, mod_a) == {:error, :not_found}

    :ok = Registry.register(name, mod_a, @card_a)
    :ok = Registry.register(name, mod_b, @card_b)
    assert Registry.get(name, mod_a) == {:ok, @card_a}

    criteria_vectors = [
      {%{skill_id: "s1"}, [mod_a]},
      {%{tag: "risk"}, [mod_b]},
      {%{provider: "Acme"}, [mod_a]},
      {%{provider: "Globex"}, [mod_b]},
      {%{capabilities: %{streaming: true}}, [mod_a]},
      {%{input_mode: "text/plain"}, [mod_a]},
      {%{tag: "pricing", provider: "Globex"}, []},
      {%{unknown_key: 1}, [mod_a, mod_b]}
    ]

    for {criteria, expected} <- criteria_vectors do
      found = name |> Registry.find(criteria) |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert found == Enum.sort(expected), inspect(criteria)
    end

    # disclosure: a hidden agent is indistinguishable from an absent one
    assert Registry.get_for(name, mod_a, "guest") == {:error, :not_found}
    assert Registry.get_for(name, mod_a, "admin") == {:ok, @card_a}
    assert Registry.list_for(name, "guest") == []
    assert length(Registry.list_for(name, "admin")) == 2
    assert Registry.all(name, "guest") == []

    :ok = Registry.unregister(name, mod_a)
    assert Registry.get(name, mod_a) == {:error, :not_found}
    assert Registry.find_by_skill(name, "pricing") == []
  end

  test "red witness: a card lacking every criterion field never matches and never crashes" do
    name = AshA2A.Courts.LangsecWireQuarantineCourtTest.RegistryBare
    start_supervised!({Registry, name: name})
    mod = AshA2A.Courts.Fixtures.C03.RegistryBare
    :ok = Registry.register(name, mod, %{name: "bare"})

    for criteria <- [%{tag: "x"}, %{skill_id: "x"}, %{provider: "x"}, %{capabilities: %{a: 1}}] do
      assert Registry.find(name, criteria) == [], inspect(criteria)
    end

    assert Registry.find(name, %{}) == [{mod, %{name: "bare"}}]
  end

  # -- static scan: no unsafe atom minting / deserialization on wire modules -----

  # Allowlist: `{relative_path, rule}` pairs permitted to match. Empty by design
  # (zero hits at authoring time); growth is a reviewed diff.
  @allowlist []

  @wire_root Path.expand("../../lib/ash_a2a/protocol", __DIR__)

  defp scan_source(source) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _} -> String.starts_with?(String.trim_leading(line), "#") end)
    |> Enum.flat_map(fn {line, n} ->
      cond do
        line =~ ~r/String\.to_atom\(|List\.to_atom\(|:erlang\.list_to_atom\(|:erlang\.binary_to_atom\(/ ->
          [{n, :unsafe_atom, String.trim(line)}]

        line =~ ~r/binary_to_term\(/ and not (line =~ ":safe") ->
          [{n, :unsafe_binary_to_term, String.trim(line)}]

        true ->
          []
      end
    end)
  end

  test "static scan: wire modules under lib/ash_a2a/protocol mint no atoms and use no unsafe binary_to_term" do
    files = Path.wildcard(Path.join(@wire_root, "**/*.ex"))
    assert files != [], "wire root #{@wire_root} has no sources; scan would be vacuous"

    violations =
      for file <- files,
          rel = Path.relative_to(file, @wire_root),
          {n, rule, text} <- scan_source(File.read!(file)),
          {rel, rule} not in @allowlist do
        "#{rel}:#{n} #{rule}: #{text}"
      end

    assert violations == []
  end

  test "red witness: the scanner flags a synthetic violating source" do
    source = """
    defmodule Bad do
      def a(x), do: String.to_atom(x)
      def b(x), do: :erlang.binary_to_term(x)
      def c(x), do: :erlang.binary_to_term(x, [:safe])
      # String.to_atom(commented)
    end
    """

    assert [{2, :unsafe_atom, _}, {3, :unsafe_binary_to_term, _}] = scan_source(source)
  end

  # -- BCR Airlock: zero-persuasion detachment intake + outbound anti-solicitation --
  #
  # RFC-BCR-0001 base sections (Level 2 BCR-DETACHMENT-AIRLOCK), W-C2 lane
  # L4-BCR-AIRLOCK. Pure gate: the park state is passed, the clock is injected.

  describe "BCR Airlock: detachment intake and outbound anti-solicitation (RFC-BCR-0001)" do
    alias AshA2A.BCR.Airlock
    alias AshA2A.Genesis.DigestCanon

    @detached %{
      counterparty: "did:example:counterparty1",
      authority: true,
      cutover: true,
      advisors: true,
      commercial: true
    }

    @attached %{@detached | advisors: false}

    test "4/4 Equal Business Stature admits detached_ready" do
      assert Airlock.intake(@detached, %{}) == {:ok, :detached_ready}
    end

    test "red witness: 3/4 is terminally parked with the exact failed_points list" do
      assert {:error,
              %{
                outcome: :attached_parked,
                refusal: :bcr_e007,
                failed_points: [:advisors]
              }} = Airlock.intake(@attached, %{})

      # two failed points are listed exactly and in gate order, never collapsed
      two_down = %{@detached | cutover: false, commercial: "not a boolean"}
      assert {:error, %{failed_points: [:cutover, :commercial], refusal: :bcr_e007}} =
               Airlock.intake(two_down, %{})

      # a float answer is a typed precision refusal, never a stature answer
      assert {:error, %{refusal: :bcr_e012}} = Airlock.intake(%{@detached | authority: 1.5}, %{})
    end

    test "red witness: park-once law — the second outreach attempt refuses BCR-E007 with zero retries" do
      assert {:error, %{outcome: :attached_parked}} = Airlock.intake(@attached, %{})

      # first park records exactly one terminal notice
      assert {:ok, parked} = Airlock.park_once(%{}, @attached)
      assert parked["did:example:counterparty1"] == %{
               outcome: :attached_parked,
               refusal: :bcr_e007,
               notices: 1,
               retries: 0
             }

      # a second park_once for the same counterparty refuses
      assert Airlock.park_once(parked, @attached) == {:error, :bcr_e007}

      # a second intake through the parked state refuses with the exhausted shape
      assert {:error,
              %{
                refusal: :bcr_e007,
                park_once_exhausted: true,
                notices: 1,
                retries: 0,
                failed_points: []
              }} = Airlock.intake(@attached, parked)

      # an even fully-detached retry through the parked state still refuses: zero retries
      assert {:error, %{park_once_exhausted: true}} = Airlock.intake(@detached, parked)

      # unparked counterparties are unaffected by another's park
      other = %{@detached | counterparty: "did:example:counterparty2", cutover: false}
      assert {:error, %{failed_points: [:cutover], refusal: :bcr_e007}} =
               Airlock.intake(other, parked)
    end

    test "outbound with pull_event provenance is admitted" do
      assert Airlock.outbound_gate(%{target: "did:example:counterparty1", provenance: :pull_event},
               now: 1_000
             ) == {:ok, :outbound_admitted}
    end

    test "outbound with a valid unexpired matching warm-intro token is admitted" do
      {:ok, token_ni} = DigestCanon.encode_canon(:crypto.hash(:sha512, "warm-intro-voucher-1"))

      token = %{
        target: "did:example:counterparty1",
        expires_at: 2_000,
        token_ni: token_ni
      }

      assert Airlock.outbound_gate(%{target: "did:example:counterparty1", warm_intro: token},
               now: 1_500
             ) == {:ok, :outbound_admitted}
    end

    test "red witness: outbound with neither pull provenance nor token refuses BCR-E008" do
      assert Airlock.outbound_gate(%{target: "did:example:counterparty1"}, now: 1_000) ==
               {:error, :bcr_e008}

      # no-provenance and no injected now must never admit
      assert Airlock.outbound_gate(%{target: "did:example:counterparty1", provenance: :cold_blast}, []) ==
               {:error, :bcr_e008}

      assert Airlock.outbound_gate("not a delivery", now: 1_000) == {:error, :bcr_e008}
    end

    test "red witness: an expired warm-intro token refuses BCR-E008 (injected clock)" do
      {:ok, token_ni} = DigestCanon.encode_canon(:crypto.hash(:sha512, "warm-intro-voucher-exp"))
      token = %{target: "did:example:counterparty1", expires_at: 2_000, token_ni: token_ni}

      # before expiry it admits; at and past the expiry instant it refuses
      delivery = %{target: "did:example:counterparty1", warm_intro: token}
      assert Airlock.outbound_gate(delivery, now: 1_999) == {:ok, :outbound_admitted}
      assert Airlock.outbound_gate(delivery, now: 2_000) == {:error, :bcr_e008}
      assert Airlock.outbound_gate(delivery, now: 3_000) == {:error, :bcr_e008}

      # a token addressed to a different target refuses even unexpired
      misdirected = %{target: "did:example:counterparty1", warm_intro: %{token | target: "did:example:other"}}
      assert Airlock.outbound_gate(misdirected, now: 1_000) == {:error, :bcr_e008}

      # a non-integer injected clock fails closed, never guesses the wall clock
      assert Airlock.outbound_gate(delivery, now: "soon") == {:error, :bcr_e008}

      # a malformed token digest refuses even unexpired and matching
      bad_digest = %{target: "did:example:counterparty1", expires_at: 2_000, token_ni: "zz"}
      assert Airlock.outbound_gate(%{target: "did:example:counterparty1", warm_intro: bad_digest},
               now: 1_000
             ) == {:error, :bcr_e008}

      # a float anywhere in the delivery is a typed BCR-E012 precision refusal
      assert Airlock.outbound_gate(%{target: "did:example:counterparty1", fee: 1.5}, now: 1_000) ==
               {:error, :bcr_e012}
    end
  end

  # -- BCR Amendment A1: sub-Turing V-TAS grammar gate + acoustic ROM pin ------------
  #
  # RFC-BCR-0001 A1 §13.8 grammar table (0xE701 law), §13.13 BCR-E016/E017,
  # W-C3 lane L1-VTAS-GRAMMAR. Pure gate: typed token list in, candidate
  # delta or typed refusal out; the ROM digest is passed in, never read from
  # ambient state; no clock plays any role.

  describe "V-TAS grammar gate: sub-Turing parse, mode pruning, ROM pin (RFC-BCR-0001 A1)" do
    alias AshA2A.Genesis.DigestCanon
    alias AshA2A.Vtas.Grammar

    @edit_armed 0x0002
    @parity_mode 0x0006
    @sim_mode 0x000A
    @cutover_mode 0x0008

    # {name, mode_mask, tokens, expected candidate delta}
    defp positives do
      [
        {"arm from bit0 mode", 0x0001, ["ARM SANDBOX EDIT"],
         %{verb: :arm_sandbox_edit, opcode: 0x00, operand: nil}},
        {"phrase form at the lo bound", @edit_armed, ["set margin floor", 1500],
         %{verb: :set_margin_floor_bps, opcode: 0x01, operand: 1500}},
        {"atom form at the hi bound", @edit_armed, [:set_margin_floor_bps, 8500],
         %{verb: :set_margin_floor_bps, opcode: 0x01, operand: 8500}},
        {"opcode form at the lo bound", @edit_armed, [0x02, 15],
         %{verb: :set_sla_window_min, opcode: 0x02, operand: 15}},
        {"sla window at the hi bound", @edit_armed, ["SET SLA WINDOW", 1440],
         %{verb: :set_sla_window_min, opcode: 0x02, operand: 1440}},
        {"sla penalty zero is a lawful bound", @edit_armed, ["set sla penalty", 0],
         %{verb: :set_sla_penalty_bps, opcode: 0x03, operand: 0}},
        {"sla penalty at the hi bound", @edit_armed, [0x03, 2500],
         %{verb: :set_sla_penalty_bps, opcode: 0x03, operand: 2500}},
        {"crew wip cap at the lo bound", @edit_armed, [0x04, 1],
         %{verb: :set_crew_wip_cap, opcode: 0x04, operand: 1}},
        {"shift ceiling at the hi bound", @edit_armed, ["set shift ceiling", 720],
         %{verb: :set_shift_ceiling_min, opcode: 0x05, operand: 720}},
        {"cooldown at the hi bound", @edit_armed, [0x06, 120],
         %{verb: :set_cooldown_min, opcode: 0x06, operand: 120}},
        {"mixed-case phrase with binary enum operand", @edit_armed, ["Add Field Step", "Sign_Off"],
         %{verb: :add_field_step, opcode: 0x07, operand: :sign_off}},
        {"remove field step allows only the unlocked subset", @edit_armed,
         ["remove field step", :photo_proof],
         %{verb: :remove_field_step, opcode: 0x08, operand: :photo_proof}},
        {"parity needs bit1+bit2", @parity_mode, ["run parity check"],
         %{verb: :run_parity_check, opcode: 0x0A, operand: nil}},
        {"simulate dispatch with an atom scenario", @sim_mode, [:simulate_dispatch, :storm_surge],
         %{verb: :simulate_dispatch, opcode: 0x0B, operand: :storm_surge}},
        {"compile sandbox ui", @edit_armed, ["compile sandbox ui"],
         %{verb: :compile_sandbox_ui, opcode: 0x0C, operand: nil}},
        {"commit sandbox epoch by opcode", @sim_mode, [0x0D],
         %{verb: :commit_sandbox_epoch, opcode: 0x0D, operand: nil}},
        {"rollback sandbox", @parity_mode, ["rollback sandbox"],
         %{verb: :rollback_sandbox, opcode: 0x0E, operand: nil}},
        {"cutover needs only bit3", @cutover_mode, ["REQUEST CUTOVER"],
         %{verb: :request_cutover, opcode: 0x0F, operand: nil}}
      ]
    end

    test "positive parses: every pinned verb parses in its enabling mode at its operand bounds" do
      for {name, mode, tokens, expected} <- positives() do
        assert Grammar.parse(mode, tokens) == {:ok, expected}, name
      end
    end

    test "red witness: escalation verbs refuse under any casing, any mode, any position" do
      vectors = [
        {"upper-case, full-session mode", 0x000F, ["CALL FOUNDER"]},
        {"mixed-case with trailing operand", @edit_armed, ["Schedule Human Review", 1500]},
        {"lower-case in operand position", @edit_armed,
         ["set margin floor", "please escalate operator"]}
      ]

      for {name, mode, tokens} <- vectors do
        assert {:error, %{refusal: :bcr_e016, detail: :human_escalation_unrepresentable}} =
                 Grammar.parse(mode, tokens), name
      end
    end

    test "red witness: out-of-mask verbs are pruned before any operand is scored" do
      vectors = [
        {"arm without bit0", 0x0000, ["arm sandbox edit"]},
        {"set without the edit-armed bit", 0x0001, ["set margin floor", 1500]},
        {"parity without bit2", 0x0002, [0x0A]},
        {"cutover without bit3", 0x0006, ["request cutover"]},
        {"commit without bit3", 0x0002, ["commit sandbox epoch"]}
      ]

      for {name, mode, tokens} <- vectors do
        assert {:error, %{refusal: :bcr_e016, detail: :mode_mask_pruned}} =
                 Grammar.parse(mode, tokens), name
      end
    end

    test "red witness: out-of-bounds operands refuse with the pinned bounds law" do
      vectors = [
        {"margin below floor", @edit_armed, [:set_margin_floor_bps, 1499]},
        {"margin above ceiling", @edit_armed, ["set margin floor", 8501]},
        {"sla window below", @edit_armed, [0x02, 14]},
        {"sla window above", @edit_armed, [:set_sla_window_min, 1441]},
        {"negative penalty via text operand", @edit_armed, ["set sla penalty", "-1"]},
        {"penalty above cap", @edit_armed, [0x03, 2501]},
        {"wip cap zero", @edit_armed, [0x04, 0]},
        {"wip cap nine", @edit_armed, [:set_crew_wip_cap, 9]},
        {"shift ceiling below", @edit_armed, [0x05, 239]},
        {"cooldown above", @edit_armed, [0x06, 121]}
      ]

      for {name, mode, tokens} <- vectors do
        assert {:error, %{refusal: :bcr_e016, detail: :operand_out_of_bounds}} =
                 Grammar.parse(mode, tokens), name
      end
    end

    test "red witness: float operands refuse BCR-E012; non-integer operands refuse BCR-E016" do
      assert {:error, %{refusal: :bcr_e012, detail: :float_forbidden}} =
               Grammar.parse(@edit_armed, [:set_margin_floor_bps, 1.5])

      assert {:error, %{refusal: :bcr_e012, detail: :float_forbidden}} =
               Grammar.parse(1.5, [:arm_sandbox_edit])

      vectors = [
        {"alphabetic operand", ["set sla window", "abc"]},
        {"decimal text operand", ["set sla window", "1.5"]},
        {"boolean operand", [:set_crew_wip_cap, true]}
      ]

      for {name, tokens} <- vectors do
        assert {:error, %{refusal: :bcr_e016, detail: :non_integer_operand}} =
                 Grammar.parse(@edit_armed, tokens), name
      end
    end

    test "red witness: masked 0xF0-0xFF opcodes refuse under any mode mask" do
      for opcode <- [0xF0, 0xF5, 0xFF] do
        assert {:error, %{refusal: :bcr_e016, detail: :masked_opcode_range}} =
                 Grammar.parse(0x000F, [opcode]), "opcode 0x" <> Integer.to_string(opcode, 16)
      end
    end

    test "red witness: out-of-table verbs, >4 tokens and stray operand tokens refuse" do
      assert {:error, %{refusal: :bcr_e016, detail: :unknown_verb}} =
               Grammar.parse(0x000F, ["open the pod bay doors"])

      assert {:error, %{refusal: :bcr_e016, detail: :unknown_verb}} =
               Grammar.parse(0x000F, [:make_me_money])

      assert {:error, %{refusal: :bcr_e016, detail: :unknown_verb}} = Grammar.parse(0x000F, [0x10])

      assert {:error, %{refusal: :bcr_e016, detail: :token_bound_exceeded}} =
               Grammar.parse(0x000F, [1, 2, 3, 4, 5])

      assert {:error, %{refusal: :bcr_e016, detail: :unexpected_operand_token}} =
               Grammar.parse(0x000F, ["run parity check", 5])

      assert {:error, %{refusal: :bcr_e016, detail: :missing_operand}} =
               Grammar.parse(@edit_armed, ["set margin floor"])

      assert {:error, %{refusal: :bcr_e016, detail: :empty_command}} = Grammar.parse(0x000F, [])

      assert {:error, %{refusal: :bcr_e016, detail: :tokens_not_a_list}} =
               Grammar.parse(0x000F, "run parity check")
    end

    test "acoustic ROM pin: any decodable form of the pinned digest verifies — a form change is never a digest change" do
      raw = :crypto.hash(:sha512, "c03-acoustic-template-rom")
      {:ok, pin} = DigestCanon.encode_canon(raw)
      hex = Base.encode16(raw, case: :lower)
      bare = Base.url_encode64(raw, padding: false)

      assert Grammar.acoustic_rom_check(pin, pin) == {:ok, :acoustic_rom_verified}
      assert Grammar.acoustic_rom_check(pin, hex) == {:ok, :acoustic_rom_verified}
      assert Grammar.acoustic_rom_check(pin, bare) == {:ok, :acoustic_rom_verified}
    end

    test "red witness: ROM drift, malformed presented digest and non-canonical pin refuse BCR-E017" do
      raw = :crypto.hash(:sha512, "c03-acoustic-template-rom")
      {:ok, pin} = DigestCanon.encode_canon(raw)
      {:ok, tampered} = DigestCanon.encode_canon(:crypto.hash(:sha512, "tampered-rom"))

      assert {:error, %{refusal: :bcr_e017, detail: :rom_digest_mismatch}} =
               Grammar.acoustic_rom_check(pin, tampered)

      assert {:error, %{refusal: :bcr_e017, detail: :rom_digest_malformed}} =
               Grammar.acoustic_rom_check(pin, "zz")

      assert {:error, %{refusal: :bcr_e017, detail: :rom_pin_not_canonical}} =
               Grammar.acoustic_rom_check(Base.encode16(raw, case: :lower), raw)

      assert {:error, %{refusal: :bcr_e017, detail: :rom_pin_not_canonical}} =
               Grammar.acoustic_rom_check(1.5, pin)
    end

    # -- 16th verb: SET_BILLING_RATE_CENTS (RFC opcode 0x09) ---------------------
    #
    # The table's only compound operand (ROLE_ENUM + exact-integer cents),
    # pinned for this verb only. The canonical acoustic utterance is five
    # words ("SET BILLING RATE" + role + exact-integer cents), presented to
    # the grammar as three typed tokens [verb, role, cents] — one token per
    # grammar unit — inside the unchanged 4-token bound. The unit travels in
    # the verb atom, never as a separate UNIT token. Every refusal law below
    # is witnessed through the same public Grammar.parse/2 as the positives.

    defp billing_delta(role, cents) do
      %{verb: :set_billing_rate_cents, opcode: 0x09, operand: %{role: role, rate_cents: cents}}
    end

    test "billing rate: all three roles admit at both bound edges in every verb form" do
      vectors = [
        {"phrase form, tech_l1 at the lo bound", ["SET BILLING RATE", "Tech_L1", 5000],
         billing_delta(:tech_l1, 5000)},
        {"atom form, tech_l1 at the hi bound", [:set_billing_rate_cents, :tech_l1, 95000],
         billing_delta(:tech_l1, 95000)},
        {"opcode form, tech_l2 at the lo bound", [0x09, :tech_l2, 5000],
         billing_delta(:tech_l2, 5000)},
        {"phrase form, tech_l2 at the hi bound", ["set billing rate", "TECH_L2", 95000],
         billing_delta(:tech_l2, 95000)},
        {"opcode form, master at the lo bound", [0x09, :master, 5000],
         billing_delta(:master, 5000)},
        {"atom form, master at the hi bound", [:set_billing_rate_cents, :master, 95000],
         billing_delta(:master, 95000)}
      ]

      for {name, tokens, expected} <- vectors do
        assert Grammar.parse(@edit_armed, tokens) == {:ok, expected}, name
      end
    end

    test "red witness: all-digit text cents re-enter the exact-integer law at both bounds" do
      assert Grammar.parse(@edit_armed, ["set billing rate", :tech_l1, "5000"]) ==
               {:ok, billing_delta(:tech_l1, 5000)}

      assert Grammar.parse(@edit_armed, [0x09, "MASTER", "95000"]) ==
               {:ok, billing_delta(:master, 95000)}
    end

    test "red witness: out-of-bounds cents refuse at both edges, integer and text forms" do
      vectors = [
        {"below the lo bound", [:set_billing_rate_cents, :tech_l2, 4999]},
        {"above the hi bound", [:set_billing_rate_cents, :tech_l2, 95_001]},
        {"text below the lo bound", ["set billing rate", :master, "4999"]},
        {"text above the hi bound", ["set billing rate", :master, "95001"]},
        {"negative via text", ["set billing rate", :tech_l1, "-1"]}
      ]

      for {name, tokens} <- vectors do
        assert {:error, %{refusal: :bcr_e016, detail: :operand_out_of_bounds}} =
                 Grammar.parse(@edit_armed, tokens), name
      end
    end

    test "red witness: unknown roles refuse operand_not_in_enum" do
      vectors = [
        {"unknown atom role", [:set_billing_rate_cents, :intern, 5000]},
        {"unknown binary role", ["set billing rate", "TECH_L3", 5000]},
        {"boolean role", [:set_billing_rate_cents, true, 5000]},
        {"integer role", ["set billing rate", 5, 5000]}
      ]

      for {name, tokens} <- vectors do
        assert {:error, %{refusal: :bcr_e016, detail: :operand_not_in_enum}} =
                 Grammar.parse(@edit_armed, tokens), name
      end
    end

    test "red witness: float cents refuse BCR-E012; non-integer cents refuse BCR-E016" do
      assert {:error, %{refusal: :bcr_e012, detail: :float_forbidden}} =
               Grammar.parse(@edit_armed, [:set_billing_rate_cents, :tech_l1, 7500.5])

      assert {:error, %{refusal: :bcr_e016, detail: :non_integer_operand}} =
               Grammar.parse(@edit_armed, ["set billing rate", :tech_l2, "7500.50"])

      assert {:error, %{refusal: :bcr_e016, detail: :non_integer_operand}} =
               Grammar.parse(@edit_armed, [:set_billing_rate_cents, :tech_l2, :master])
    end

    test "red witness: the escalation lexicon still refuses through the billing verb" do
      vectors = [
        {"escalation in role position", ["set billing rate", "please CALL FOUNDER first", 5000]},
        {"escalation in cents position", [0x09, :tech_l1, "escalate operator"]}
      ]

      for {name, tokens} <- vectors do
        assert {:error, %{refusal: :bcr_e016, detail: :human_escalation_unrepresentable}} =
                 Grammar.parse(@edit_armed, tokens), name
      end
    end

    test "red witness: compound-operand shape law — five-word utterance, three typed tokens" do
      # a lone role token is an incomplete compound operand: the exact-integer
      # cents word is required, never defaulted
      assert {:error, %{refusal: :bcr_e016, detail: :missing_operand}} =
               Grammar.parse(@edit_armed, [:set_billing_rate_cents, :tech_l1])

      # the unit travels in the verb atom: a trailing UNIT token is out of shape
      assert {:error, %{refusal: :bcr_e016, detail: :unexpected_operand_token}} =
               Grammar.parse(@edit_armed, [:set_billing_rate_cents, :tech_l1, 5000, "cents"])

      # mode pruning precedes any operand scoring, exactly as for the other verbs
      assert {:error, %{refusal: :bcr_e016, detail: :mode_mask_pruned}} =
               Grammar.parse(0x0001, [:set_billing_rate_cents, :tech_l1, 5000])

      # five typed tokens exceed the unchanged 4-token bound
      assert {:error, %{refusal: :bcr_e016, detail: :token_bound_exceeded}} =
               Grammar.parse(@edit_armed, [:set_billing_rate_cents, :tech_l1, 5000, "x", "y"])
    end
  end

  # -- FM Hard Amplitude Limiter: seven AM-band noise filters clip at W=0 --------
  #
  # ARDPRD_FM_REVOPS_ENGINE PRD functional capability 1 (ARD-INV-03..08,
  # symbolic), W-FM lane L1-FM-LIMITER. Pure gate: payload + injected opts in,
  # admission or W=0 clip refusal out; every clip carries pages_sent: 0,
  # queue_writes: 0, the clipping filter's name, and the content-addressed
  # payload digest. Hex codes 0xE541-0xE545 stay unemitted (collided avec
  # band / B-9): the interim symbolic atom set is the vocabulary.

  describe "FM limiter: seven AM-band noise filters clip at W=0 (ARDPRD_FM_REVOPS_ENGINE)" do
    alias AshA2A.FM.Limiter
    alias AshA2A.Genesis.DigestCanon

    doctest Limiter

    @clean %{
      counterparty: "did:example:vito1",
      intent: "capital coordination dossier request",
      custody_balance_minor_units: 0
    }

    @clean_opts [station_count: 4, eta_min_bps: 6_900, ebs_score: 4]

    defp admit(payload, overrides \\ []) do
      Limiter.evaluate(payload, Keyword.merge(@clean_opts, overrides))
    end

    test "clean Sovereign-VITO payload admits with W=0 fields and a canonical payload digest" do
      assert {:ok, admission} = admit(@clean)
      assert admission.outcome == :admitted
      assert admission.clipped_at == nil
      assert admission.pages_sent == 0
      assert admission.queue_writes == 0

      assert String.starts_with?(admission.payload_ni, "ni:///sha-512;")
      assert {:ok, <<_::size(512)>>} = DigestCanon.decode(admission.payload_ni)

      # one payload is one content address; any mutation is a different one
      assert {:ok, same} = admit(@clean)
      assert same.payload_ni == admission.payload_ni

      mutated = Map.put(@clean, :intent, "different dossier request")
      assert {:ok, other} = admit(mutated)
      refute other.payload_ni == admission.payload_ni

      # boundary controls: exactly 4 stations, exactly 9999 bps at full stature
      assert {:ok, _} = admit(@clean, station_count: 4, eta_min_bps: 9_999)
    end

    test "red witness: unsolicited prose (non-map payload) clips fm_clip at W=0" do
      assert {:error, clip} = admit("please book a meeting to discuss")
      assert clip.code == :fm_clip
      assert clip.clipped_at == :unsolicited_prose
      assert clip.detail == :payload_not_a_map
      assert clip.pages_sent == 0 and clip.queue_writes == 0

      assert {:error, list_clip} = admit([%{"say" => "hello"}])
      assert {list_clip.code, list_clip.clipped_at} == {:fm_clip, :unsolicited_prose}
    end

    test "red witness: station count below the EHT N>=4 floor clips station_floor" do
      for count <- [0, 3] do
        assert {:error, clip} = admit(@clean, station_count: count)
        assert clip.code == :station_floor
        assert clip.clipped_at == :station_floor
        assert clip.detail == %{declared: count}
        assert clip.pages_sent == 0 and clip.queue_writes == 0
      end

      # fail-closed: an undeclared station count is not a passing station count
      assert {:error, absent} = admit(@clean, station_count: nil)
      assert absent.code == :station_floor
      assert absent.detail == %{declared: 0}
    end

    test "red witness: synchronous meeting verbs clip fm_clip at W=0, case-insensitively" do
      vectors = [
        {"intro call", %{"plan" => "a quick 15-min intro call first"}},
        {"book a meeting", %{"ask" => "Book a Meeting at your convenience"}},
        {"discovery call", %{"next_step" => "schedule a DISCOVERY CALL"}},
        {"intro call", %{"nested" => %{"deep" => ["an intro call"]}}}
      ]

      for {verb, payload} <- vectors do
        assert {:error, clip} = admit(payload)
        assert clip.code == :fm_clip
        assert clip.clipped_at == :meeting_verb
        assert clip.detail == %{matched_verb: verb}
        assert clip.pages_sent == 0 and clip.queue_writes == 0
      end

      # order witness: the meeting-verb filter precedes the zero-custom filter
      both = %{ask: "book a meeting", custom_thing__c: "value"}
      assert {:error, order_clip} = admit(both)
      assert order_clip.clipped_at == :meeting_verb
    end

    test "red witness: custom RFP/schema asks clip zero_custom at W=0" do
      vectors = [
        {:private_schema_c_field, %{account_escalation__c: "1"}},
        {:private_schema_c_field, %{"nested" => %{"owner__c" => "x"}}},
        {{:custom_ask, "custom schema"}, %{"scope" => "please do custom schema work"}},
        {{:custom_ask, "rfp"}, %{"scope" => "fill out our RFP"}},
        {{:custom_ask, "questionnaire"}, %{"scope" => "complete this vendor questionnaire"}}
      ]

      for {detail, payload} <- vectors do
        assert {:error, clip} = admit(payload)
        assert clip.code == :zero_custom
        assert clip.clipped_at == :zero_custom
        assert clip.detail == detail
        assert clip.pages_sent == 0 and clip.queue_writes == 0
      end
    end

    test "red witness: horizon trap clips eta_min_bps >= 10000 or EBS < 4/4 at W=0" do
      assert {:error, eta_clip} = admit(@clean, eta_min_bps: 10_000)
      assert {eta_clip.code, eta_clip.clipped_at} == {:horizon_trap, :horizon_trap}
      assert eta_clip.detail == :capacity_or_stature_trapped

      assert {:error, over} = admit(@clean, eta_min_bps: 10_001)
      assert over.code == :horizon_trap

      assert {:error, ebs_clip} = admit(@clean, ebs_score: 3)
      assert {ebs_clip.code, ebs_clip.clipped_at} == {:horizon_trap, :horizon_trap}

      # boundary control already pinned in the positive: 9999 bps at 4/4 admits.
      # fail-closed: absent capacity or stature evidence is treated as trapped.
      assert {:error, absent} = admit(@clean, eta_min_bps: nil, ebs_score: nil)
      assert absent.code == :horizon_trap
    end

    test "red witness: non-zero (or absent) custody clips custody_breach at W=0" do
      assert {:error, clip} = admit(Map.put(@clean, :custody_balance_minor_units, 1))
      assert {clip.code, clip.clipped_at} == {:custody_breach, :custody_breach}
      assert clip.detail == :custody_balance_not_zero

      assert {:error, negative} = admit(Map.put(@clean, :custody_balance_minor_units, -250))
      assert negative.code == :custody_breach

      # fail-closed: an undeclared custody balance is never an admissible zero
      assert {:error, absent} = admit(Map.delete(@clean, :custody_balance_minor_units))
      assert absent.code == :custody_breach
    end

    test "red witness: truthy 2-hop LEI interlock clips bcr_e023 at W=0" do
      assert {:error, clip} = admit(@clean, interlock: true)
      assert {clip.code, clip.clipped_at, clip.detail} ==
               {:bcr_e023, :two_hop_lei_interlock, :two_hop_lei_interlock}

      assert {:error, truthy} = admit(@clean, interlock: 1)
      assert truthy.code == :bcr_e023

      # control: a falsy interlock admits
      assert {:ok, _} = admit(@clean, interlock: false)
    end

    test "red witness: any float anywhere in payload or opts refuses bcr_e012 ahead of every filter" do
      assert {:error, float_clip} = admit(Map.put(@clean, :intent, 1.5))
      assert {float_clip.code, float_clip.clipped_at, float_clip.detail} ==
               {:bcr_e012, :exact_integer_precision, :float_forbidden}

      assert {:error, opts_float} = admit(@clean, eta_min_bps: 6_900.5)
      assert opts_float.code == :bcr_e012

      # order witness: the precision law precedes even the prose filter
      assert {:error, raw} = Limiter.evaluate(1.5, @clean_opts)
      assert {raw.code, raw.clipped_at} == {:bcr_e012, :exact_integer_precision}
    end

    test "W=0 law holds on every refusal: zero pages, zero queue writes, canonical digest" do
      vectors = [
        admit("unsolicited prose"),
        admit(@clean, station_count: 2),
        admit(%{"plan" => "book a meeting"}),
        admit(%{"scope" => "custom schema migration"}),
        admit(@clean, eta_min_bps: 10_000),
        admit(Map.put(@clean, :custody_balance_minor_units, 5)),
        admit(@clean, interlock: true),
        admit(Map.put(@clean, :intent, 0.5))
      ]

      for {:error, clip} <- vectors do
        assert %{
                 code: code,
                 clipped_at: clipped_at,
                 pages_sent: 0,
                 queue_writes: 0,
                 payload_ni: payload_ni
               } = clip

        assert is_atom(code) and is_atom(clipped_at)
        assert String.starts_with?(payload_ni, "ni:///sha-512;")
        assert {:ok, <<_::size(512)>>} = DigestCanon.decode(payload_ni)
      end
    end
  end
end
