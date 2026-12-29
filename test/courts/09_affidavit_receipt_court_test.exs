# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.AffidavitReceiptCourtTest do
  @moduledoc """
  Court C09. A real `AshA2A.Receipt` produced by `Receipt.from_reply/5`, sealed
  by `AshA2A.ReceiptSealer`, committed to a real `AshA2A.ReceiptStore.Memory`
  process.

  Verification is the sealer's own contract: recompute `ReceiptSealer.digest/2`
  over the receipt (prior seal excluded) and compare to `metadata[:seal]["digest"]`.

  RED WITNESS: flipping one byte of the sealed receipt body, or one hex digit of
  its stored digest, makes verification fail.

  Digest length finding: `AshA2A.ReceiptSealer` defaults to SHA-512 (`"sha512:"`
  prefix + 128 lowercase hex chars, 135 bytes total). Explicit
  `digest_alg: :sha256` remains available only for legacy callers.
  """

  use ExUnit.Case, async: false

  alias AshA2A.{Command, Identity, Receipt, ReceiptSealer}
  alias AshA2A.ReceiptStore.Memory

  setup do
    pid =
      start_supervised!(
        Supervisor.child_spec({Memory, name: nil},
          id: {:c09_receipt_store, System.unique_integer([:positive])}
        )
      )

    %{store: [name: pid, claim_lease_ms: 3_600_000]}
  end

  defp command(id) do
    Command.new("AshA2A.Test.Fixture.Echo.read",
      command_id: id,
      agent_id: "c09-agent",
      principal_id: "c09-principal",
      input: %{"q" => id}
    )
  end

  defp sealed_receipt(command, execution_id) do
    command
    |> Receipt.from_reply(execution_id, :observe, {:reply, %{ok: true}})
    |> ReceiptSealer.seal()
  end

  # The sealer's verification contract: recomputed digest equals the stored one.
  defp verifies?(%Receipt{metadata: %{seal: %{"digest" => stored}}} = receipt) do
    {_alg, recomputed} = ReceiptSealer.digest(receipt)
    recomputed == stored
  end

  defp verifies?(%Receipt{}), do: false

  defp flip_first_byte(<<b, rest::binary>>), do: <<Bitwise.bxor(b, 1), rest::binary>>

  defp flip_last_hex(hex) do
    size = byte_size(hex) - 1
    <<head::binary-size(^size), last>> = hex
    replacement = if last == ?0, do: ?1, else: ?0
    <<head::binary, replacement>>
  end

  test "a real sealed receipt verifies and carries a 128-hex-char SHA-512 digest", %{store: store} do
    cmd = command("c09-verify")
    {:execute, exec} = Memory.claim(cmd, store)
    receipt = sealed_receipt(cmd, exec)

    seal = receipt.metadata[:seal]
    assert seal["alg"] == "sha512"
    assert seal["input_encoding"] == "hex"
    assert byte_size(seal["digest"]) == 135
    assert seal["digest"] =~ ~r/\Asha512:[0-9a-f]{128}\z/
    assert verifies?(receipt)
  end

  test "RED WITNESS: flipping one byte of the sealed receipt fails verification", %{store: store} do
    cmd = command("c09-flip-body")
    {:execute, exec} = Memory.claim(cmd, store)
    receipt = sealed_receipt(cmd, exec)
    assert verifies?(receipt)

    tampered = %{receipt | fingerprint: flip_first_byte(receipt.fingerprint)}

    assert tampered.fingerprint != receipt.fingerprint
    refute verifies?(tampered)
  end

  test "RED WITNESS: flipping one digit of the stored digest fails verification", %{store: store} do
    cmd = command("c09-flip-digest")
    {:execute, exec} = Memory.claim(cmd, store)
    receipt = sealed_receipt(cmd, exec)

    seal = receipt.metadata[:seal]
    forged_seal = %{seal | "digest" => flip_last_hex(seal["digest"])}
    forged = %{receipt | metadata: Map.put(receipt.metadata, :seal, forged_seal)}

    assert forged.metadata[:seal]["digest"] != seal["digest"]
    refute verifies?(forged)
  end

  test "memory store round-trips a sealed receipt exactly and it still verifies", %{store: store} do
    cmd = command("c09-roundtrip")
    {:execute, exec} = Memory.claim(cmd, store)
    receipt = sealed_receipt(cmd, exec)

    assert :ok = Memory.commit(receipt, store)
    assert {:ok, fetched} = Memory.fetch(cmd.command_id, store)

    assert fetched == receipt
    assert verifies?(fetched)
  end

  test "an unclaimed command id fetches :error", %{store: store} do
    assert :error = Memory.fetch(Identity.command("c09-never-claimed"), store)
  end

  test "a committed receipt cannot be overwritten by a tampered one", %{store: store} do
    cmd = command("c09-no-overwrite")
    {:execute, exec} = Memory.claim(cmd, store)
    receipt = sealed_receipt(cmd, exec)
    assert :ok = Memory.commit(receipt, store)

    tampered = %{receipt | principal_id: Identity.principal("c09-attacker")}
    assert {:error, :receipt_conflict} = Memory.commit(tampered, store)

    assert {:ok, fetched} = Memory.fetch(cmd.command_id, store)
    assert fetched == receipt
  end

  test "replay: the second claim of the same command is refused, never re-executed", %{
    store: store
  } do
    cmd = command("c09-replay")

    assert {:execute, exec} = Memory.claim(cmd, store)
    # Before commit, a second claimant is refused outright.
    assert {:error, :in_flight} = Memory.claim(command("c09-replay"), store)

    receipt = sealed_receipt(cmd, exec)
    assert :ok = Memory.commit(receipt, store)

    # After commit, the same receipt id is handed back as a replay, not a new execution.
    assert {:replay, replayed} = Memory.claim(command("c09-replay"), store)
    assert replayed.receipt_id == receipt.receipt_id
    assert replayed.replayed?
    # The replay copy carries replayed?: true, so it is not the sealed bytes; the
    # stored original is what verifies.
    assert {:ok, stored} = Memory.fetch(cmd.command_id, store)
    assert verifies?(stored)

    assert {:replay, again} = Memory.claim(command("c09-replay"), store)
    assert again.receipt_id == receipt.receipt_id
  end

  test "same command id with different content is a conflict, not a replay", %{store: store} do
    cmd = command("c09-conflict")
    {:execute, exec} = Memory.claim(cmd, store)
    assert :ok = Memory.commit(sealed_receipt(cmd, exec), store)

    other =
      Command.new("AshA2A.Test.Fixture.Echo.read",
        command_id: "c09-conflict",
        agent_id: "c09-agent",
        principal_id: "c09-principal",
        input: %{"q" => "different"}
      )

    assert {:error, :command_conflict} = Memory.claim(other, store)
  end

  # ---------------------------------------------------------------------------
  # Evidence: OCEL v2 projection of a sealed receipt (pure, real Ocel2 module)
  # ---------------------------------------------------------------------------

  alias AshA2A.Courts.Fixtures.C09
  alias AshA2A.Evidence.{Affidavit, AffidavitPool, Ocel2}
  alias AshAffidavit.Refusal

  test "a projected receipt is a closed stream covering the four FR-06.3 object types" do
    lines = C09.stream()
    assert :ok = Ocel2.validate(lines)

    types =
      lines
      |> Enum.filter(&Map.has_key?(&1, "object_id"))
      |> Enum.map(& &1["object_type"])
      |> Enum.uniq()
      |> Enum.sort()

    assert types == Enum.sort(Ocel2.object_types())

    commitments =
      lines
      |> Enum.filter(&Map.has_key?(&1, "event_id"))
      |> Enum.map(& &1["attributes"]["payload_commitment"])
      |> Enum.sort()

    assert commitments == ["aa11", "bb22"]
  end

  test "ndjson encoding is byte-reproducible and decodes back to a valid stream" do
    assert {:ok, a} = Ocel2.encode_ndjson(C09.stream())
    assert {:ok, b} = Ocel2.encode_ndjson(Enum.reverse(C09.stream()))
    assert a == b
    assert String.ends_with?(a, "\n")

    assert {:ok, decoded} = Ocel2.decode_ndjson(a)
    assert length(decoded) == length(C09.stream())
    assert :ok = Ocel2.validate(decoded)
  end

  test "RED WITNESS: corrupting a valid stream is refused with the exact typed code" do
    assert :ok = Ocel2.validate(C09.wire_stream())

    vectors = [
      {"object declaration dropped", :undeclared_object,
       fn l -> C09.drop_object(l, "wo-1") end},
      {"relationship names alien object type", :unknown_object_type,
       fn l ->
         C09.map_events(l, fn e ->
           rels = Enum.map(e["relationships"], &Map.put(&1, "object_type", "Unicorn"))
           %{e | "relationships" => rels}
         end)
       end},
      {"object declared with alien type", :unknown_object_type,
       fn l -> C09.map_objects(l, &%{&1 | "object_type" => "Unicorn"}) end},
      {"event_time not ISO 8601", :bad_field,
       fn l -> C09.map_events(l, &%{&1 | "event_time" => "not-a-timestamp"}) end},
      {"event_time not a string", :bad_field,
       fn l -> C09.map_events(l, &%{&1 | "event_time" => 12_345}) end},
      {"event attributes not a map", :bad_field,
       fn l -> C09.map_events(l, &%{&1 | "attributes" => [1, 2]}) end},
      {"relationships not a list", :bad_field,
       fn l -> C09.map_events(l, &%{&1 | "relationships" => "nope"}) end},
      {"relationship missing qualifier", :bad_field,
       fn l ->
         C09.map_events(l, fn e ->
           %{e | "relationships" => [%{"object_id" => "wo-1", "object_type" => "WorkOrder"}]}
         end)
       end},
      {"object attributes not timed rows", :bad_field,
       fn l -> C09.map_objects(l, &%{&1 | "attributes" => %{"sealed" => true}}) end},
      {"object attribute row has bad time", :bad_field,
       fn l ->
         C09.map_objects(l, fn o ->
           %{o | "attributes" => [%{"name" => "sealed", "time" => "x", "value" => true}]}
         end)
       end},
      {"event id empty", :missing_field, fn l -> C09.map_events(l, &%{&1 | "event_id" => ""}) end},
      {"line is neither event nor object", :missing_field, fn l -> [%{"foo" => 1} | l] end}
    ]

    for {name, expected, mutate} <- vectors do
      mutated = mutate.(C09.wire_stream())

      assert {:error, %{code: ^expected, detail: detail}} = Ocel2.validate(mutated),
             "vector #{name}: expected #{expected}"

      assert is_binary(detail)
    end

    # Unchanged state: the pristine stream still validates after every refusal.
    assert :ok = Ocel2.validate(C09.wire_stream())
  end

  test "a configured vocabulary narrows the accepted object types" do
    assert {:error, %{code: :unknown_object_type}} =
             Ocel2.validate(C09.wire_stream(), object_types: ["Agent"])
  end

  test "ndjson decode and encode refuse malformed input with typed codes" do
    {:ok, ndjson} = Ocel2.encode_ndjson(C09.stream())

    vectors = [
      {"non-json line", fn -> Ocel2.decode_ndjson(ndjson <> "{not json\n") end, :bad_json},
      {"json array line", fn -> Ocel2.decode_ndjson("[1,2]\n") end, :bad_field},
      {"json scalar line", fn -> Ocel2.decode_ndjson("42\n") end, :bad_field},
      {"non-binary payload", fn -> Ocel2.decode_ndjson(:nope) end, :bad_field},
      {"non-list encode", fn -> Ocel2.encode_ndjson(%{"a" => 1}) end, :bad_field},
      {"unencodable line", fn -> Ocel2.encode_ndjson([%{"event_id" => "e", "x" => self()}]) end,
       :bad_field},
      {"non-receipt projection", fn -> Ocel2.from_receipt(%{"events" => []}) end, :bad_field}
    ]

    for {name, run, expected} <- vectors do
      assert {:error, %{code: ^expected}} = run.(), "vector #{name}"
    end

    assert {:ok, ""} = Ocel2.encode_ndjson([])
    assert {:ok, []} = Ocel2.decode_ndjson("\n\n")
  end

  # ---------------------------------------------------------------------------
  # Evidence: AffidavitPool typed refusals through the real pool and facade
  # ---------------------------------------------------------------------------

  test "a pool that was never started answers typed refusals, never a raise" do
    down = :c09_pool_down
    events = [%{"event_type" => "start", "objects" => ["task:1"], "payload" => "init"}]

    assert {:error, %Refusal{code: :host_not_started}} = AffidavitPool.info(down)
    assert {:error, :pool_not_started} = AffidavitPool.call(down, %{"op" => "capabilities"})
    assert {:error, :pool_not_started} = AffidavitPool.assemble_receipt(down, events)
    assert {:error, :pool_not_started} = AffidavitPool.verify_receipt(down, %{})
    assert {:error, :pool_not_started} = AffidavitPool.conform_trace(down, [], %{})
    assert AffidavitPool.available?(down) == false
    assert Process.whereis(down) == nil
  end

  test "an unloadable engine starts supervised and refuses with wasm_not_vendored" do
    name = :c09_pool_nowasm
    path = "/nonexistent/c09-affidavit-unavailable.wasm"
    expected_sha256 = :crypto.hash(:sha256, path) |> Base.encode16(case: :lower)

    start_supervised!(
      {AffidavitPool, name: name, size: 1, wasm_path: path, expected_sha256: expected_sha256}
    )

    assert {:refused, %Refusal{code: :wasm_not_vendored} = refusal} =
             AffidavitPool.call(name, %{"op" => "capabilities"})

    assert refusal.message =~ "c09-affidavit-unavailable.wasm"

    events = [%{"event_type" => "start", "objects" => ["task:1"], "payload" => "init"}]

    assert {:error, {:refused_affidavit, %{code: :wasm_not_vendored, class: :blocked_resource}}} =
             AffidavitPool.assemble_receipt(name, events)

    assert {:error, {:refused_affidavit, %{code: :wasm_not_vendored, class: :blocked_resource}}} =
             AffidavitPool.verify_receipt(name, %{"format_version" => "core/v1"})

    assert {:error, {:refused_affidavit, %{code: :wasm_not_vendored, class: :blocked_resource}}} =
             AffidavitPool.conform_trace(name, [], %{})

    # State unchanged: still supervised, member listed unavailable, not routable.
    assert is_pid(Process.whereis(name))
    assert length(AffidavitPool.unavailable_members(name)) == 1
    assert AffidavitPool.available?(name) == false
  end

  test "pool size resolves an explicit positive option and rejects non-positive ones" do
    assert AffidavitPool.size(size: 3) == 3
    assert AffidavitPool.size(size: 0) == AffidavitPool.size([])
    assert AffidavitPool.size([]) >= 1
    assert AffidavitPool.registry(:c09_x) == :"Elixir.c09_x.Registry"
    assert is_boolean(Affidavit.available?())
  end
end
