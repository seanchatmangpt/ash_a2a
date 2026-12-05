# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2AApikeyPrincipal12Test do
  use ExUnit.Case, async: true

  alias AshA2A.Transport.Principal

  defp wrapped(inner), do: %{scheme: "k", identity: inner}
  defp meta(inner), do: %{"a2a.auth" => wrapped(inner)}

  defp keyed(id), do: %{scheme_kind: :key, authenticated: true, identity: id, sub: id}
  defp anon_key, do: %{scheme_kind: :key, authenticated: true}

  test "different key ids map to different owners" do
    refute Principal.from_metadata(meta(keyed("a"))) == Principal.from_metadata(meta(keyed("b")))
  end

  test "same key id maps to the same owner" do
    assert Principal.from_metadata(meta(keyed("a"))) == Principal.from_metadata(meta(keyed("a")))
    assert Principal.from_metadata(meta(keyed("a"))) == "sub:a"
  end

  test "unidentified key callers never share an owner with identified ones" do
    owner = Principal.from_metadata(meta(anon_key()))
    assert "key_unidentified:" <> _ = owner
    refute owner == Principal.from_metadata(meta(keyed("a")))
    refute owner == Principal.from_metadata(meta(keyed("key_unidentified")))
  end

  test "wire (string-keyed) shape resolves like the atom-keyed one" do
    wire = %{"a2a.auth" => %{"identity" => %{"identity" => %{"sub" => "a"}}}}
    assert Principal.from_metadata(wire) == "sub:a"
  end
end
