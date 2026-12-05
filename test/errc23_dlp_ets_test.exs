# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc23DlpEtsTest do
  @moduledoc """
  ERRC-23 courts, real collaborators, assertions on final state:

    * DLP plug complexity bound (node count and nesting depth) refuses with
      `dlp_body_too_complex` and never reaches the inner plug.
    * Protocol.TaskStore.ETS list/list_all under concurrent put/delete writers
      never raise and never return duplicate task ids.
  """
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Task, as: ProtoTask
  alias AshA2A.Protocol.TaskStore.ETS, as: TaskETS
  alias AshA2A.Security.DLPFilter

  @dlp_key String.duplicate("k", 32)

  defmodule ForbiddenInner do
    @moduledoc false
    @behaviour Plug

    def init(opts), do: opts
    def call(_conn, _opts), do: raise("inner plug must not be reached on a fail-closed refusal")
  end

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

  defp opts(inner), do: DLPFilter.Plug.init(inner: inner, dlp: [key: @dlp_key])

  defp post(body, inner),
    do: :post |> Plug.Test.conn("/", body) |> DLPFilter.Plug.call(opts(inner))

  defp assert_too_complex(conn) do
    assert conn.halted
    assert conn.status in [400, 413]
    resp = IO.iodata_to_binary(conn.resp_body)
    assert %{"error" => "dlp_body_too_complex"} = Jason.decode!(resp)
  end

  describe "DLP complexity bound" do
    test "an array with more than 1_000_000 nodes is refused, inner never reached" do
      body = "[" <> String.duplicate("1,", 1_000_000) <> "1]"
      assert_too_complex(post(body, ForbiddenInner))
    end

    test "a body nested deeper than 64 is refused, inner never reached" do
      depth = 70
      body = String.duplicate("[", depth) <> "1" <> String.duplicate("]", depth)
      assert_too_complex(post(body, ForbiddenInner))
    end

    test "a moderately sized, moderately nested valid body passes" do
      payload = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "message/send",
        "params" => %{"items" => Enum.to_list(1..1_000), "nest" => [[[["ok"]]]]}
      }

      conn = post(Jason.encode!(payload), ReachedInner)
      refute conn.halted
      assert conn.status == 200
      assert Jason.decode!(conn.assigns.seen_body)["params"]["items"] == Enum.to_list(1..1_000)
    end
  end

  describe "TaskStore.ETS list under concurrent writers" do
    test "list/list_all never raise and never return duplicate ids" do
      table = :"errc23_tasks_#{System.unique_integer([:positive])}"
      start_supervised!({TaskETS, name: table})
      parent = self()
      writers = 8
      per_writer = 150

      task = fn id, gen ->
        %ProtoTask{id: id, context_id: "ctx-23", status: nil, generation: gen}
      end

      for w <- 1..writers do
        spawn_link(fn ->
          for i <- 1..per_writer do
            # Shared ids force contention across writers; own ids force churn.
            shared = "shared-#{rem(i, 10)}"
            own = "w#{w}-#{i}"
            :ok = TaskETS.put(table, task.(shared, i))
            :ok = TaskETS.put(table, task.(own, 1))
            if rem(i, 2) == 0, do: :ok = TaskETS.delete(table, own)
            if rem(i, 5) == 0, do: :ok = TaskETS.delete(table, shared)
          end

          send(parent, {:writer_done, self()})
        end)
      end

      reader =
        Task.async(fn -> read_until_done(table, writers, 0, []) end)

      results =
        for _ <- 1..writers do
          assert_receive {:writer_done, pid}, 30_000
          pid
        end

      assert length(results) == writers
      send(reader.pid, :stop)
      {reads, snapshots} = Task.await(reader, 30_000)

      assert reads > 0
      assert Enum.all?(snapshots, &(&1 == Enum.uniq(&1)))

      # Final quiescent state is also duplicate-free.
      assert {:ok, final} = TaskETS.list(table, "ctx-23")
      ids = Enum.map(final, & &1.id)
      assert ids == Enum.uniq(ids)

      all = TaskETS.list_all(table, page_size: 100_000)
      all_ids = all |> unwrap() |> Enum.map(& &1.id)
      assert all_ids == Enum.uniq(all_ids)
      assert Enum.sort(all_ids) == Enum.sort(ids)
    end
  end

  defp unwrap({:ok, %{tasks: tasks}}), do: tasks
  defp unwrap({:ok, tasks}) when is_list(tasks), do: tasks
  defp unwrap(%{tasks: tasks}), do: tasks
  defp unwrap(tasks) when is_list(tasks), do: tasks

  # Reads continuously until told to stop; raises propagate and fail the test.
  defp read_until_done(table, writers, reads, snaps) do
    receive do
      :stop -> {reads, snaps}
    after
      0 ->
        {:ok, a} = TaskETS.list(table, "ctx-23")
        b = unwrap(TaskETS.list_all(table, page_size: 100_000))
        snaps = [Enum.map(a, & &1.id), Enum.map(b, & &1.id) | Enum.take(snaps, 50)]
        read_until_done(table, writers, reads + 1, snaps)
    end
  end
end
