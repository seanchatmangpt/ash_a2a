defmodule AshA2A.Errc16JSONGuardTest do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.JSONGuard

  defp nest(n), do: String.duplicate("[", n) <> String.duplicate("]", n)

  test "depth exactly at the cap decodes; one deeper is refused" do
    assert {:ok, _} = JSONGuard.decode(nest(64))
    assert JSONGuard.decode(nest(65)) == {:error, {:nesting_exceeded, 64}}
  end

  test "custom max_depth is honoured and echoed in the error" do
    assert JSONGuard.decode("[[1]]", 1) == {:error, {:nesting_exceeded, 1}}
    assert JSONGuard.decode("[[1]]", 2) == {:ok, [[1]]}
    assert JSONGuard.decode(~s({"a":{"b":1}}), 2) == {:ok, %{"a" => %{"b" => 1}}}
  end

  test "brackets inside strings (including escaped quotes) do not count" do
    assert JSONGuard.decode(~s(["[[[[[["]), 1) == {:ok, ["[[[[[["]}
    assert JSONGuard.decode(~s(["\\"[[[["]), 1) == {:ok, ["\"[[[["]}
  end

  test "siblings do not accumulate depth" do
    assert JSONGuard.decode("[[1],[2],[3]]", 2) == {:ok, [[1], [2], [3]]}
  end

  test "malformed JSON within depth yields Jason.DecodeError" do
    assert {:error, %Jason.DecodeError{}} = JSONGuard.decode("{")
    assert {:error, %Jason.DecodeError{}} = JSONGuard.decode("")
  end

  test "within_depth? clamps stray closers at zero" do
    assert JSONGuard.within_depth?("]]]]", 1)
    assert JSONGuard.within_depth?("]][", 1)
    refute JSONGuard.within_depth?("[[", 1)
  end
end
