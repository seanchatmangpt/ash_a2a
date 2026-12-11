# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.C18 do
  @moduledoc """
  Court C18 data builders for the email surface: real RSA keys and real
  DKIM-signed messages, real briefs and reply tokens, and real `Plug.Test`
  connections into `AshA2A.Email.Plug`. No stand-in collaborators.
  """

  alias AshA2A.Email.Brief

  @now 1_800_000_000

  @doc "Fixed unix-seconds clock used for DKIM time checks."
  def now, do: @now

  def token_key, do: "court-18-email-token-key-0123456789ab"
  def previous_key, do: "court-18-previous-token-key-012345678"
  def bearer, do: "court-18-workspace-bearer-secret"
  def brief_id, do: "brief-1@a2a.local"

  # -- keys / DKIM ---------------------------------------------------------------

  @doc "Real RSA material: a signing key, an unrelated key and a 512-bit key."
  def keys do
    {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} =
      priv = :public_key.generate_key({:rsa, 2048, 65_537})

    other = :public_key.generate_key({:rsa, 2048, 65_537})

    {:RSAPrivateKey, _, wn, we, _, _, _, _, _, _, _} =
      weak = :public_key.generate_key({:rsa, 512, 65_537})

    %{
      priv: priv,
      p: spki_b64({:RSAPublicKey, n, e}),
      other: other,
      weak: weak,
      weak_p: spki_b64({:RSAPublicKey, wn, we})
    }
  end

  defp spki_b64(pub) do
    {:SubjectPublicKeyInfo, der, :not_encrypted} =
      :public_key.pem_entry_encode(:SubjectPublicKeyInfo, pub)

    Base.encode64(der)
  end

  def dkim_headers do
    [
      {"From", " Alice <alice@example.com>"},
      {"To", " bob@example.org"},
      {"Subject", " Hello   there"}
    ]
  end

  def dkim_body, do: "Approve 1.\r\n  trailing   spaces \r\n\r\n"

  defp resolver(p) do
    fn
      "example.com", "sel" -> {:ok, p}
      _, _ -> {:error, :nxdomain}
    end
  end

  defp base_opts(p), do: [key_resolver: resolver(p), now: fn -> @now end]

  defp canon_body(body) do
    lines =
      body
      |> String.split("\r\n")
      |> Enum.map(&(&1 |> String.replace(~r/[ \t]+/, " ") |> String.trim_trailing()))
      |> Enum.reverse()
      |> Enum.drop_while(&(&1 == ""))
      |> Enum.reverse()

    if lines == [], do: "", else: Enum.join(lines, "\r\n") <> "\r\n"
  end

  defp canon_hdr({n, v}),
    do: String.downcase(n) <> ":" <> (v |> String.replace(~r/[ \t]+/, " ") |> String.trim())

  @doc "Sign `headers` + `body` with an independent test-side signer; returns the raw message."
  def sign(headers, body, o) do
    priv = Keyword.fetch!(o, :priv)
    h = Keyword.get(o, :h, ["from", "to", "subject"])
    alg = Keyword.get(o, :alg, "rsa-sha256")
    canon = Keyword.get(o, :canon, "relaxed/relaxed")
    d = Keyword.get(o, :d, "example.com")
    s = Keyword.get(o, :s, "sel")
    extra = Keyword.get(o, :tags, "")
    bh = :crypto.hash(:sha256, canon_body(body)) |> Base.encode64()

    value =
      "v=1; a=#{alg}; c=#{canon}; d=#{d}; s=#{s}; h=#{Enum.join(h, ":")}; bh=#{bh};#{extra} b="

    signed =
      h
      |> Enum.map(fn name ->
        headers |> Enum.reverse() |> Enum.find(fn {n, _} -> String.downcase(n) == name end)
      end)
      |> Enum.reject(&is_nil/1)

    data = Enum.map_join(signed, &(canon_hdr(&1) <> "\r\n")) <> canon_hdr({"DKIM-Signature", value})
    sig = :public_key.sign(data, :sha256, priv) |> Base.encode64()

    folded =
      sig |> String.graphemes() |> Enum.chunk_every(60) |> Enum.map_join("\r\n\t", &Enum.join/1)

    all = [{"DKIM-Signature", " " <> value <> folded}] ++ headers
    Enum.map_join(all, &"#{elem(&1, 0)}:#{elem(&1, 1)}\r\n") <> "\r\n" <> body
  end

  @doc "Run `AshA2A.Email.Dkim.verify/2` on the named mutation of a signed message."
  def dkim_verify(name, k) do
    {raw, opts} = dkim_case(name, k)
    AshA2A.Email.Dkim.verify(raw, opts)
  end

  @doc "`{raw_message, verify_opts}` for a named vector."
  def dkim_case(name, k) do
    good = fn extra -> sign(dkim_headers(), dkim_body(), [priv: k.priv] ++ extra) end
    opts = base_opts(k.p)

    case name do
      :valid ->
        {good.([]), opts}

      :body_tamper ->
        {String.replace(good.([]), "Approve 1.", "Approve 9."), opts}

      :header_tamper ->
        {String.replace(good.([]), "Subject: Hello", "Subject: Goodbye"), opts}

      :wrong_key ->
        {sign(dkim_headers(), dkim_body(), priv: k.other), opts}

      :extra_from ->
        {String.replace(good.([]), "To:", "From: evil@example.com\r\nTo:", global: false), opts}

      :l_tag ->
        {good.(tags: " l=5;"), opts}

      :h_without_from ->
        {good.(h: ["to", "subject"]), opts}

      :no_signature ->
        {"From: a@example.com\r\nTo: b@example.org\r\n\r\nhi\r\n", opts}

      :bad_alg ->
        {good.(alg: "rsa-sha1"), opts}

      :bad_canon ->
        {good.(canon: "simple/simple"), opts}

      :dup_tag ->
        {good.(tags: " s=sel;"), opts}

      :empty_selector ->
        {String.replace(good.([]), "s=sel;", "s=;"), opts}

      :misaligned ->
        {good.(d: "evil.org"), opts}

      :expired ->
        {good.(tags: " x=#{@now - 10};"), opts}

      :future ->
        {good.(tags: " t=#{@now + 10_000};"), opts}

      :unknown_selector ->
        {good.(s: "nosel"), opts}

      :revoked ->
        {good.([]), Keyword.put(opts, :key_resolver, fn _, _ -> {:ok, ""} end)}

      :junk_key ->
        {good.([]), Keyword.put(opts, :key_resolver, fn _, _ -> {:ok, Base.encode64("junk")} end)}

      :weak_key ->
        {sign(dkim_headers(), dkim_body(), priv: k.weak), base_opts(k.weak_p)}
    end
  end

  # -- briefs / requests ---------------------------------------------------------

  def action(n, c) do
    %{
      n: n,
      summary: "Do #{n}",
      action: :create_note,
      args: %{"id" => n},
      graph_digest: "sha256:" <> String.duplicate(c, 64)
    }
  end

  def brief(overrides \\ %{}) do
    Map.merge(
      %{
        title: "Daily",
        date: "2026-12-11",
        sections: [%{heading: "Today", lines: ["one"]}],
        actions: [action(1, "a"), action(2, "b")]
      },
      overrides
    )
  end

  def digests(brief), do: Map.new(brief.actions, &{&1.n, &1.graph_digest})

  def token(brief, n), do: Brief.reply_token(brief, n, key: token_key())

  @doc "Webhook map shaped like a provider delivery of a reply to `brief`."
  def request(brief, text, overrides \\ %{}) do
    tokens =
      Map.new(brief.actions, fn a -> {Integer.to_string(a.n), token(brief, a.n)} end)

    Map.merge(
      %{
        "from" => "Vito <vito@example.com>",
        "to" => "brief@a2a.local",
        "subject" => "Re: brief",
        "text" => text,
        "message_id" => "<m1@example.com>",
        "in_reply_to" => "<#{brief_id()}>",
        "auth_results" => %{"dkim" => "pass", "spf" => "pass", "dmarc" => "pass"},
        "reply_tokens" => tokens
      },
      overrides
    )
  end

  @doc "Real plug options: workspace webhook, real ledger, in-process brief store."
  def plug_opts(ledger, brief) do
    lookup_id = brief_id()

    [
      webhook: {:workspace, token: bearer()},
      token_ledger: ledger,
      token_key: token_key(),
      policy: %{allowlist: %{"vito@example.com" => "principal:vito"}},
      brief_lookup: fn
        ^lookup_id -> {:ok, brief, digests(brief)}
        _ -> :error
      end,
      dispatch: fn _principal, action -> {:ok, %{id: "rcpt-#{action.n}"}} end
    ]
  end

  @doc "POST `body` through the real plug; returns `{status, decoded_json_body}`."
  def post(body, opts, bearer_token \\ nil) do
    bearer_token = bearer_token || bearer()

    conn =
      :post
      |> Plug.Test.conn("/v1/email:ingest", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer_token)

    conn = AshA2A.Email.Plug.call(conn, AshA2A.Email.Plug.init(opts))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  @doc "A structurally valid SNS envelope."
  def ses_message do
    %{
      "Type" => "Notification",
      "MessageId" => "m-1",
      "TopicArn" => "arn:aws:sns:us-east-1:123456789012:inbound",
      "Timestamp" => "2026-12-11T00:00:00Z",
      "Signature" => Base.encode64("signature"),
      "SignatureVersion" => "1",
      "SigningCertURL" => "https://sns.us-east-1.amazonaws.com/cert.pem"
    }
  end
end
