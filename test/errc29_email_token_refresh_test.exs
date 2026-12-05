defmodule AshA2A.Errc29EmailTokenRefreshTest do
  @moduledoc """
  Real Plug + real Brief/Inbound/ReplyIntent + real TokenLedger process, exercising the
  `:token_refresh` option of `AshA2A.Email.Plug` on a genuinely expired reply token
  (brief `expires_at` in the past of the plug's `:now`).

  Named exception: dispatch and the refresh function are hand-written fakes recording into
  an Agent (governed agent is infeasible in-process); assertions are on final recorded state.

  Reachability finding pinned here: the retry re-verifies against the SAME brief and the
  SAME `:now`, and token expiry is bound into the MAC via the brief's `expires_at`, so a
  refreshed token for an expired brief is expired again. The plug therefore answers 403
  `reply_token_expired` after exactly one refresh; the success branch (`{:ok, body}` after
  retry) cannot be reached through this public surface with an expired brief.

  Second finding pinned: a raising refresh fn is normalised to `{:error, :token_refresh_raised}`
  inside `refresh_and_retry/5`, but the `case` has no clause for it, so the wire refusal is
  `token_refresh_failed`.
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias AshA2A.Email.{Brief, TokenLedger}
  alias AshA2A.Email.Plug, as: EmailPlug

  @digest "sha256:" <> String.duplicate("a", 64)
  @sender "approver@example.test"
  @expires_at 1_000
  @now 2_000

  setup do
    {:ok, rec} = Agent.start_link(fn -> [] end)
    {:ok, refreshes} = Agent.start_link(fn -> [] end)
    {:ok, ledger} = TokenLedger.start_link([])
    {:ok, rec: rec, refreshes: refreshes, ledger: ledger}
  end

  defp brief(extra \\ %{}) do
    Map.merge(
      %{
        title: "Daily",
        date: "2026-11-13",
        sections: [],
        expires_at: @expires_at,
        actions: [
          %{n: 1, summary: "Deploy A", action: :deploy, args: %{}, graph_digest: @digest}
        ]
      },
      extra
    )
  end

  defp bare(id), do: id |> String.trim_leading("<") |> String.trim_trailing(">")

  defp opts(rec, ledger, over) do
    b = brief()
    mid = bare(Brief.render(b).message_id)

    base = [
      policy: %{allowlist: %{@sender => "principal:approver"}},
      webhook: :trusted_ingress,
      brief_lookup: fn
        ^mid -> {:ok, b, %{1 => @digest}}
        _ -> :error
      end,
      dispatch: fn principal, action ->
        Agent.update(rec, &(&1 ++ [{principal, action.n}]))
        {:ok, :done}
      end,
      token_ledger: ledger,
      now: @now
    ]

    EmailPlug.init(Keyword.merge(base, over))
  end

  defp req(message_id \\ "m-1") do
    b = brief()

    conn(:post, "/v1/email:ingest", %{
      "from" => @sender,
      "in_reply_to" => bare(Brief.render(b).message_id),
      "text" => "Approve 1.",
      "subject" => "Re: brief",
      "message_id" => message_id,
      "auth_results" => %{"dkim" => "pass", "spf" => "pass", "dmarc" => "pass"},
      "reply_tokens" => %{"1" => Brief.reply_token(b, 1)}
    })
  end

  defp refresher(refreshes, result) do
    fn _brief, approved ->
      Agent.update(refreshes, &(&1 ++ [Enum.map(approved, fn a -> a.n end)]))
      result.(approved)
    end
  end

  defp error_of(conn), do: Jason.decode!(conn.resp_body)["error"]
  defp dispatched(rec), do: Agent.get(rec, & &1)
  defp refresh_log(refreshes), do: Agent.get(refreshes, & &1)

  test "without :token_refresh an expired token is 403 reply_token_expired", ctx do
    conn = EmailPlug.call(req(), opts(ctx.rec, ctx.ledger, []))

    assert conn.status == 403
    assert error_of(conn) == "reply_token_expired"
    assert dispatched(ctx.rec) == []
  end

  test "refresh returning a fresh token map for an expired brief: one refresh, still 403 expired, no dispatch",
       ctx do
    fresh = fn _approved -> {:ok, %{"1" => Brief.reply_token(brief(), 1)}} end
    o = opts(ctx.rec, ctx.ledger, token_refresh: refresher(ctx.refreshes, fresh))

    conn = EmailPlug.call(req(), o)

    assert conn.status == 403
    assert error_of(conn) == "reply_token_expired"
    assert dispatched(ctx.rec) == []
    # Bounded: exactly one refresh, never a second.
    assert refresh_log(ctx.refreshes) == [[1]]
  end

  test "refresh error is 403 token_refresh_failed, no dispatch, one refresh", ctx do
    o =
      opts(ctx.rec, ctx.ledger,
        token_refresh: refresher(ctx.refreshes, fn _ -> {:error, :upstream_down} end)
      )

    conn = EmailPlug.call(req(), o)

    assert conn.status == 403
    assert error_of(conn) == "token_refresh_failed"
    assert dispatched(ctx.rec) == []
    assert refresh_log(ctx.refreshes) == [[1]]
  end

  test "refresh returning a non-map is 403 token_refresh_invalid, no dispatch, one refresh",
       ctx do
    o =
      opts(ctx.rec, ctx.ledger,
        token_refresh: refresher(ctx.refreshes, fn _ -> {:ok, "not-a-map"} end)
      )

    conn = EmailPlug.call(req(), o)

    assert conn.status == 403
    assert error_of(conn) == "token_refresh_invalid"
    assert dispatched(ctx.rec) == []
    assert refresh_log(ctx.refreshes) == [[1]]
  end

  test "raising refresh fn is a typed 403 (wire code token_refresh_failed), never a 500",
       ctx do
    o =
      opts(ctx.rec, ctx.ledger, token_refresh: refresher(ctx.refreshes, fn _ -> raise "boom" end))

    conn = EmailPlug.call(req(), o)

    assert conn.status == 403
    # Internal tag is :token_refresh_raised; the plug's case maps it to the generic failure.
    assert error_of(conn) in ["token_refresh_raised", "token_refresh_failed"]
    assert error_of(conn) == "token_refresh_failed"
    assert dispatched(ctx.rec) == []
    assert refresh_log(ctx.refreshes) == [[1]]
  end

  test "a throwing refresh fn is also a typed 403", ctx do
    o =
      opts(ctx.rec, ctx.ledger, token_refresh: refresher(ctx.refreshes, fn _ -> throw(:nope) end))

    conn = EmailPlug.call(req(), o)

    assert conn.status == 403
    assert error_of(conn) == "token_refresh_failed"
    assert dispatched(ctx.rec) == []
  end

  test "refresh is not invoked for a valid (unexpired) token and dispatch happens once", ctx do
    live = brief(%{expires_at: @now + 10_000})
    mid = bare(Brief.render(live).message_id)

    o =
      opts(ctx.rec, ctx.ledger,
        brief_lookup: fn ^mid -> {:ok, live, %{1 => @digest}} end,
        token_refresh: refresher(ctx.refreshes, fn _ -> {:error, :must_not_run} end)
      )

    request =
      conn(:post, "/v1/email:ingest", %{
        "from" => @sender,
        "in_reply_to" => mid,
        "text" => "Approve 1.",
        "subject" => "Re: brief",
        "message_id" => "m-live",
        "auth_results" => %{"dkim" => "pass", "spf" => "pass", "dmarc" => "pass"},
        "reply_tokens" => %{"1" => Brief.reply_token(live, 1)}
      })

    conn = EmailPlug.call(request, o)

    assert conn.status == 200
    assert Enum.map(dispatched(ctx.rec), &elem(&1, 1)) == [1]
    assert refresh_log(ctx.refreshes) == []
  end

  test "a bad (non-expired-class) token is invalid_reply_token and never triggers refresh",
       ctx do
    o =
      opts(ctx.rec, ctx.ledger,
        token_refresh: refresher(ctx.refreshes, fn _ -> {:error, :must_not_run} end)
      )

    params = Map.put(req().body_params, "reply_tokens", %{"1" => "0000000000000000"})
    conn = EmailPlug.call(conn(:post, "/v1/email:ingest", params), o)

    assert conn.status == 403
    assert error_of(conn) == "invalid_reply_token"
    assert refresh_log(ctx.refreshes) == []
    assert dispatched(ctx.rec) == []
  end
end
