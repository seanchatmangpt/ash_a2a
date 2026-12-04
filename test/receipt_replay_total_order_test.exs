defmodule AshA2A.ReceiptReplayTotalOrderTest do
  @moduledoc """
  `AshA2A.Receipt.Replay.basis_set/1` replays in a total order
  `{is_nil(clock), clock, receipt_id}` independent of input order, and refuses
  duplicate receipt ids with the typed `:duplicate_receipts` error.

  Receipts are real `%AshA2A.Receipt{}` values sealed by the real
  `AshA2A.Receipt.Binding.bind/2`; no collaborator is faked.
  """
  use ExUnit.Case, async: true

  alias AshA2A.{Identity, Receipt}
  alias AshA2A.Receipt.{Binding, Replay}

  defp receipt(id, clock) do
    %Receipt{
      receipt_id: Identity.runtime(id),
      command_id: Identity.command("c-" <> id),
      execution_id: Identity.execution("e-" <> id),
      agent_id: Identity.agent("a-" <> id),
      principal_id: Identity.principal("p-" <> id),
      capability_id: "Cap.#{id}",
      fingerprint: "fp-" <> id,
      consequence: :observe,
      status: :pending,
      standing: :observed,
      recorded_at: ~U[2026-01-01 00:00:00Z],
      actuation_id: "act-" <> id,
      idempotency_key: "idem-" <> id,
      input_digest: "sha256:" <> Base.encode16(:crypto.hash(:sha256, id), case: :lower),
      intended_effect: %{capability_id: "Cap.#{id}"},
      logical_clock: clock
    }
    |> Binding.bind(key: nil)
  end

  defp ids({:ok, bases}), do: Enum.map(bases, & &1.receipt_id)

  defp ext(id), do: Identity.external(Identity.runtime(id))

  test "order is by logical_clock regardless of input permutation" do
    rs = [receipt("r-c", 3), receipt("r-a", 1), receipt("r-b", 2)]
    expected = [ext("r-a"), ext("r-b"), ext("r-c")]

    for perm <- [rs, Enum.reverse(rs), Enum.shuffle(rs)] do
      assert ids(Replay.basis_set(perm)) == expected
    end
  end

  test "equal clocks tie-break on receipt_id, so every permutation yields one order" do
    rs = [receipt("r-z", 5), receipt("r-m", 5), receipt("r-b", 5), receipt("r-q", 5)]
    expected = ids(Replay.basis_set(rs))
    assert length(expected) == 4

    for perm <- [Enum.reverse(rs), Enum.shuffle(rs), Enum.shuffle(rs)] do
      assert ids(Replay.basis_set(perm)) == expected
    end

    assert expected == Enum.sort(expected)
  end

  test "receipts without a clock sort after every clocked receipt, deterministically" do
    rs = [receipt("r-n2", nil), receipt("r-k", 9), receipt("r-n1", nil), receipt("r-j", 0)]

    for perm <- [rs, Enum.reverse(rs), Enum.shuffle(rs)] do
      assert ids(Replay.basis_set(perm)) ==
               [ext("r-j"), ext("r-k"), ext("r-n1"), ext("r-n2")]
    end
  end

  test "duplicate receipt ids are refused with a typed error, not deduplicated" do
    a = receipt("r-dup", 1)
    other = receipt("r-other", 2)

    assert {:error, %{code: :duplicate_receipts, detail: detail}} =
             Replay.basis_set([a, other, a])

    assert detail =~ "r-dup"

    # Same id with different content is still a duplicate identity.
    clash = %{receipt("r-dup", 7) | fingerprint: "other-fp"}
    assert {:error, %{code: :duplicate_receipts}} = Replay.basis_set([a, clash])
  end

  test "an unreplayable member still refuses the whole set" do
    thin = %{receipt("r-thin", 2) | actuation_id: nil}

    assert {:error, %{code: :insufficient_replay_identity}} =
             Replay.basis_set([receipt("r-ok", 1), thin])
  end
end
