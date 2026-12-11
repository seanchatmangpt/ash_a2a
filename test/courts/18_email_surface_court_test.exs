# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.EmailSurfaceCourtTest do
  @moduledoc """
  Court 18: the email gateway surface (`AshA2A.Email.*`).

  Harvested from the retired black-box email tests. Real RSA keys and real signed
  messages drive `Dkim`; real `Plug.Test` connections drive `Email.Plug` against a real
  `TokenLedger` process; `Sender.Spool` writes real files. Every refusal vector asserts
  the concrete token AND that no state changed (tokens unconsumed, no spool file).

  Skipped on purpose: `nxdomain` (a resolver-side value, surfaced as `key_unavailable`),
  `stale_generation` / `stale_graph_identity` / `unknown_dispatch_kind` / `refused` / `x`
  (not emitted by any `AshA2A.Email` module), the SMTP sender (optional gen_smtp dep),
  `TokenLedgerStore` (needs a live EKV instance), and the "no configured key" branch of
  `email_token_key_missing` (config/test.exs sets the key; an unset key would need
  `Application.put_env`, banned here) -- that token is covered via a non-binary `:key`.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Courts.Fixtures.C18, as: Fx
  alias AshA2A.Email.{Brief, Inbound, KernelEntry, ReplyIntent, Sender, TokenLedger, Webhook}

  setup_all do
    {:ok, keys: Fx.keys()}
  end

  # -- Dkim ---------------------------------------------------------------------

  @dkim_vectors [
    valid: :ok,
    body_tamper: {:error, :body_hash_mismatch},
    header_tamper: {:error, :bad_signature},
    wrong_key: {:error, :bad_signature},
    extra_from: {:error, :multiple_from},
    l_tag: {:error, :body_length_limit},
    h_without_from: {:error, :from_not_signed},
    no_signature: {:error, :no_signature},
    bad_alg: {:error, :unsupported_algorithm},
    bad_canon: {:error, :unsupported_canonicalization},
    dup_tag: {:error, :duplicate_tag},
    empty_selector: {:error, :malformed_signature},
    misaligned: {:error, :from_misaligned},
    expired: {:error, :expired},
    future: {:error, :future_timestamp},
    unknown_selector: {:error, :key_unavailable},
    revoked: {:error, :key_revoked},
    junk_key: {:error, :bad_key},
    weak_key: {:error, :weak_key}
  ]

  test "Dkim refusal table: every vector yields its concrete token", %{keys: keys} do
    for {name, expected} <- @dkim_vectors do
      assert Fx.dkim_verify(name, keys) == expected, "dkim vector #{name}"
    end
  end

  test "Dkim.verifier/1 is true only for a verifying message, over raw, map and SNS shapes",
       %{keys: keys} do
    {good, opts} = Fx.dkim_case(:valid, keys)
    {bad, _} = Fx.dkim_case(:body_tamper, keys)
    verifier = AshA2A.Email.Dkim.verifier(opts)

    assert verifier.(good) == true
    assert verifier.(%{"content" => good}) == true
    assert verifier.(%{"Message" => Jason.encode!(%{"content" => good})}) == true
    assert verifier.(bad) == false
    assert verifier.(%{"Message" => "not json"}) == false
    assert verifier.(42) == false
  end

  test "Dkim.verify of a non-binary is refused as malformed_message" do
    assert {:error, :malformed_message} = AshA2A.Email.Dkim.verify(42, [])
  end

  # -- Webhook ------------------------------------------------------------------

  test "Webhook provider authentication table" do
    secret = "0123456789abcdef-secret"
    ses = Fx.ses_message()
    arn = ses["TopicArn"]

    vectors = [
      {"sendgrid header ok", Webhook.verify(:sendgrid, [{"X-Webhook-Secret", secret}], secret: secret),
       :ok},
      {"sendgrid basic ok",
       Webhook.verify(:sendgrid, [{"authorization", "Basic " <> Base.encode64("u:" <> secret)}],
         secret: secret
       ), :ok},
      {"sendgrid wrong", Webhook.verify(:sendgrid, [{"x-webhook-secret", "nope"}], secret: secret),
       {:error, :unauthorized}},
      {"sendgrid absent", Webhook.verify(:sendgrid, [], secret: secret), {:error, :unauthorized}},
      {"sendgrid unconfigured", Webhook.verify(:sendgrid, [{"x-webhook-secret", "short"}], secret: "short"),
       {:error, :not_configured}},
      {"workspace ok", Webhook.verify(:workspace, %{"authorization" => "Bearer " <> secret}, token: secret),
       :ok},
      {"workspace wrong", Webhook.verify(:workspace, %{"authorization" => "Bearer x"}, token: secret),
       {:error, :unauthorized}},
      {"workspace not bearer", Webhook.verify(:workspace, %{"authorization" => secret}, token: secret),
       {:error, :unauthorized}},
      {"workspace unconfigured", Webhook.verify(:workspace, [], []), {:error, :not_configured}},
      {"unknown provider", Webhook.verify(:mailgun, [], secret: secret), {:error, :unknown_provider}},
      {"ses not json", Webhook.verify(:ses, "{", []), {:error, :malformed}},
      {"ses missing field", Webhook.verify(:ses, Map.delete(ses, "Type"), structure_only: true),
       {:error, :malformed}},
      {"ses bad version",
       Webhook.verify(:ses, Map.put(ses, "SignatureVersion", "9"), structure_only: true),
       {:error, :bad_signature_version}},
      {"ses bad cert host",
       Webhook.verify(:ses, Map.put(ses, "SigningCertURL", "https://evil.example.com/c.pem"),
         structure_only: true
       ), {:error, :bad_cert_url}},
      {"ses http cert",
       Webhook.verify(
         :ses,
         Map.put(ses, "SigningCertURL", "http://sns.us-east-1.amazonaws.com/c.pem"),
         structure_only: true
       ), {:error, :bad_cert_url}},
      {"ses topic mismatch",
       Webhook.verify(:ses, ses, structure_only: true, topic_arn: "arn:other"),
       {:error, :topic_mismatch}},
      {"ses unverified", Webhook.verify(:ses, ses, []), {:error, :signature_unverified}},
      {"ses structure only", Webhook.verify(:ses, ses, structure_only: true, topic_arn: arn), :ok},
      {"ses verifier false", Webhook.verify(:ses, ses, signature_verifier: fn _ -> false end),
       {:error, :bad_signature}},
      {"ses verifier raises",
       Webhook.verify(:ses, ses, signature_verifier: fn _ -> raise "boom" end),
       {:error, :bad_signature}},
      {"ses verifier true", Webhook.verify(:ses, ses, signature_verifier: fn _ -> true end), :ok}
    ]

    for {label, actual, expected} <- vectors do
      assert actual == expected, "webhook vector #{label}"
    end
  end

  # -- Brief --------------------------------------------------------------------

  test "Brief reply tokens: bind to brief, action and key; refusals are typed" do
    brief = Fx.brief()
    key = Fx.token_key()
    token = Brief.reply_token(brief, 1, key: key)

    assert byte_size(token) == 49
    assert Brief.reply_token(brief, 1, key: key) == token
    assert Brief.verify_reply_token(brief, 1, token, key: key) == :ok
    assert Brief.verify_reply_token(brief, 1, " " <> token <> "\n", key: key) == :ok

    other_digest = Fx.brief(%{actions: [Fx.action(1, "c"), Fx.action(2, "b")]})
    other_key = String.duplicate("k", 40)
    flipped = String.replace_suffix(token, String.last(token), flip(String.last(token)))

    assert Brief.verify_reply_token(brief, 99, token, key: key) == {:error, :unknown_action}
    assert Brief.verify_reply_token(brief, 2, token, key: key) == {:error, :bad_token}
    assert Brief.verify_reply_token(other_digest, 1, token, key: key) == {:error, :bad_token}
    assert Brief.verify_reply_token(brief, 1, flipped, key: key) == {:error, :bad_token}
    assert Brief.verify_reply_token(brief, 1, "short", key: key) == {:error, :bad_token}
    assert Brief.verify_reply_token(brief, 1, 42, key: key) == {:error, :bad_token}
    assert Brief.verify_reply_token(brief, 1, token, key: other_key) == {:error, :bad_token}

    approver_bound = Fx.brief(%{approver: "principal:b"})
    assert Brief.verify_reply_token(approver_bound, 1, token, key: key) == {:error, :bad_token}
  end

  test "Brief token expiry, key rotation and key refusals" do
    key = Fx.token_key()
    old = Fx.previous_key()
    expiring = Fx.brief(%{expires_at: 1_800_000_000})
    token = Brief.reply_token(expiring, 1, key: key)

    assert Brief.verify_reply_token(expiring, 1, token, key: key, now: 1_800_000_000) == :ok

    assert Brief.verify_reply_token(expiring, 1, token, key: key, now: 1_800_000_001) ==
             {:error, :expired_token}

    legacy = Brief.reply_token(Fx.brief(), 1, key: old)
    assert Brief.verify_reply_token(Fx.brief(), 1, legacy, key: key, previous_key: old) == :ok
    assert Brief.verify_reply_token(Fx.brief(), 1, legacy, key: key) == {:error, :bad_token}

    assert Brief.keyring(key: "short") == {:error, :email_token_key_too_short}
    assert Brief.keyring(key: key, previous_key: "short") == {:error, :email_token_key_too_short}
    assert Brief.keyring(key: 12_345) == {:error, :email_token_key_missing}
    assert Brief.keyring(key: "") == {:error, :email_token_key_missing}
    assert Brief.keyring(key: key, previous_key: old) == {:ok, [key, old]}

    assert Brief.verify_reply_token(Fx.brief(), 1, token, key: "short") ==
             {:error, :email_token_key_too_short}

    assert_raise Brief.TokenKeyError, fn -> Brief.reply_token(Fx.brief(), 1, key: "short") end
  end

  test "Brief.render is deterministic, embeds the same tokens, and refuses a bad digest" do
    brief = Fx.brief()
    key = Fx.token_key()
    a = Brief.render(brief, key: key)

    assert a == Brief.render(brief, key: key)
    assert {"A2A-Action-1", Brief.reply_token(brief, 1, key: key)} in a.headers
    assert a.subject == "[A2A Brief] Daily - 2026-12-11"

    bad = Fx.brief(%{actions: [%{Fx.action(1, "a") | graph_digest: "sha256:XYZ"}]})
    assert_raise ArgumentError, fn -> Brief.render(bad, key: key) end
  end

  # -- Inbound ------------------------------------------------------------------

  test "Inbound parse and verify_sender: fail closed, identity only" do
    assert Inbound.parse(%{}) == {:error, :missing_from}
    assert Inbound.parse(42) == {:error, :unsupported_input}
    assert Inbound.parse("Subject: no sender\n\nhi") == {:error, :missing_from}

    policy = %{allowlist: %{"vito@example.com" => "principal:vito"}}
    pass = %{"dkim" => "pass", "spf" => "pass", "dmarc" => "pass"}
    base = %{"from" => "Vito <VITO@example.com>", "text" => "approve 1"}

    {:ok, good} = Inbound.parse(Map.put(base, "auth_results", pass))
    assert good.from == "vito@example.com"

    assert {:ok, %{id: "principal:vito", authority: :none, authenticated_via: :email}} =
             Inbound.verify_sender(good, policy)

    {:ok, unsigned} = Inbound.parse(base)
    assert Inbound.verify_sender(unsigned, policy) == {:error, :unsigned}

    {:ok, dmarc} = Inbound.parse(Map.put(base, "auth_results", %{pass | "dmarc" => "fail"}))
    assert Inbound.verify_sender(dmarc, policy) == {:error, :dmarc_fail}

    {:ok, stranger} =
      Inbound.parse(%{base | "from" => "mallory@example.com"} |> Map.put("auth_results", pass))

    assert Inbound.verify_sender(stranger, policy) == {:error, :sender_not_allowlisted}
  end

  test "Inbound parses a raw RFC 5322 message and strips quoted reply text" do
    raw =
      "From: Vito <vito@example.com>\r\nTo: brief@a2a.local\r\nSubject: Re: brief\r\n" <>
        "In-Reply-To: <brief-1@a2a.local>\r\nMessage-ID: <m9@example.com>\r\n" <>
        "Authentication-Results: mx; dkim=pass; spf=pass; dmarc=pass\r\n\r\n" <>
        "approve 1\r\n\r\nOn Mon, Dec 7, 2026 at 9:00 AM Bot <b@a2a.local> wrote:\r\n> old text\r\n"

    {:ok, inbound} = Inbound.parse(raw)

    assert inbound.in_reply_to == "brief-1@a2a.local"
    assert inbound.message_id == "m9@example.com"
    assert inbound.auth_results == %{dkim: :pass, spf: :pass, dmarc: :pass}
    assert Inbound.reply_text(inbound) == "approve 1"
  end

  # -- ReplyIntent --------------------------------------------------------------

  test "ReplyIntent: fail-closed decisions and refusals" do
    assert {:ok, [%{n: 1, decision: :approve}, %{n: 2, decision: :unknown}, %{n: 3, decision: :hold}]} =
             ReplyIntent.parse("approve 1, hold 3", [1, 2, 3])

    assert {:ok,
            [
              %{n: 1, decision: :approve},
              %{n: 2, decision: :unknown},
              %{n: 3, decision: :approve}
            ] = entries} = ReplyIntent.parse("approve all except 2", [1, 2, 3])

    actions = [%{n: 1}, %{n: 2}, %{n: 3}, [n: 4], %{summary: "no n"}]
    assert ReplyIntent.resolve(entries, actions) == [%{n: 1}, %{n: 3}]

    assert ReplyIntent.parse("thanks!", [1, 2]) == {:error, :no_decisions}
    assert ReplyIntent.parse("approve 9", [1, 2]) == {:error, :ambiguous}
    assert ReplyIntent.parse("approve 1. reject 1", [1, 2]) == {:error, :ambiguous}
    assert ReplyIntent.parse("approve 1-999999999999", [1, 2]) == {:error, :ambiguous}
    assert ReplyIntent.parse(:nope, [1]) == {:error, :no_decisions}
  end

  # -- KernelEntry --------------------------------------------------------------

  test "KernelEntry refuses before any command is built" do
    assert {:error, %{code: :email_no_live_grant}} = KernelEntry.run("any_skill", %{}, __MODULE__, %{})
    assert {:error, %{code: :capability_not_found}} = KernelEntry.run(:not_a_binary, %{}, __MODULE__, "p")
  end

  # -- TokenLedger --------------------------------------------------------------

  test "TokenLedger: single use, exact replay, atomic reservation, capacity" do
    {:ok, l} = TokenLedger.start_link([])

    assert TokenLedger.reserve(l, "b", [{1, "t1"}], "m1") == :ok
    assert TokenLedger.reserve(l, "b", [{1, "t1"}], "m2") == {:error, :already_consumed}
    assert TokenLedger.reserve(l, "b", [{1, "t1"}], nil) == {:error, :already_consumed}
    assert TokenLedger.reserve(l, "b", [{1, "t1"}], "m1") == {:replay, nil}

    :ok = TokenLedger.record_result(l, "b", "m1", %{"results" => []})
    assert TokenLedger.reserve(l, "b", [{1, "t1"}], "m1") == {:replay, %{"results" => []}}

    # partial overlap is refused and consumes nothing new
    assert TokenLedger.reserve(l, "b", [{1, "t1"}, {2, "t2"}], "m1") == {:error, :already_consumed}
    assert TokenLedger.reserve(l, "b", [{2, "t2"}], "m3") == :ok

    {:ok, small} = TokenLedger.start_link(max_entries: 1)
    assert TokenLedger.reserve(small, "b", [{1, "a"}, {2, "b"}], "m") == {:error, :ledger_full}
    assert TokenLedger.reserve(small, "b", [{1, "a"}], "m") == :ok
  end

  test "TokenLedger rate limit slides with the clock" do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000)
    {:ok, l} = TokenLedger.start_link(now: fn -> :atomics.get(clock, 1) end)

    assert TokenLedger.rate_check(l, "s@x", 2, 100) == :ok
    assert TokenLedger.rate_check(l, "s@x", 2, 100) == :ok
    assert TokenLedger.rate_check(l, "s@x", 2, 100) == {:error, :rate_limited}
    assert TokenLedger.rate_check(l, "other@x", 2, 100) == :ok

    :atomics.put(clock, 1, 1_200)
    assert TokenLedger.rate_check(l, "s@x", 2, 100) == :ok
  end

  # -- Sender / Spool -----------------------------------------------------------

  test "Sender.deliver through Spool writes one file; invalid messages write nothing" do
    dir = Path.join(System.tmp_dir!(), "c18-spool-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    msg = %{to: "a@example.com", from: "b@example.com", subject: "hi", body: "text"}
    spool = AshA2A.Email.Sender.Spool

    refused = [
      {%{msg | subject: "hi\r\nBcc: x@example.com"}, {:invalid_message, :subject}},
      {%{msg | to: "a@example.com\n"}, {:invalid_message, :to}},
      {%{msg | body: ""}, {:invalid_message, :body}},
      {Map.delete(msg, :from), {:invalid_message, :from}},
      {Map.put(msg, :headers, %{"From" => "forged@example.com"}), {:invalid_message, :headers}},
      {Map.put(msg, :headers, %{"X-Ok" => "a\r\nBcc: x"}), {:invalid_message, :headers}},
      {"not a map", {:invalid_message, :message}}
    ]

    for {bad, reason} <- refused do
      assert Sender.deliver(spool, bad, spool_dir: dir) == {:error, reason}, inspect(reason)
    end

    assert Path.wildcard(Path.join(dir, "*.eml")) == []

    assert {:ok, %{path: path}} = Sender.deliver(spool, msg, spool_dir: dir)
    assert Path.wildcard(Path.join(dir, "*.eml")) == [path]
    content = File.read!(path)
    assert content =~ "Subject: hi\r\n"
    assert content =~ "To: a@example.com\r\n"
    assert String.ends_with?(content, "\r\n\r\ntext")
  end

  # -- Plug ---------------------------------------------------------------------

  describe "Email.Plug over real connections" do
    setup do
      {:ok, ledger} = TokenLedger.start_link([])
      {:ok, ledger: ledger, brief: Fx.brief()}
    end

    defp unconsumed?(ledger, brief, n),
      do: TokenLedger.reserve(ledger, Fx.brief_id(), [{n, Fx.token(brief, n)}], "probe") == :ok

    test "approved action dispatches once; replay is idempotent; token reuse is 409",
         %{ledger: ledger, brief: brief} do
      opts = Fx.plug_opts(ledger, brief)
      body = Fx.request(brief, "approve 1")

      assert {200, %{"results" => [%{"action" => 1, "standing" => "dispatched", "receipt" => "rcpt-1"}]}} =
               Fx.post(body, opts)

      assert {200, %{"replayed" => true, "results" => [%{"action" => 1}]}} = Fx.post(body, opts)

      other_message = Fx.request(brief, "approve 1", %{"message_id" => "<m2@example.com>"})
      assert {409, %{"error" => "already_consumed"}} = Fx.post(other_message, opts)

      assert unconsumed?(ledger, brief, 2)
    end

    test "RED WITNESS: one flipped token character turns 200 into 403 and consumes nothing",
         %{ledger: ledger, brief: brief} do
      opts = Fx.plug_opts(ledger, brief)
      good = Fx.request(brief, "approve 1")
      genuine = good["reply_tokens"]["1"]
      forged = String.slice(genuine, 0, 48) <> flip(String.last(genuine))

      assert {403, %{"error" => "invalid_reply_token"}} =
               Fx.post(%{good | "reply_tokens" => %{"1" => forged}}, opts)

      assert unconsumed?(ledger, brief, 1)
      {:ok, fresh} = TokenLedger.start_link([])
      assert {200, %{"results" => [%{"standing" => "dispatched"}]}} = Fx.post(good, Fx.plug_opts(fresh, brief))
    end

    test "configuration refusals are 503 and unauthenticated callers are 401",
         %{ledger: ledger, brief: brief} do
      opts = Fx.plug_opts(ledger, brief)
      body = Fx.request(brief, "approve 1")

      assert {503, %{"error" => "webhook_auth_unconfigured"}} =
               Fx.post(body, Keyword.delete(opts, :webhook))

      assert {503, %{"error" => "replay_protection_unconfigured"}} =
               Fx.post(body, Keyword.delete(opts, :token_ledger))

      assert {503, %{"error" => "email_token_key_too_short"}} =
               Fx.post(body, Keyword.put(opts, :token_key, "short"))

      assert {503, %{"error" => "email_token_key_missing"}} =
               Fx.post(body, Keyword.put(opts, :token_key, 12_345))

      assert {401, %{"error" => "webhook_unauthorized"}} = Fx.post(body, opts, "wrong-bearer-secret-xx")

      assert {401, %{"error" => "webhook_unauthorized"}} =
               Fx.post(body, Keyword.put(opts, :webhook, {:workspace, token: "short"}))

      assert unconsumed?(ledger, brief, 1)
    end

    test "sender authentication refusals are 401 with the verdict token",
         %{ledger: ledger, brief: brief} do
      opts = Fx.plug_opts(ledger, brief)
      pass = %{"dkim" => "pass", "spf" => "pass", "dmarc" => "pass"}

      vectors = [
        {%{"auth_results" => %{}}, "unsigned"},
        {%{"auth_results" => %{pass | "dmarc" => "fail"}}, "dmarc_fail"},
        {%{"from" => "mallory@example.com"}, "sender_not_allowlisted"}
      ]

      for {override, token} <- vectors do
        assert {401, %{"error" => ^token}} = Fx.post(Fx.request(brief, "approve 1", override), opts)
      end

      assert {400, %{"error" => "missing_from"}} =
               Fx.post(Map.delete(Fx.request(brief, "approve 1"), "from"), opts)

      assert unconsumed?(ledger, brief, 1)
    end

    test "intent, lookup and approver refusals", %{ledger: ledger, brief: brief} do
      opts = Fx.plug_opts(ledger, brief)

      assert {422, %{"error" => "no_decisions"}} = Fx.post(Fx.request(brief, "thanks!"), opts)
      assert {422, %{"error" => "ambiguous"}} = Fx.post(Fx.request(brief, "approve 9"), opts)

      assert {400, %{"error" => "missing_in_reply_to"}} =
               Fx.post(Map.delete(Fx.request(brief, "approve 1"), "in_reply_to"), opts)

      assert {404, %{"error" => "brief_not_found"}} =
               Fx.post(Fx.request(brief, "approve 1", %{"in_reply_to" => "<nope@a2a.local>"}), opts)

      bound = Fx.brief(%{approver: "principal:someone-else"})

      assert {403, %{"error" => "approver_mismatch"}} =
               Fx.post(Fx.request(bound, "approve 1"), Fx.plug_opts(ledger, bound))

      assert unconsumed?(ledger, brief, 1)
    end

    test "expired token is 403; stale graph digest is 409 with nothing consumed",
         %{ledger: ledger, brief: brief} do
      expired = Fx.brief(%{expires_at: 1})

      assert {403, %{"error" => "reply_token_expired"}} =
               Fx.post(Fx.request(expired, "approve 1"), Fx.plug_opts(ledger, expired))

      stale_opts =
        Keyword.put(Fx.plug_opts(ledger, brief), :brief_lookup, fn _ ->
          {:ok, brief, %{1 => "sha256:" <> String.duplicate("f", 64), 2 => "x"}}
        end)

      assert {409, %{"error" => "stale_graph_digest"}} =
               Fx.post(Fx.request(brief, "approve 1"), stale_opts)

      assert unconsumed?(ledger, brief, 1)
    end

    test "per-sender rate limit is 429 and the limited request consumes nothing",
         %{ledger: ledger, brief: brief} do
      opts = Keyword.put(Fx.plug_opts(ledger, brief), :rate_limit, {1, 60_000})

      assert {200, _} = Fx.post(Fx.request(brief, "approve 1"), opts)

      second = Fx.request(brief, "approve 2", %{"message_id" => "<m2@example.com>"})
      assert {429, %{"error" => "rate_limited"}} = Fx.post(second, opts)
      assert unconsumed?(ledger, brief, 2)
    end

    test "an unresolvable action is recorded refused, never dispatched",
         %{ledger: ledger, brief: brief} do
      opts = Keyword.delete(Fx.plug_opts(ledger, brief), :dispatch)

      assert {200, %{"results" => [%{"action" => 1, "standing" => "refused", "reason" => "unresolvable"}]}} =
               Fx.post(Fx.request(brief, "approve 1"), opts)
    end

    test "hold is reported held without dispatch", %{ledger: ledger, brief: brief} do
      assert {200, %{"results" => [%{"action" => 2, "standing" => "held"}]}} =
               Fx.post(Fx.request(brief, "hold 2"), Fx.plug_opts(ledger, brief))

      assert unconsumed?(ledger, brief, 2)
    end

    test "a dead ledger is 503 ledger_unavailable, not a crash", %{brief: brief} do
      {:ok, dead} = TokenLedger.start_link([])
      :ok = GenServer.stop(dead)

      assert {503, %{"error" => "ledger_unavailable"}} =
               Fx.post(Fx.request(brief, "approve 1"), Fx.plug_opts(dead, brief))
    end
  end

  defp flip("A"), do: "B"
  defp flip(_), do: "A"
end
