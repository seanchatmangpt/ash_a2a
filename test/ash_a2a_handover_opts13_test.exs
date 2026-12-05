# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HandoverOpts13Test do
  @moduledoc """
  `Handover.rehydrate/3` promises `{:ok, _} | {:error, [map]}`: invalid
  `:max_pages` / `:store_timeout_ms` must come back as a typed error entry,
  never an `ArgumentError`. Options are validated before the store is touched,
  so a real (unseeded) ETS store module suffices. No sleeps.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Cluster.Handover
  alias AshA2A.Protocol.TaskStore

  defp store, do: {TaskStore.ETS, :handover13_never_touched}
  defp resume, do: fn _task, _frame -> {:ok, :done} end

  for key <- [:max_pages, :store_timeout_ms], bad <- [0, -1, 1.5, "10", nil, :infinity] do
    test "rehydrate/3 returns typed error for #{key}: #{inspect(bad)}" do
      assert {:error, [%{task_id: nil, reason: {:invalid_option, unquote(key)}}]} =
               Handover.rehydrate(store(), resume(), [{unquote(key), unquote(Macro.escape(bad))}])
    end
  end

  test "list_checkpointed/2 still raises for direct callers" do
    assert_raise ArgumentError, fn ->
      Handover.list_checkpointed(store(), max_pages: 0)
    end
  end
end
