defmodule AshA2A.Quarantine.Art30AirlockTest do
  use ExUnit.Case, async: true

  alias AshA2A.Quarantine.Art30Airlock

  @containment_bound 1_048_576

  # --- builders ---------------------------------------------------------------

  defp build_item do
    payload = "{\"prompt\":\"summarise the Q3 ledger\"}"
    {:ok, seal} = Art30Airlock.seal_export_item(%{payload: payload})

    %{
      kind: :ai_prompt,
      media_type: "application/json",
      metadata: %{"exported_under" => "art_30_5"},
      payload: payload,
      seal: seal
    }
  end

  defp flip_first_bit(bin) do
    <<byte, rest::binary>> = bin
    <<:erlang.bxor(byte, 1), rest::binary>>
  end

  defp assert_refused(result, code, status) do
    assert {:refused, %{code: ^code, status: ^status, reason: reason}} = result
    assert is_binary(reason)
    assert reason != ""
    :ok
  end

  # --- happy path -------------------------------------------------------------

  test "a conforming export item is ingested, sealed, and handed onward for 0x041F shadow reconciliation" do
    item = build_item()
    now = 1_700_000_000_000_000_000

    assert {:ok, record, state} = Art30Airlock.ingest(Art30Airlock.empty_state(), item, now: now)

    assert record.kind == :ai_prompt
    assert record.media_type == "application/json"
    assert record.byte_size == byte_size(item.payload)
    assert record.quarantined_at == now
    assert record.walls == 0x3F
    assert record.sha256 == Base.encode16(:crypto.hash(:sha256, item.payload), case: :lower)

    assert record.shadow_reconcile == %{
             op: 0x041F,
             min_cpk_milli: 2_000,
             mutated_live_bytes_required: 0,
             actuation: :none
           }

    assert {:ok, handoff} = Art30Airlock.shadow_handoff(state)
    assert handoff.op == 0x041F
    assert handoff.consumer == :ash_pplan
    assert handoff.plan_state == :Art30_OpenExportIngest
    assert handoff.actuation == :none
    assert handoff.min_cpk_milli == 2_000
    assert handoff.mutated_live_bytes_required == 0

    assert [%{sha256: handoff_sha, kind: :ai_prompt}] = handoff.items
    assert handoff_sha == record.sha256
  end

  test "the B = 1 slot admits one item per call and accumulates state" do
    state0 = Art30Airlock.empty_state()
    {:ok, _record1, state1} = Art30Airlock.ingest(state0, build_item())

    item2 =
      build_item()
      |> Map.put(:kind, :uploaded_document)
      |> Map.put(:payload, "{\"document\":\"Q3 ledger export\"}")
      |> then(fn item ->
        {:ok, seal} = Art30Airlock.seal_export_item(item)
        Map.put(item, :seal, seal)
      end)

    assert {:ok, record2, state2} = Art30Airlock.ingest(state1, item2, now: 42)
    assert record2.kind == :uploaded_document
    assert record2.quarantined_at == 42
    assert length(state2.admitted) == 2
    assert length(state2.consumed_seals) == 2

    assert {:ok, %{items: items}} = Art30Airlock.shadow_handoff(state2)
    assert length(items) == 2
  end

  test "each admitted record's seal is the repository digest primitive over the payload" do
    item = build_item()
    {:ok, record, _state} = Art30Airlock.ingest(Art30Airlock.empty_state(), item)

    assert record.sha256 == Base.encode16(:crypto.hash(:sha256, item.payload), case: :lower)

    assert {:ok, direct} = Art30Airlock.seal_export_item(item)
    assert direct == record.sha256
  end

  # --- envelope refusals (0xE502) ----------------------------------------------

  test "oversized payload is refused with 0xE502" do
    oversized = :crypto.strong_rand_bytes(@containment_bound + 1)
    {:ok, seal} = Art30Airlock.seal_export_item(%{payload: oversized})

    item =
      build_item()
      |> Map.put(:payload, oversized)
      |> Map.put(:seal, seal)

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), item),
      :refused_bad_envelope,
      0xE502
    )
  end

  test "unknown export kind is refused with 0xE502" do
    item = build_item() |> Map.put(:kind, :browser_history)

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), item),
      :refused_bad_envelope,
      0xE502
    )
  end

  test "wrong-typed media type is refused with 0xE502" do
    item = build_item() |> Map.put(:media_type, "application/pdf")

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), item),
      :refused_bad_envelope,
      0xE502
    )
  end

  test "an unknown extra key is refused with 0xE502" do
    item = build_item() |> Map.put(:attachments, ["extra"])

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), item),
      :refused_bad_envelope,
      0xE502
    )
  end

  test "missing or non-map metadata is refused with 0xE502" do
    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), Map.delete(build_item(), :metadata)),
      :refused_bad_envelope,
      0xE502
    )

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), Map.put(build_item(), :metadata, "n/a")),
      :refused_bad_envelope,
      0xE502
    )
  end

  test "non-map item and corrupt airlock state are refused with 0xE502" do
    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), "not a map"),
      :refused_bad_envelope,
      0xE502
    )

    assert_refused(
      Art30Airlock.ingest(nil, build_item()),
      :refused_bad_envelope,
      0xE502
    )
  end

  # --- seal refusals (0xE503) ---------------------------------------------------

  test "an unsealed item is refused with 0xE503" do
    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), Map.delete(build_item(), :seal)),
      :refused_witness_invalid,
      0xE503
    )

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), Map.put(build_item(), :seal, "zz-not-hex")),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "a payload tampered by one bit after sealing is refused with 0xE503" do
    item = build_item()
    tampered_payload = flip_first_bit(item.payload)
    {:ok, original_seal} = Art30Airlock.seal_export_item(%{payload: item.payload})

    tampered_item = %{item | payload: tampered_payload, seal: original_seal}

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), tampered_item),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "seal_export_item refuses a non-binary payload with 0xE502" do
    assert_refused(
      Art30Airlock.seal_export_item(%{payload: 12_345}),
      :refused_bad_envelope,
      0xE502
    )
  end

  # --- quarantine refusals (0xE50A) ---------------------------------------------

  test "replaying an already-consumed seal is refused with 0xE50A" do
    item = build_item()
    state0 = Art30Airlock.empty_state()
    assert {:ok, _record, state1} = Art30Airlock.ingest(state0, item)

    assert_refused(
      Art30Airlock.ingest(state1, item),
      :refused_quarantine,
      0xE50A
    )
  end

  test "a non-conjunctive six-wall mask is refused with 0xE50A" do
    item = build_item()

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), item, walls: 0x1F),
      :refused_quarantine,
      0xE50A
    )

    assert_refused(
      Art30Airlock.ingest(Art30Airlock.empty_state(), item, walls: 0x7F),
      :refused_quarantine,
      0xE50A
    )
  end

  # --- empty hand-off -----------------------------------------------------------

  test "shadow_handoff on an empty airlock carries no items and never actuates" do
    assert {:ok, handoff} = Art30Airlock.shadow_handoff(Art30Airlock.empty_state())
    assert handoff.items == []
    assert handoff.actuation == :none
  end
end
