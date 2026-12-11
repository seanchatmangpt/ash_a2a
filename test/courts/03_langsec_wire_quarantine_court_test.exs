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
    agent = :"c03_wire_quarantine_#{System.unique_integer([:positive])}"
    start_supervised!({CourtAgent, name: agent})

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
    name = :"c03_registry_#{System.unique_integer([:positive])}"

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
    name = :"c03_registry_#{System.unique_integer([:positive])}"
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
end
