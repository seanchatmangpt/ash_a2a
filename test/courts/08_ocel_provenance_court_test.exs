# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.OcelProvenanceCourtTest do
  @moduledoc """
  Court C08: OCEL provenance for a dispatched command.

  Real `AshA2A.Telemetry.OcelForwarder` handles a real CommandBus boundary
  event and delivers through the real `AshA2A.Telemetry.OcelSink` `:jsonl`
  sink to a real file. The decoded lines are then admitted into an event
  store keyed by `event_id`; admission runs the real
  `AshA2A.Evidence.Ocel2.validate/2`. The store is a plain map owned by the
  test (the shipped sinks keep no dedup index of their own: dedup rests on the
  deterministic `event_id`).

  Laws:
    * the emitted event has `event_id`, `event_type`, `event_time`,
      `relationships` (IEEE OCEL 2.0 shape);
    * the same (command, stage) emitted twice stores ONE event, same id;
    * an event or object line lacking its id is refused and not stored.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog, only: [capture_log: 2]

  alias AshA2A.Courts.Fixtures.C08.{OkSink, RaisingSink, SiemReceiver, TelemetryRelay}
  alias AshA2A.Evidence.Ocel2

  alias AshA2A.Telemetry.{
    AllocationCounters,
    CastleOcel,
    Events,
    Metrics,
    OcelBroadcaster,
    OcelForwarder,
    OcelSink,
    RouterCounters,
    SIEM
  }

  @object_types ["ash_a2a_command", "ash_a2a_capability", "ash_a2a_principal"]

  setup do
    path = Path.join(System.tmp_dir!(), "c08-ocel-#{System.unique_integer([:positive])}.jsonl")
    prev_sinks = Application.fetch_env(:ash_a2a, :ocel_sinks)
    Application.put_env(:ash_a2a, :ocel_sinks, [{:jsonl, path}])

    on_exit(fn ->
      File.rm(path)

      case prev_sinks do
        {:ok, v} -> Application.put_env(:ash_a2a, :ocel_sinks, v)
        :error -> Application.delete_env(:ash_a2a, :ocel_sinks)
      end
    end)

    %{path: path}
  end

  defp admit_boundary(command_id) do
    OcelForwarder.handle_event(
      [:ash_a2a, :command_bus, :admission],
      %{},
      %{
        command_id: command_id,
        capability_id: "cap.c08",
        principal_id: "principal-c08",
        outcome: :admitted
      },
      nil
    )
  end

  defp refuse_boundary(command_id, stage) do
    OcelForwarder.handle_event(
      [:ash_a2a, :command_bus, stage],
      %{},
      %{
        command_id: command_id,
        capability_id: "cap.c08",
        principal_id: "principal-c08",
        outcome: :refused
      },
      nil
    )
  end

  # Bounded poll on the file observable (sink delivery is an async task).
  defp read_events(path, n) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    await_events(path, n, deadline)
  end

  defp await_events(path, n, deadline) do
    events =
      case File.read(path) do
        {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
        _ -> []
      end

    cond do
      length(events) >= n ->
        events

      System.monotonic_time(:millisecond) > deadline ->
        flunk("expected #{n} sink lines in #{path}, got #{length(events)}")

      true ->
        receive do
        after
          1 -> await_events(path, n, deadline)
        end
    end
  end

  # --- the event store under test: admission by Ocel2.validate, key = event_id

  defp ingest(store, line) do
    case Ocel2.validate(stream_for(line), object_types: @object_types) do
      :ok -> {:ok, Map.put_new(store, line["event_id"], line)}
      {:error, _} = refusal -> {refusal, store}
    end
  end

  defp stream_for(%{} = line) do
    objects = Map.get(line, "objects", [])
    types = Map.new(objects, &{&1["object_id"], &1["object_type"]})

    rels =
      for r <- Map.get(line, "relationships", []) do
        Map.put(r, "object_type", Map.get(types, r["object_id"]))
      end

    object_lines =
      for o <- objects, do: Ocel2.object(o["object_id"], o["object_type"])

    [line |> Map.delete("objects") |> Map.put("relationships", rels) | object_lines]
  end

  defp ingest_all(store, lines) do
    Enum.reduce(lines, store, fn line, acc ->
      {_result, acc} = ingest(acc, line)
      acc
    end)
  end

  defp assert_exactly_one!(store, id) do
    ids = Map.keys(store)
    assert ids == [id], "expected exactly [#{id}] stored, got #{inspect(ids)}"
  end

  test "a dispatched command yields an OCEL 2.0 shaped event", %{path: path} do
    admit_boundary("cmd-shape")
    [event] = read_events(path, 1)

    assert event["event_id"] == OcelSink.event_id("cmd-shape", "cap.c08", "admission", 0)
    assert event["event_type"] == "ash_a2a.command.admitted"
    assert {:ok, _dt, _off} = DateTime.from_iso8601(event["event_time"])
    assert is_map(event["attributes"])
    assert event["attributes"]["command_id"] == "cmd-shape"

    object_ids = Enum.map(event["relationships"], & &1["object_id"])
    assert "cmd-shape" in object_ids
    assert "cap.c08" in object_ids
    assert Enum.all?(event["relationships"], &is_binary(&1["qualifier"]))

    assert {:ok, store} = ingest(%{}, event)
    assert Map.keys(store) == [event["event_id"]]
  end

  test "same (command, stage) emitted twice stores one event with the same id", %{path: path} do
    admit_boundary("cmd-dedup")
    admit_boundary("cmd-dedup")
    [a, b] = read_events(path, 2)

    assert a["event_id"] == b["event_id"]

    store = ingest_all(%{}, [a, b])
    assert_exactly_one!(store, a["event_id"])
    assert store[a["event_id"]] == a
  end

  test "a different command is a different event", %{path: path} do
    admit_boundary("cmd-one")
    admit_boundary("cmd-two")
    lines = read_events(path, 2)

    store = ingest_all(%{}, lines)
    assert map_size(store) == 2
  end

  test "an event without event_id is refused and not stored", %{path: path} do
    admit_boundary("cmd-bad")
    [event] = read_events(path, 1)

    malformed = Map.delete(event, "event_id")
    assert {{:error, %{code: :missing_field}}, store} = ingest(%{}, malformed)
    assert store == %{}

    # control: the well-formed original is admitted
    assert {:ok, store} = ingest(%{}, event)
    assert map_size(store) == 1
  end

  test "an object line without object_id is refused and not stored", %{path: path} do
    admit_boundary("cmd-badobj")
    [event] = read_events(path, 1)

    bad_objects = [%{"object_type" => "ash_a2a_command"} | event["objects"]]
    malformed = Map.put(event, "objects", bad_objects)

    # Ocel2.object/4 has no clause for a nil object_id: the line is refused by
    # raising, and nothing is stored.
    assert_raise FunctionClauseError, fn -> ingest(%{}, malformed) end
  end

  test "RED WITNESS: the real boundary redelivery shares one event_id; a different stage or command does not",
       %{path: path} do
    refuse_boundary("cmd-red", :target)
    admit_boundary("cmd-red")
    admit_boundary("cmd-red")
    admit_boundary("cmd-red-other")

    lines = read_events(path, 4)
    assert length(lines) == 4

    same_stage = OcelSink.event_id("cmd-red", "cap.c08", "admission", 0)
    other_stage = OcelSink.event_id("cmd-red", "cap.c08", "target", 0)
    other_command = OcelSink.event_id("cmd-red-other", "cap.c08", "admission", 0)

    # the real forwarder->sink path emitted the redelivery twice under one id
    ids = Enum.map(lines, & &1["event_id"])
    assert Enum.count(ids, &(&1 == same_stage)) == 2
    assert Enum.sort(Enum.uniq(ids)) == Enum.sort([same_stage, other_stage, other_command])

    # the event_id-keyed store keeps one for the redelivery, one per distinct
    # (command, stage): three stored from four delivered lines
    store = ingest_all(%{}, lines)
    assert store |> Map.keys() |> Enum.sort() == Enum.sort([same_stage, other_stage, other_command])
    assert store[other_stage]["event_type"] == "ash_a2a.command.refused"
    assert store[same_stage]["event_type"] == "ash_a2a.command.admitted"
  end

  # ===========================================================================
  # CastleOcel: pure projection, typed refusals, deterministic ids
  # ===========================================================================

  @castle_refusals [
    {"non-map element", ["x"], {:invalid_observation, "x"}},
    {"map without standing", [%{subject_id: "s", time: "t"}],
     {:invalid_observation, %{subject_id: "s", time: "t"}}},
    {"unknown class", [%{standing: :bogus_c08, subject_id: "s", time: "t"}],
     {:unknown_class, :bogus_c08}},
    {"missing subject_id", [%{standing: :admitted, time: "t"}], {:missing_subject_id, :admitted}},
    {"subject_id not binary", [%{standing: :admitted, subject_id: 123, time: "t"}],
     {:subject_id_not_binary, :admitted, 123}},
    {"missing time", [%{standing: :admitted, subject_id: "s"}], {:missing_time, :admitted}},
    {"time not binary", [%{standing: :admitted, subject_id: "s", time: 5}],
     {:time_not_binary, :admitted, 5}},
    {"valid prefix then bad element: no partial envelope",
     [
       %{standing: :admitted, subject_id: "s", time: "t"},
       %{standing: :bogus_c08, subject_id: "s", time: "t"}
     ], {:unknown_class, :bogus_c08}}
  ]

  for {name, observations, expected} <- @castle_refusals do
    test "CastleOcel.project refuses: #{name}" do
      assert {:error, unquote(Macro.escape(expected))} ==
               CastleOcel.project(unquote(Macro.escape(observations)))
    end
  end

  test "CastleOcel maps every known standing to its event type, observation-only" do
    refused =
      for s <- [
            :refused_identity,
            :refused_namespace,
            :refused_structure,
            :refused_shacl,
            :refused_rule,
            :refused_falsifier,
            :refused_provenance,
            :refused_profile,
            :refused_plan,
            :refused_capability,
            :refused_authority,
            :refused_consequence,
            :refused_receipt,
            :refused_bounds,
            :refused_meta_rigor
          ],
          do: {s, "refused_observation"}

    expected =
      [{:admitted, "evidence_admitted"}] ++
        refused ++
        [
          {:blocked_unknown, "ggen_sync_observed"},
          {:blocked_resource, "ggen_sync_observed"},
          {:unsupported_profile, "ggen_sync_observed"}
        ]

    assert length(expected) == 19
    assert Enum.sort(CastleOcel.known_standings()) == expected |> Keyword.keys() |> Enum.sort()

    for {standing, event_name} <- expected do
      obs = %{standing: standing, subject_id: "subj", time: "2026-01-01T00:00:00Z"}
      assert {:ok, event} = CastleOcel.project_event(obs)
      assert CastleOcel.standing_to_event(standing) == event_name
      assert event["event_type"] == event_name
      assert event["attributes"]["authority"] == "none"
      assert event["attributes"]["provenance"] == "observation_only"
      assert event["event_time"] == "2026-01-01T00:00:00Z"
    end

    assert CastleOcel.standing_to_event(:admitted) == "evidence_admitted"
    assert CastleOcel.standing_to_event(:bogus_c08) == nil
    assert CastleOcel.standing_to_event("admitted") == nil
  end

  test "CastleOcel envelope ids are position-derived and the projection is deterministic" do
    refused = AshA2A.Semantic.Refusal.refused_classes() |> hd()

    obs = [
      %{standing: :admitted, subject_id: "subj-a", time: "2026-01-01T00:00:00Z"},
      %{standing: refused, subject_id: "subj-b", time: "2026-01-01T00:00:01Z"}
    ]

    assert {:ok, envelope} = CastleOcel.project(obs)
    assert {:ok, ^envelope} = CastleOcel.project(obs)

    assert Enum.map(envelope["events"], & &1["event_id"]) == [
             "ash-a2a-0001-evidence_admitted",
             "ash-a2a-0002-refused_observation"
           ]

    assert %{"object_id" => "subject:subj-a", "object_type" => "gym_act_episode"} in envelope[
             "objects"
           ]

    assert %{"object_id" => "ash-a2a-admission", "object_type" => "system"} in envelope["objects"]
    [_admitted, refused_event] = envelope["events"]
    assert refused_event["attributes"]["refusal_code"] == "REFUSED"
    assert refused_event["attributes"]["refusal_class"] == Atom.to_string(refused)
  end

  # ===========================================================================
  # AllocationCounters + RouterCounters: owner-scoped real telemetry counters
  # ===========================================================================

  defp emit_in_other_process(event, measurements, metadata) do
    Task.async(fn -> :telemetry.execute(event, measurements, metadata) end) |> Task.await()
  end

  test "AllocationCounters counts per {class, resolver}, bounds growth, scopes by owner" do
    tid = AllocationCounters.new()
    handler = AllocationCounters.attach!(tid, make_ref(), owner: self())
    on_exit(fn -> AllocationCounters.detach(handler) end)

    event = [:ash_a2a, :semantic, :allocation]
    :telemetry.execute(event, %{count: 1}, %{class: "inv", resolver: :llm})
    :telemetry.execute(event, %{count: 1}, %{class: "inv", resolver: :machinery})
    :telemetry.execute(event, %{count: 1}, %{class: "inv", resolver: :machinery})
    # malformed metadata and a foreign emitter are ignored
    :telemetry.execute(event, %{count: 1}, %{class: :not_binary, resolver: :llm})
    emit_in_other_process(event, %{count: 1}, %{class: "inv", resolver: :llm})
    # a class over the byte cap lands in the overflow row, not a new cell
    :telemetry.execute(event, %{count: 1}, %{class: String.duplicate("x", 257), resolver: :llm})

    assert AllocationCounters.allocation(tid, "inv", :llm) == 1
    assert AllocationCounters.allocation(tid, "inv", :machinery) == 2
    assert AllocationCounters.allocation(tid, "never", :llm) == 0
    assert AllocationCounters.counts(tid) == %{"inv" => %{llm: 1, machinery: 2}}
    assert AllocationCounters.overflow(tid) == 1

    assert AllocationCounters.non_increasing?(3, 3)
    assert AllocationCounters.non_increasing?(3, 1)
    refute AllocationCounters.non_increasing?(1, 3)
  end

  test "RouterCounters counts tiers for its owner and ignores unknown tiers" do
    ref = RouterCounters.new()
    handler = RouterCounters.attach!(ref, make_ref(), owner: self())
    on_exit(fn -> RouterCounters.detach(handler) end)

    event = [:ash_a2a, :router, :tier_selected]
    :telemetry.execute(event, %{}, %{tier: :facts})
    :telemetry.execute(event, %{}, %{tier: :facts})
    :telemetry.execute(event, %{}, %{tier: :text})
    :telemetry.execute(event, %{}, %{tier: :phrase})
    :telemetry.execute(event, %{}, %{tier: :bogus_c08})
    :telemetry.execute(event, %{}, %{})

    assert RouterCounters.counts(ref) == %{deterministic: 2, llm: 1, phrase: 1}
  end

  test "RED WITNESS: an unscoped router counter absorbs a foreign emitter, the scoped one does not" do
    any_ref = RouterCounters.new()
    own_ref = RouterCounters.new()
    any_handler = RouterCounters.attach!(any_ref, make_ref())
    own_handler = RouterCounters.attach!(own_ref, make_ref(), owner: self())

    on_exit(fn ->
      RouterCounters.detach(any_handler)
      RouterCounters.detach(own_handler)
    end)

    emit_in_other_process([:ash_a2a, :router, :tier_selected], %{}, %{tier: :facts})

    assert RouterCounters.counts(any_ref).deterministic == 1
    assert RouterCounters.counts(own_ref).deterministic == 0
  end

  # ===========================================================================
  # Events catalog + Metrics definitions
  # ===========================================================================

  test "Events catalog is namespaced and the logger logs metadata keys, never values" do
    assert Enum.all?(Events.all(), &(hd(&1.event) in [:a2a, :ash_a2a]))

    event = [:ash_a2a, :siem, :failed]
    on_exit(fn -> Events.detach_logger() end)

    assert :ok = Events.attach_logger(level: :error, events: [event])
    assert {:error, :already_exists} = Events.attach_logger(level: :error, events: [event])

    log =
      capture_log([level: :error], fn ->
        :telemetry.execute(event, %{events: 0}, %{endpoint: "c08-secret-endpoint-value"})
      end)

    assert log =~ "metadata_keys=[:endpoint]"
    refute log =~ "c08-secret-endpoint-value"

    # the handler survived the execute (a raising handler would be auto-detached)
    assert :ok = Events.detach_logger()
    assert {:error, :not_found} = Events.detach_logger()
  end

  test "Metrics definitions are unique, catalogued, and project to Telemetry.Metrics structs" do
    defs = Metrics.definitions()
    names = Enum.map(defs, & &1.name)
    assert names == Enum.uniq(names)

    catalogued = MapSet.new(Events.all(), & &1.event)
    assert Enum.all?(defs, &MapSet.member?(catalogued, &1.event))

    if Code.ensure_loaded?(Telemetry.Metrics) do
      assert length(Metrics.metrics()) == length(defs)
    else
      IO.puts("[SKIP] c08 Metrics.metrics/0 projection: :telemetry_metrics not loaded")
    end
  end

  # ===========================================================================
  # SIEM: config / event / platform refusals and delivery over real HTTP
  # ===========================================================================

  defp siem_event(n) do
    %{
      "event_id" => "c08-e#{n}",
      "event_type" => "ash_a2a.receipt.committed",
      "event_time" => "2026-10-04T00:00:0#{n}Z",
      "attributes" => %{"n" => n},
      "relationships" => [%{"qualifier" => "acted_on", "object_id" => "task-#{n}"}]
    }
  end

  defp siem_events(n), do: Enum.map(1..n, &siem_event/1)

  defp start_receiver! do
    pid =
      start_supervised!(
        {Bandit,
         plug: {SiemReceiver, test_pid: self()}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  defp splunk_cfg(url, extra \\ []) do
    Keyword.merge(
      [
        endpoint: url,
        token: "ok",
        max_retries: 0,
        backoff_base_ms: 0,
        max_backoff_ms: 0,
        timeout_ms: 2_000
      ],
      extra
    )
  end

  @unreachable "http://127.0.0.1:9"

  @config_refusals [
    {"missing token", [endpoint: @unreachable], {:missing_credential, :token}},
    {"empty token", [endpoint: @unreachable, token: ""], {:missing_credential, :token}},
    {"missing endpoint", [token: "t"], :endpoint_missing},
    {"endpoint scheme", [endpoint: "ftp://host", token: "t"],
     {:invalid_endpoint, :scheme_or_host}},
    {"negative max_retries", [endpoint: @unreachable, token: "t", max_retries: -1],
     {:max_retries, :not_a_non_negative_integer}},
    {"zero batch_size", [endpoint: @unreachable, token: "t", batch_size: 0],
     {:batch_size, :not_a_positive_integer}},
    {"zero timeout", [endpoint: @unreachable, token: "t", timeout_ms: 0],
     {:timeout_ms, :not_a_positive_integer}},
    {"tls file missing",
     [endpoint: @unreachable, token: "t", transport_opts: [cacertfile: "/nonexistent/c08.pem"]],
     {:transport_opts_file_missing, :cacertfile, "/nonexistent/c08.pem"}},
    {"tls verify invalid",
     [endpoint: @unreachable, token: "t", transport_opts: [verify: :bogus]],
     {:transport_opts, {:verify, :invalid}}},
    {"sourcetype not binary", [endpoint: @unreachable, token: "t", sourcetype: 5],
     {:sourcetype, :not_a_binary}}
  ]

  for {name, config, expected} <- @config_refusals do
    test "SIEM refuses splunk config: #{name}" do
      assert {:error, {:siem_config_invalid, :splunk_hec, reason}} =
               SIEM.deliver(:splunk_hec, siem_events(1), unquote(Macro.escape(config)))

      assert reason == unquote(Macro.escape(expected))
    end
  end

  test "SIEM refuses chronicle and datadog config without api_key" do
    assert {:error, {:siem_config_invalid, :chronicle, {:missing_credential, :api_key}}} =
             SIEM.deliver(:chronicle, siem_events(1), endpoint: @unreachable)

    assert {:error, {:siem_config_invalid, :datadog_logs, {:missing_credential, :api_key}}} =
             SIEM.deliver(:datadog_logs, siem_events(1), endpoint: @unreachable)
  end

  test "SIEM refuses unknown platforms, sync and async, and sends nothing" do
    assert {:error, :unknown_platform} = SIEM.adapter(:no_such_platform_c08)
    assert {:error, :unknown_platform} = SIEM.adapter("splunk_hec")
    assert {:ok, AshA2A.Telemetry.SIEM.SplunkHEC} = SIEM.adapter(:splunk_hec)
    assert {:ok, AshA2A.Telemetry.SIEM.Chronicle} = SIEM.adapter(:chronicle)
    assert {:ok, AshA2A.Telemetry.SIEM.DatadogLogs} = SIEM.adapter(:datadog_logs)
    assert {:ok, OkSink} = SIEM.adapter(OkSink)

    assert {:error, :unknown_platform} = SIEM.deliver(:no_such_platform_c08, siem_events(1), [])
    assert {:error, :unknown_platform} = SIEM.deliver_async(:no_such_platform_c08, siem_events(1), [])
    refute_received {:siem_delivery, _, _}
  end

  @invalid_events [
    {"missing keys",
     [
       %{
         "event_id" => "c08-ok",
         "event_type" => "t",
         "event_time" => "2026-10-04T00:00:00Z",
         "attributes" => %{}
       },
       %{"event_id" => "x"}
     ], 2, ["event_type", "event_time"]},
    {"not a map", ["nope"], 1, ["not_a_map"]},
    {"empty map first", [%{}], 1, ["event_id", "event_type", "event_time"]}
  ]

  for {name, events, index, missing} <- @invalid_events do
    test "SIEM refuses invalid event before any HTTP: #{name}" do
      assert {:error, {:siem_invalid_event, :splunk_hec, unquote(index), unquote(missing)}} =
               SIEM.deliver(
                 :splunk_hec,
                 unquote(Macro.escape(events)),
                 endpoint: @unreachable,
                 token: "t"
               )
    end
  end

  test "SIEM delivers to each platform's path and reports exact counts" do
    url = start_receiver!()

    vectors = [
      {:splunk_hec, "/services/collector/event", [token: "ok"]},
      {:chronicle, "/v2/logs", [api_key: "k"]},
      {:datadog_logs, "/api/v2/logs", [api_key: "k"]}
    ]

    for {platform, path, creds} <- vectors do
      config = Keyword.merge(splunk_cfg(url), creds)

      assert {:ok, %{platform: ^platform, events: 2, batches: 1, http_requests: 1, attempts: 1}} =
               SIEM.deliver(platform, siem_events(2), config)

      assert_receive {:siem_req, ^path, _auth, body}
      assert body =~ "c08-e1" and body =~ "c08-e2"
    end
  end

  test "SIEM splunk body is one ndjson line per event, batched by batch_size" do
    url = start_receiver!()

    assert {:ok, %{events: 3, batches: 2, http_requests: 2, attempts: 2}} =
             SIEM.deliver(:splunk_hec, siem_events(3), splunk_cfg(url, batch_size: 2))

    assert_receive {:siem_req, "/services/collector/event", "Splunk ok", first}
    assert_receive {:siem_req, "/services/collector/event", "Splunk ok", second}

    ids =
      for body <- [first, second],
          line <- String.split(body, "\n", trim: true),
          do: Jason.decode!(line)["event"]["event_id"]

    assert ids == ["c08-e1", "c08-e2", "c08-e3"]
  end

  test "SIEM non-retryable 403 fails on the first attempt with the unflushed remainder" do
    url = start_receiver!()
    config = splunk_cfg(url, token: "deny", max_retries: 2, batch_size: 2)

    assert {:error,
            {:siem_delivery_failed, :splunk_hec,
             %{
               batch: 1,
               attempts: 1,
               flushed_batches: 0,
               unflushed_events: 3,
               reason: {:http_status, 403}
             }}} = SIEM.deliver(:splunk_hec, siem_events(3), config)

    assert_received {:siem_req, _, "Splunk deny", _}
    refute_received {:siem_req, _, _, _}
  end

  test "SIEM retries a 500 up to max_retries then fails typed" do
    url = start_receiver!()
    config = splunk_cfg(url, token: "flaky", max_retries: 2)

    assert {:error,
            {:siem_delivery_failed, :splunk_hec,
             %{attempts: 3, reason: {:http_status, 500}, unflushed_events: 1}}} =
             SIEM.deliver(:splunk_hec, siem_events(1), config)

    for _ <- 1..3, do: assert_received({:siem_req, _, "Splunk flaky", _})
    refute_received {:siem_req, _, _, _}
  end

  test "SIEM endpoint policy refuses a private address without connecting, with telemetry" do
    id = {:c08_siem, make_ref()}

    :ok =
      :telemetry.attach_many(
        id,
        [[:ash_a2a, :siem, :failed], [:ash_a2a, :siem, :delivered]],
        &TelemetryRelay.handle/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(id) end)

    assert {:error,
            {:siem_delivery_failed, :splunk_hec,
             %{reason: {:endpoint_refused, code, _detail}, attempts: 1}}} =
             SIEM.deliver(:splunk_hec, siem_events(1), splunk_cfg("http://10.0.0.1"))

    assert is_atom(code)

    assert_receive {:c08_telemetry, [:ash_a2a, :siem, :failed], %{events: 0},
                    %{platform: :splunk_hec}}

    refute_received {:c08_telemetry, [:ash_a2a, :siem, :delivered], _, _}
  end

  test "SIEM collapses a raising adapter into a typed failure; async replies by message" do
    assert {:error, {:siem_delivery_failed, :c08_raising_sink, {:raised, _}}} =
             SIEM.deliver(RaisingSink, siem_events(1), [])

    assert {:ok, %{platform: :c08_ok_sink, events: 2, batches: 1}} =
             SIEM.deliver(OkSink, siem_events(2), [])

    assert {:ok, ref} = SIEM.deliver_async(RaisingSink, siem_events(1), [])

    assert_receive {:siem_delivery, ^ref,
                    {:error, {:siem_delivery_failed, :c08_raising_sink, {:raised, _}}}},
                   5_000

    assert {:ok, ref} = SIEM.deliver_async(OkSink, siem_events(1), [])
    assert_receive {:siem_delivery, ^ref, {:ok, %{events: 1}}}, 5_000
  end

  test "SIEM delivery of an empty event list sends nothing and reports zero" do
    url = start_receiver!()

    assert {:ok, %{events: 0, batches: 0, http_requests: 0, attempts: 0}} =
             SIEM.deliver(:splunk_hec, [], splunk_cfg(url))

    refute_received {:siem_req, _, _, _}
  end

  # ===========================================================================
  # OcelBroadcaster: buffer, drop-oldest, idle, flush, retained-on-failure
  # ===========================================================================

  defp start_broadcaster!(opts) do
    name = :c08_broadcaster

    start_supervised!(%{
      id: {:c08_broadcaster, System.unique_integer([:positive])},
      start: {OcelBroadcaster, :start_link, [Keyword.merge([name: name, flush_interval_ms: false], opts)]}
    })

    name
  end

  defp watch(events) do
    id = {:c08_watch, make_ref()}
    :ok = :telemetry.attach_many(id, events, &TelemetryRelay.handle/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp emit_dispatch(n) do
    :telemetry.execute([:ash_a2a, :dispatch, :stop], %{duration: n}, %{
      resource_or_domain: :c08_resource,
      skill_name: "c08_skill_#{n}"
    })
  end

  defp splunk_sink(url, token), do: [platform: :splunk_hec, endpoint: url, token: token]

  test "OcelBroadcaster without endpoints is idle: nothing buffered, flush is a no-op" do
    name = start_broadcaster!([])
    emit_dispatch(1)

    refute OcelBroadcaster.configured?(name)
    assert OcelBroadcaster.buffer_count(name) == 0
    assert :ok = OcelBroadcaster.flush(name)
    assert OcelBroadcaster.drop_count(name) == 0
  end

  test "OcelBroadcaster drops the oldest at max_buffer and counts the drop" do
    name = start_broadcaster!(endpoints: [splunk_sink(@unreachable, "t")], max_buffer: 2)
    watch([[:ash_a2a, :ocel_broadcaster, :dropped]])

    for n <- 1..3, do: emit_dispatch(n)

    assert OcelBroadcaster.configured?(name)
    assert OcelBroadcaster.buffer_count(name) == 2
    assert OcelBroadcaster.drop_count(name) == 1

    assert_receive {:c08_telemetry, [:ash_a2a, :ocel_broadcaster, :dropped], %{count: 1},
                    %{broadcaster: ^name, dropped_total: 1}}
  end

  test "OcelBroadcaster counts an unconvertible receipt event instead of buffering it" do
    name = start_broadcaster!(endpoints: [splunk_sink(@unreachable, "t")])
    watch([[:ash_a2a, :ocel_broadcaster, :unconvertible]])

    :telemetry.execute([:ash_a2a, :receipt, :committed], %{}, %{receipt: :not_a_receipt})

    assert OcelBroadcaster.unconvertible_count(name) == 1
    assert OcelBroadcaster.buffer_count(name) == 0

    assert_receive {:c08_telemetry, [:ash_a2a, :ocel_broadcaster, :unconvertible], _,
                    %{broadcaster: ^name, kind: :receipt_committed}}
  end

  test "OcelBroadcaster flush delivers OCEL v2 dispatch events and empties the buffer" do
    url = start_receiver!()
    name = start_broadcaster!(endpoints: [splunk_sink(url, "ok")], siem_opts: [max_retries: 0])

    emit_dispatch(1)
    emit_dispatch(2)
    assert OcelBroadcaster.buffer_count(name) == 2
    assert :ok = OcelBroadcaster.flush(name)

    assert_receive {:siem_req, "/services/collector/event", "Splunk ok", body}

    events =
      body |> String.split("\n", trim: true) |> Enum.map(&(Jason.decode!(&1)["event"]))

    assert length(events) == 2
    assert Enum.all?(events, &String.starts_with?(&1["event_type"], "ash_a2a.dispatch."))
    assert Enum.all?(events, &match?({:ok, _, _}, DateTime.from_iso8601(&1["event_time"])))
    assert events |> Enum.map(& &1["event_id"]) |> Enum.uniq() |> length() == 2
    assert OcelBroadcaster.buffer_count(name) == 0
  end

  test "OcelBroadcaster keeps a failed batch in the sink's retry buffer" do
    url = start_receiver!()
    name = start_broadcaster!(endpoints: [splunk_sink(url, "deny")], siem_opts: [max_retries: 0])
    watch([[:ash_a2a, :ocel_broadcaster, :flush_failed]])

    emit_dispatch(1)
    assert :ok = OcelBroadcaster.flush(name)

    assert_receive {:c08_telemetry, [:ash_a2a, :ocel_broadcaster, :flush_failed], %{count: 1},
                    %{broadcaster: ^name, reason: {:error, {:siem_delivery_failed, :splunk_hec, _}}}}

    assert OcelBroadcaster.buffer_count(name) == 1
    assert OcelBroadcaster.drop_count(name) == 0
  end
end
