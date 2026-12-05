# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc38StoreChunkExitTest do
  @moduledoc """
  ERRC-38: `Runtime.wrap_stream/4` must not swallow an agent exit while storing
  a chunk. A dead agent propagates the exit to the consumer (so the transport
  can answer typed UNAVAILABLE); a stream enumerated inside the agent itself
  (`server == self()`) still completes, since it never calls the agent.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Agent.Runtime
  alias AshA2A.Protocol.Part

  defp dead_pid do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    pid
  end

  test "a dead agent's exit propagates out of the wrapped stream" do
    parts = Enum.map(1..3, &Part.Text.new("c#{&1}"))
    stream = Runtime.wrap_stream(parts, dead_pid(), "task-dead", "art-1")

    assert {:noproc, _} = catch_exit(Enum.to_list(stream))
  end

  test "a stream enumerated inside the agent process itself still completes" do
    parts = Enum.map(1..3, &Part.Text.new("c#{&1}"))
    stream = Runtime.wrap_stream(parts, self(), "task-self", "art-2")

    assert Enum.to_list(stream) == parts
    assert Runtime.chunk_generation("task-self") == nil
    assert Runtime.chunk_last?("task-self")
  end
end
