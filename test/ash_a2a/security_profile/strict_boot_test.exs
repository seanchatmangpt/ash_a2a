# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SecurityProfile.StrictBootTest do
  @moduledoc """
  GAP strict-boot court: the seven strict-profile keys
  (outbox_key_missing, outbox_dir_not_durable, receipt_store_in_memory,
  capability_release_mode_legacy, authority_broker_missing,
  kill_switch_class_missing, claim_store_missing) are each individually
  load-bearing. A snapshot with all seven facts satisfied yields no
  violations; omitting exactly one fact yields exactly that one violation.

  Snapshots are built through the real `Boot.snapshot/1` override path, so
  the real snapshot normalisation (broker module, capability mode) is
  exercised. Pure evaluation: no application env is mutated and nothing is
  written to disk (the durable paths are only inspected, never created).

  Not covered here: `:capability_release_closure` is not a snapshot key; it
  is consumed by the capability release path, not by `Boot.violations/2`.
  """
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile
  alias AshA2A.SecurityProfile.Boot

  defp durable(name), do: Path.join(File.cwd!(), name)

  defp satisfied do
    [
      outbox_key: String.duplicate("k", 32),
      outbox_dir: durable("_strict_boot_outbox_probe"),
      receipt_store: AshA2A.ReceiptStore.Ekv,
      capability_release_mode: :strict,
      authority_broker: AshA2A.Authority.Broker.Ekv,
      kill_switch_class: "prod",
      claim_store: DurableFile,
      claim_store_dir: durable("_strict_boot_claims_probe"),
      authority_policy: :broker
    ]
  end

  defp codes(overrides) do
    overrides |> Boot.snapshot() |> then(&Boot.violations(:strict, &1)) |> Enum.map(& &1.code)
  end

  test "all seven keys satisfied: no strict violations" do
    assert codes(satisfied()) == []
  end

  for {key, patch, code} <- [
        {"outbox key", [outbox_key: nil], :outbox_key_missing},
        {"outbox dir", [outbox_dir: nil], :outbox_dir_not_durable},
        {"receipt store", [receipt_store: AshA2A.ReceiptStore.Memory], :receipt_store_in_memory},
        {"capability release mode", [capability_release_mode: :legacy],
         :capability_release_mode_legacy},
        {"authority broker", [authority_broker: nil], :authority_broker_missing},
        {"kill switch class", [kill_switch_class: nil], :kill_switch_class_missing},
        {"claim store", [claim_store: nil], :claim_store_missing}
      ] do
    test "omitting only #{key} yields exactly #{code}" do
      assert codes(Keyword.merge(satisfied(), unquote(Macro.escape(patch)))) == [unquote(code)]
    end
  end

  test "tmp-backed outbox dir is refused even with every other key satisfied" do
    assert codes(Keyword.put(satisfied(), :outbox_dir, "/tmp/outbox")) == [
             :outbox_dir_not_durable
           ]
  end

  test "tmp-backed durable claim store dir is refused as claim_store_dir_not_durable" do
    assert codes(Keyword.put(satisfied(), :claim_store_dir, "/tmp/claims")) == [
             :claim_store_dir_not_durable
           ]
  end

  test "non-strict profiles refuse nothing for the fully broken snapshot" do
    broken =
      Boot.snapshot(
        outbox_key: nil,
        outbox_dir: nil,
        receipt_store: AshA2A.ReceiptStore.Memory,
        capability_release_mode: :legacy,
        authority_broker: nil,
        kill_switch_class: nil,
        claim_store: nil,
        authority_policy: :broker
      )

    assert Boot.violations(:legacy_compat, broken) == []
    assert length(Boot.violations(:strict, broken)) == 7
  end
end
