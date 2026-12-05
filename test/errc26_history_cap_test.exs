defmodule AshA2A.Errc26HistoryCapTest do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Message
  alias AshA2A.Protocol.Task.Generation

  defp msgs(n), do: for(i <- 1..n, do: %Message{role: :user, parts: [], message_id: "m#{i}"})

  test "within the cap the history is unchanged" do
    h = msgs(4)
    assert Generation.cap_history(h, 4) == h
  end

  test "over the cap keeps first message, a marker, and the newest entries" do
    out = Generation.cap_history(msgs(10), 5)

    assert length(out) == 5
    assert Enum.map(out, & &1.message_id) == ["m1", nil, "m8", "m9", "m10"]
    assert Enum.at(out, 1).metadata["ash_a2a_history_truncated"] == 6
  end

  test "re-capping folds the prior marker count instead of stacking markers" do
    once = Generation.cap_history(msgs(10), 5)
    twice = Generation.cap_history((once ++ msgs(3)) |> Enum.map(& &1), 5)

    markers = Enum.filter(twice, &Map.has_key?(&1.metadata || %{}, "ash_a2a_history_truncated"))
    assert length(markers) == 1
    assert hd(twice).message_id == "m1"
    assert length(twice) == 5
  end
end
