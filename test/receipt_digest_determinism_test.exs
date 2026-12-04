defmodule AshA2A.ReceiptDigestDeterminismTest do
  use ExUnit.Case, async: true

  alias AshA2A.Evidence.Class
  alias AshA2A.Receipts.Verifier

  # Mutation note: if `Class.digest/1` dropped `:deterministic` from
  # term_to_binary, the nested/large-map equalities below are the ones that
  # can diverge across insertion orders; if it canonicalised lists, the
  # refute on list order would fail.

  test "digests are insertion-order independent for nested and large maps" do
    pairs = for i <- 1..200, do: {"k#{i}", %{"n#{i}" => [i, {:t, i}], "z" => i, "a" => -i}}
    forward = Map.new(pairs)
    backward = Map.new(Enum.reverse(pairs))
    shuffled = Map.new(Enum.shuffle(pairs))

    assert Class.digest(forward) == Class.digest(backward)
    assert Class.digest(forward) == Class.digest(shuffled)

    # Same structure inside tuples and structs-as-maps, grown by incremental put.
    grown = Enum.reduce(Enum.reverse(pairs), %{}, fn {k, v}, acc -> Map.put(acc, k, v) end)
    assert Class.digest({:wrap, forward, 1}) == Class.digest({:wrap, grown, 1})
  end

  test "digest is order-sensitive over lists and keyword lists (injective encoding)" do
    refute Class.digest([{"a", 1}, {"b", 2}]) == Class.digest([{"b", 2}, {"a", 1}])
    refute Class.digest(a: 1, b: 2) == Class.digest(b: 2, a: 1)
    refute Class.digest([{"a", 1}]) == Class.digest(%{"a" => 1})
  end

  test "digest is pinned to sha256 over deterministic term_to_binary" do
    # %{"a" => 1} encodes as MAP_EXT(1) STRING-BINARY "a" SMALL_INT 1.
    bin = <<131, 116, 0, 0, 0, 1, 109, 0, 0, 0, 1, 97, 97, 1>>
    assert :erlang.term_to_binary(%{"a" => 1}, [:deterministic]) == bin

    assert Class.digest(%{"a" => 1}) ==
             "sha256:" <> Base.encode16(:crypto.hash(:sha256, bin), case: :lower)
  end

  test "digest distinguishes different content" do
    refute Class.digest(%{"a" => 1}) == Class.digest(%{"a" => 2})
    refute Class.digest(%{"a" => 1}) == Class.digest(%{"b" => 1})
  end

  test "strict ok? fails on missing standing; lenient passes" do
    findings = Verifier.verify_text("# R\n\nbody\n", "r.md", root: System.tmp_dir!())
    assert Enum.any?(findings, &(&1.code == :standing_missing))
    assert Verifier.ok?(findings, strict: false)
    refute Verifier.ok?(findings, strict: true)
  end
end
