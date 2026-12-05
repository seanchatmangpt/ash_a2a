defmodule AshA2A.AllowAnonymousConsistencyTest do
  # Mutates global Application env (gRPC endpoint key), so not async.
  use ExUnit.Case, async: false

  alias AshA2A.Transport.GRPC.Supervisor, as: GrpcSup
  alias AshA2A.Transport.HTTPJSON, as: Rest

  @key AshA2A.Transport.GRPC.Server.Endpoint
  @card_schema_path "/.well-known/agent-card.schema.json"

  setup do
    saved = Application.fetch_env(:ash_a2a, @key)

    on_exit(fn ->
      case saved do
        {:ok, v} -> Application.put_env(:ash_a2a, @key, v)
        :error -> Application.delete_env(:ash_a2a, @key)
      end
    end)

    :ok
  end

  defp rest_opts do
    Rest.init(
      agent: :allow_anonymous_consistency_no_agent,
      base_url: "http://localhost:4000",
      serve_schemas: true,
      schema_index: [],
      allow_anonymous: false
    )
  end

  test "anonymous GET of a schema path is served by http_json under allow_anonymous false" do
    conn = Plug.Test.conn(:get, @card_schema_path) |> Rest.call(rest_opts())
    assert conn.status == 200
  end

  test "anonymous POST to a stateful route is 401 under allow_anonymous false" do
    conn = Plug.Test.conn(:post, "/message:send", "{}") |> Rest.call(rest_opts())
    assert conn.status == 401
  end

  test "anonymous GET of a stateful route is 401 under allow_anonymous false" do
    conn = Plug.Test.conn(:get, "/tasks") |> Rest.call(rest_opts())
    assert conn.status == 401
  end

  test "put_allow_anonymous/1 writes and clear_allow_anonymous/0 deletes, keeping other keys" do
    Application.put_env(:ash_a2a, @key, auth: {:some, []})

    GrpcSup.put_allow_anonymous(true)
    assert Application.get_env(:ash_a2a, @key)[:allow_anonymous] == true

    GrpcSup.clear_allow_anonymous()
    env = Application.get_env(:ash_a2a, @key)
    refute Keyword.has_key?(env, :allow_anonymous)
    assert env[:auth] == {:some, []}
  end

  test "a start without the option deletes a stale value" do
    GrpcSup.put_allow_anonymous(true)
    GrpcSup.put_allow_anonymous(nil)
    refute Keyword.has_key?(Application.get_env(:ash_a2a, @key, []), :allow_anonymous)
  end

  defp start_grpc(allow) do
    start_supervised!(
      {GrpcSup,
       port: 0,
       handler: __MODULE__,
       ctx: %{agent: :allow_anonymous_consistency_no_agent, opts: %{}},
       allow_anonymous: allow,
       name: Module.concat(__MODULE__, GrpcSup)}
    )
  end

  test "stop restores allow_anonymous to unset when it was unset before start" do
    Application.delete_env(:ash_a2a, @key)
    start_grpc(true)
    assert Application.get_env(:ash_a2a, @key)[:allow_anonymous] == true

    :ok = stop_supervised(Module.concat(__MODULE__, GrpcSup))
    refute Keyword.has_key?(Application.get_env(:ash_a2a, @key, []), :allow_anonymous)
  end

  test "stop restores allow_anonymous to its prior true value" do
    Application.put_env(:ash_a2a, @key, allow_anonymous: true, auth: {:keep, []})
    start_grpc(false)
    assert Application.get_env(:ash_a2a, @key)[:allow_anonymous] == false

    :ok = stop_supervised(Module.concat(__MODULE__, GrpcSup))
    env = Application.get_env(:ash_a2a, @key)
    assert env[:allow_anonymous] == true
    assert env[:auth] == {:keep, []}
  end

  test "terminate/2 with recorded prior values restores them" do
    Application.put_env(:ash_a2a, @key, allow_anonymous: true)
    prior = GrpcSup.snapshot_env()
    GrpcSup.put_allow_anonymous(false)

    assert :ok =
             GrpcSup.terminate(:shutdown, %{
               endpoint: AshA2A.Transport.GRPC.Server.Endpoint,
               prior_env: prior
             })

    assert Application.get_env(:ash_a2a, @key)[:allow_anonymous] == true
  end

  describe "TaskEvents bounded bookkeeping (real GenServer)" do
    alias AshA2A.A2ATransport
    alias AshA2A.A2ATransport.{PushConfigStore, TaskEvents}

    @transport :W165Transport
    @cap 3

    setup do
      start_supervised!(
        {Registry, keys: :duplicate, name: A2ATransport.registry_name(@transport)}
      )

      start_supervised!(
        {PushConfigStore, name: A2ATransport.push_store_name(@transport), max_per_task: 4}
      )

      start_supervised!(
        {TaskEvents,
         name: A2ATransport.events_name(@transport),
         transport: @transport,
         retention_ms: 600_000,
         max_events: 100,
         max_tracked_tasks: @cap,
         push: [],
         event_log: nil}
      )

      :ok
    end

    defp st(id, state),
      do: %{"statusUpdate" => %{"taskId" => id, "status" => %{"state" => state}}}

    defp events_state, do: :sys.get_state(A2ATransport.events_name(@transport))

    test "epochs are dropped with their task and never reused" do
      for i <- 1..(@cap + 6),
          do: TaskEvents.publish(@transport, "e#{i}", "status-update", st("e#{i}", "working"))

      s = events_state()
      assert map_size(s.epochs) <= @cap
      assert Enum.sort(Map.keys(s.epochs)) == Enum.sort(Map.keys(s.seqs))

      TaskEvents.publish(@transport, "e1", "status-update", st("e1", "working"))
      s2 = events_state()
      assert s2.epochs["e1"] > s.epoch_counter - 1
      assert s2.epochs["e1"] == s2.epoch_counter
    end

    test "a stale-epoch sweep does not purge a re-created task, the live epoch does" do
      name = Process.whereis(A2ATransport.events_name(@transport))
      TaskEvents.publish(@transport, "x", "status-update", st("x", "completed"), true)
      old = events_state().epochs["x"]

      send(name, {:sweep, "x", 1, old + 1_000})
      assert Map.has_key?(events_state().seqs, "x")

      send(name, {:sweep, "x", 1, old})
      refute Map.has_key?(events_state().seqs, "x")
      refute Map.has_key?(events_state().epochs, "x")
    end

    test "when every candidate is subscribed the scan backs off, then eviction resumes" do
      ids = for i <- 1..(@cap + 1), do: "s#{i}"

      for id <- ids do
        TaskEvents.subscribe(@transport, id)
        TaskEvents.publish(@transport, id, "status-update", st(id, "working"))
      end

      s = events_state()
      assert map_size(s.seqs) == @cap + 1
      assert s.scan_skip == 1000

      TaskEvents.publish(@transport, "extra", "status-update", st("extra", "working"))
      assert events_state().scan_skip == 999

      # A subscriber leaves: the backoff ends and the freed task is evicted.
      TaskEvents.unsubscribe(@transport, "s1")
      TaskEvents.publish(@transport, "extra2", "status-update", st("extra2", "working"))

      s3 = events_state()
      refute Map.has_key?(s3.seqs, "s1")
      assert Map.has_key?(s3.seqs, "s2")
    end
  end
end
