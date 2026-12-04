defmodule AshA2A.ReceiptDigestDeterminismTest do
  use ExUnit.Case, async: true

  alias AshA2A.Evidence.Class
  alias AshA2A.Receipts.Verifier

  test "digests are insertion-order independent for large maps" do
    pairs = for i <- 1..200, do: {"k#{i}", i}
    a = Map.new(pairs)
    b = Map.new(Enum.reverse(pairs))
    assert Class.digest(a) == Class.digest(b)
  end

  test "digest distinguishes different content" do
    refute Class.digest(%{"a" => 1}) == Class.digest(%{"a" => 2})
    refute Class.digest(%{"a" => 1}) == Class.digest(%{"b" => 1})
  end

  test "strict ok? fails on missing standing; lenient passes" do
    findings = Verifier.verify_text("# R\n\nbody\n", "r.md", root: System.tmp_dir!())
    assert Enum.any?(findings, &(&1.code == :standing_missing))
    assert Verifier.ok?(findings)
    refute Verifier.ok?(findings, strict: true)
  end
end
