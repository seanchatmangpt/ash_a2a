defmodule AshA2A.Errc21QueueRedactJsonTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias AshA2A.Bidi.Channel
  alias AshA2A.Transport.SafeError

  defp restore_env(key, prior) do
    case prior do
      {:ok, v} -> Application.put_env(:ash_a2a, key, v)
      :error -> Application.delete_env(:ash_a2a, key)
    end
  end

  describe "bounded pending queue" do
    test "TaskQueue/TestOrchestrator bounded pending (:queue_full)" do
      queue = Module.concat([AshA2A, TaskQueue])
      orch = Module.concat([AshA2A, TestOrchestrator])

      if Code.ensure_loaded?(queue) or Code.ensure_loaded?(orch) do
        flunk("TaskQueue/TestOrchestrator now exist; add a real bounded-pending court for them")
      else
        IO.puts(
          "[SKIP] #{inspect(queue)} / #{inspect(orch)} not present in lib/ " <>
            "(sibling lane has not landed them); bounded-pending asserted on Bidi.Channel only"
        )
      end
    end

    test "Bidi.Channel refuses past max_queue with :queue_full and recovers on drain" do
      registry = Module.concat(__MODULE__, "Reg#{System.unique_integer([:positive])}")
      start_supervised!({Registry, keys: :unique, name: registry})

      {:ok, pid} = Channel.start_link(task_id: "errc21-task", registry: registry, max_queue: 1)

      assert {:ok, :accepted} = Channel.deliver(pid, :a)
      assert {:error, :queue_full} = Channel.deliver(pid, :b)
      assert {:ok, :a} = Channel.pull(pid, 500)
      assert {:ok, :accepted} = Channel.deliver(pid, :b)
      assert {:ok, :b} = Channel.pull(pid, 500)
    end
  end

  describe "SafeError.redact (live/session error path)" do
    setup do
      prior = Application.fetch_env(:ash_a2a, :expose_error_detail)
      Application.delete_env(:ash_a2a, :expose_error_detail)
      on_exit(fn -> restore_env(:expose_error_detail, prior) end)
    end

    test "sensitive keys are dropped and foreign structs collapse" do
      secret = "s3cret-token-value"

      redacted =
        SafeError.redact(%{
          code: :bad,
          detail: secret,
          stacktrace: [secret],
          reason: secret,
          nested: %URI{host: secret}
        })

      refute inspect(redacted) =~ secret
      assert redacted.code == :bad
      assert redacted.nested == :redacted
    end

    test "tuple payload keeps atoms, redacts other terms; inspect output has no secret" do
      secret = %{password: "hunter2-secret"}
      out = SafeError.redact({:invalid_params, secret})
      assert elem(out, 0) == :invalid_params
      refute inspect(out) =~ "hunter2"
    end

    test "expose_error_detail true passes reason verbatim" do
      Application.put_env(:ash_a2a, :expose_error_detail, true)
      assert SafeError.redact({:x, %{password: "p"}}) == {:x, %{password: "p"}}
    end
  end

  describe "HTTPJSON duplicate content-type" do
    defp post(headers) do
      base = conn(:post, "/message:send", "{}")

      conn = %{
        base
        | req_headers: headers ++ Enum.reject(base.req_headers, &(elem(&1, 0) == "content-type"))
      }

      opts =
        AshA2A.Transport.HTTPJSON.init(
          agent: __MODULE__.NoAgent,
          base_url: "http://localhost",
          allow_anonymous: true
        )

      AshA2A.Transport.HTTPJSON.call(conn, opts)
    end

    test "two content-type headers are refused, even when the first is JSON" do
      conn = post([{"content-type", "application/json"}, {"content-type", "text/plain"}])
      assert conn.status == 415
    end

    test "control: single JSON content-type is not refused as unsupported media" do
      conn = post([{"content-type", "application/json"}])
      refute conn.status == 415
    end
  end
end
