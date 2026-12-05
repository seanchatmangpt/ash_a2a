defmodule AshA2A.Errc24EmailLedgerTest do
  @moduledoc """
  ERRC24: email ledger bounds and plug failure mapping.

  Real `TokenLedger`, real `TokenLedgerStore` over real EKV, real `Email.Plug` via Plug.Test.
  Named exceptions: `FailingLedger` is a hand-written GenServer speaking the ledger protocol
  (a real implementation whose result write fails), and reply_sender is a hand-written function.
  The store write failure is produced for real by making the result key CAS-managed in EKV,
  after which a plain put is refused.
  """
  use ExUnit.Case, async: false
  @moduletag :serial

  import Plug.Test

  alias AshA2A.Email.{Brief, TokenLedger, TokenLedgerStore}
  alias AshA2A.Email.Plug, as: EmailPlug

  @digest "sha256:" <> String.duplicate("a", 64)
  @sender "approver@example.test"

  defmodule FailingLedger do
    @moduledoc false
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    @impl true
    def init(_), do: {:ok, nil}
    @impl true
    def handle_call({:reserve, _, _, _}, _from, st), do: {:reply, :ok, st}

    def handle_call({:record, _, _, _}, _from, st),
      do: {:reply, {:error, :ledger_unavailable}, st}

    def handle_call({:rate, _, _, _}, _from, st), do: {:reply, :ok, st}
  end

  defp uniq, do: System.unique_integer([:positive])

  # -- (a) sender-map pruning -----------------------------------------------------

  defp fill_and_prune(mod, ledger, clock) do
    for i <- 1..10_001, do: :ok = mod.rate_check(ledger, "s#{i}", 5, 1000)
    assert map_size(:sys.get_state(ledger).hits) == 10_001

    Agent.update(clock, fn _ -> 5000 end)
    assert :ok = mod.rate_check(ledger, "fresh", 5, 1000)
    map_size(:sys.get_state(ledger).hits)
  end

  test "TokenLedger prunes expired senders once more than 10_000 are tracked" do
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    {:ok, l} = TokenLedger.start_link(now: fn -> Agent.get(clock, & &1) end)
    assert fill_and_prune(TokenLedger, l, clock) == 1
  end

  test "TokenLedgerStore prunes expired senders once more than 10_000 are tracked" do
    id = uniq()
    kv = :"errc24_kv_#{id}"
    dir = Path.join(System.tmp_dir!(), "errc24_#{id}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    start_supervised!(AshA2A.TaskStore.Ekv.child_spec(name: kv, data_dir: dir))
    {:ok, clock} = Agent.start_link(fn -> 0 end)

    l =
      start_supervised!({TokenLedgerStore, [store: kv, now: fn -> Agent.get(clock, & &1) end]})

    assert fill_and_prune(TokenLedgerStore, l, clock) == 1
  end

  # -- (b) store write failure ----------------------------------------------------

  test "TokenLedgerStore.record_result fails closed when the backing write fails" do
    id = uniq()
    kv = :"errc24_kv_#{id}"
    dir = Path.join(System.tmp_dir!(), "errc24_#{id}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    start_supervised!(AshA2A.TaskStore.Ekv.child_spec(name: kv, data_dir: dir))
    l = start_supervised!({TokenLedgerStore, [store: kv]})

    assert :ok = TokenLedgerStore.record_result(l, "b1", "m-ok", %{"results" => []})

    # Same digest scheme as the store's result key; a CAS write makes the key CAS-managed,
    # so the store's plain put is refused by EKV.
    digest =
      Base.url_encode64(:crypto.hash(:sha256, :erlang.term_to_binary({"b1", "m-bad"})),
        padding: false
      )

    assert {:ok, _} = EKV.put(kv, "email_ledger/result/" <> digest, %{}, if_vsn: nil)

    assert {:error, :ledger_unavailable} =
             TokenLedgerStore.record_result(l, "b1", "m-bad", %{"results" => []})
  end

  # -- (c) plug status mapping ----------------------------------------------------

  defp bare(id), do: id |> String.trim_leading("<") |> String.trim_trailing(">")

  defp brief do
    %{
      title: "Daily",
      date: "2026-11-13",
      sections: [],
      actions: [%{n: 1, summary: "Deploy A", action: :deploy, args: %{}, graph_digest: @digest}]
    }
  end

  defp plug_opts(ledger, reply_sender) do
    b = brief()
    mid = bare(Brief.render(b).message_id)

    EmailPlug.init(
      policy: %{allowlist: %{@sender => "principal:approver"}},
      webhook: :trusted_ingress,
      token_ledger: ledger,
      reply_sender: reply_sender,
      brief_lookup: fn
        ^mid -> {:ok, b, %{1 => @digest}}
        _ -> :error
      end,
      dispatch: fn _principal, _action -> {:ok, :done} end
    )
  end

  defp req(message_id) do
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

  test "plug: happy path is 200" do
    {:ok, l} = TokenLedger.start_link([])
    conn = EmailPlug.call(req("m-happy"), plug_opts(l, fn _, _, _ -> :ok end))
    assert conn.status == 200, conn.resp_body

    assert [%{"action" => 1, "standing" => "dispatched"}] =
             Jason.decode!(conn.resp_body)["results"]
  end

  test "plug: record failure is 503 result_record_unavailable" do
    {:ok, l} = FailingLedger.start_link(nil)
    conn = EmailPlug.call(req("m-rec"), plug_opts(l, fn _, _, _ -> :ok end))
    assert conn.status == 503
    assert Jason.decode!(conn.resp_body)["error"] == "result_record_unavailable"
  end

  test "plug: reply sender error is 502 reply_send_failed" do
    {:ok, l} = TokenLedger.start_link([])
    conn = EmailPlug.call(req("m-send"), plug_opts(l, fn _, _, _ -> {:error, :smtp_down} end))
    assert conn.status == 502
    assert Jason.decode!(conn.resp_body)["error"] == "reply_send_failed"
  end
end
