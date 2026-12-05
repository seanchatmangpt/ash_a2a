# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc30RevocationFloorTest do
  @moduledoc """
  Regression: `InMemory.prune/1` must keep the `not_before` revocation floor of a
  key whose reissued grant has expired, otherwise the revoked long-lived
  authority (A1) verifies again once a write prunes the expired A2 entry.
  Real broker process, real wall-clock expiry observed by bounded poll.
  """

  use ExUnit.Case, async: true

  import AshA2A.TestSupport.Eventually

  alias AshA2A.{Authority, Identity}
  alias AshA2A.Authority.Broker.InMemory

  defp start_broker! do
    name = :"errc30_revocation_floor_#{System.unique_integer([:positive])}"
    {:ok, _pid} = start_supervised(%{id: name, start: {InMemory, :start_link, [[name: name]]}})
    [name: name]
  end

  test "revoked A1 stays refused after reissued A2 expires and a write prunes" do
    opts = start_broker!()
    subject = Identity.principal("errc30-floor-subject")
    cap = "widgets:write"
    token = Authority.grant_token_id(subject, cap)

    long = DateTime.add(DateTime.utc_now(), 3600, :second)
    assert {:ok, a1} = InMemory.issue(subject, cap, [token_id: token, expires_at: long] ++ opts)
    assert :ok = InMemory.revoke(a1, opts)

    short = DateTime.add(DateTime.utc_now(), 150, :millisecond)

    assert {:ok, a2} =
             InMemory.issue(subject, cap, [token_id: token, expires_at: short] ++ opts)

    assert {:ok, ^a2} = InMemory.verify(a2, opts)

    eventually(fn -> not InMemory.granted?(subject, cap, opts) end,
      message: "A2 never expired"
    )

    # A write that prunes the expired A2 entry.
    other = Identity.principal("errc30-floor-other")
    assert {:ok, _} = InMemory.issue(other, "widgets:read", opts)

    refute match?({:ok, _}, InMemory.verify(a1, opts))
    assert {:error, %{reason: :revoked}} = InMemory.verify(a1, opts)
  end

  test "control: a never-revoked authority still verifies after prune writes" do
    opts = start_broker!()
    subject = Identity.principal("errc30-control-subject")
    assert {:ok, auth} = InMemory.issue(subject, "widgets:read", opts)

    other = Identity.principal("errc30-control-other")
    assert {:ok, _} = InMemory.issue(other, "widgets:read", opts)

    assert {:ok, ^auth} = InMemory.verify(auth, opts)
  end
end
