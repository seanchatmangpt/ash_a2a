# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc28RevokedCapTest do
  # async: false -- the cap is read from Application env (global state).
  use ExUnit.Case, async: false

  alias AshA2A.{Authority, Identity}
  alias AshA2A.Authority.Broker.InMemory

  @cap 3

  setup do
    prior = Application.fetch_env(:ash_a2a, InMemory)
    Application.put_env(:ash_a2a, InMemory, max_revoked: @cap)

    on_exit(fn ->
      case prior do
        {:ok, v} -> Application.put_env(:ash_a2a, InMemory, v)
        :error -> Application.delete_env(:ash_a2a, InMemory)
      end
    end)

    name = :"errc28_broker_#{System.unique_integer([:positive])}"
    start_supervised!({InMemory, name: name})
    {:ok, name: name}
  end

  defp issue!(name, n) do
    subject = Identity.principal("errc28-subject-#{n}")
    {:ok, authority} = InMemory.issue(subject, "errc28:cap-#{n}", name: name)
    {subject, authority}
  end

  test "revocations up to the cap succeed and verify refuses them", %{name: name} do
    for n <- 1..@cap do
      {_s, a} = issue!(name, n)
      assert :ok = InMemory.revoke(a, name: name)
      assert {:error, %{reason: :revoked}} = InMemory.verify(a, name: name)
    end
  end

  test "past the cap a new revocation is refused with a typed error, not dropped",
       %{name: name} do
    revoked = for n <- 1..@cap, do: elem(issue!(name, n), 1)
    Enum.each(revoked, fn a -> assert :ok = InMemory.revoke(a, name: name) end)

    {_subject, extra} = issue!(name, @cap + 1)

    assert {:error, %{reason: :revoked_set_full, max_revoked: @cap} = err} =
             InMemory.revoke(extra, name: name)

    assert err.token_id == extra.token_id

    # The refused revocation did not take effect, and is not pretended to have:
    # the grant still stands and the authority still verifies.
    assert {:ok, _} = InMemory.verify(extra, name: name)

    # Previously recorded revocations were not evicted to make room.
    Enum.each(revoked, fn a ->
      assert {:error, %{reason: :revoked}} = InMemory.verify(a, name: name)
    end)
  end

  test "re-revoking an already revoked token at the cap is idempotent", %{name: name} do
    revoked = for n <- 1..@cap, do: elem(issue!(name, n), 1)
    Enum.each(revoked, fn a -> assert :ok = InMemory.revoke(a, name: name) end)

    assert :ok = InMemory.revoke(hd(revoked), name: name)
    assert {:error, %{reason: :revoked}} = InMemory.verify(hd(revoked), name: name)
  end

  test "revocation state is per broker: a second broker has its own cap budget",
       %{name: name} do
    revoked = for n <- 1..@cap, do: elem(issue!(name, n), 1)
    Enum.each(revoked, fn a -> assert :ok = InMemory.revoke(a, name: name) end)

    other = :"errc28_broker_other_#{System.unique_integer([:positive])}"
    start_supervised!(Supervisor.child_spec({InMemory, name: other}, id: :other_broker))

    {_s, a} = issue!(other, 100)
    assert :ok = InMemory.revoke(a, name: other)
    assert {:error, %{reason: :revoked}} = InMemory.verify(a, name: other)
  end
end
