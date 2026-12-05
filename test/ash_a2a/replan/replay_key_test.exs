# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Replan.ReplayKeyTest do
  use ExUnit.Case, async: true

  alias AshA2A.Replan.ReplayKey

  test "deterministic 64-char lowercase sha256 hex digest" do
    key = ReplayKey.build("s", :p, 1)

    assert key == ReplayKey.build("s", :p, 1)
    assert is_binary(key)
    assert byte_size(key) == 64
    assert key =~ ~r/\A[0-9a-f]{64}\z/
  end

  test "distinct subject, provider, or attempt inputs yield distinct keys" do
    base = ReplayKey.build("s", :p, 1)

    refute ReplayKey.build("s2", :p, 1) == base
    refute ReplayKey.build("s", :p2, 1) == base
    refute ReplayKey.build("s", :p, 2) == base
    refute ReplayKey.build("s", :p, "1") == base
    refute ReplayKey.build(:s, :p, 1) == base
    refute ReplayKey.build("ab", "c", 1) == ReplayKey.build("a", "bc", 1)
  end
end
