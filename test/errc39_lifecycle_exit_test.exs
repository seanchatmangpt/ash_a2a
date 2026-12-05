# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc39LifecycleExitTest do
  @moduledoc """
  ERRC-39: lifecycle exits are classified by GenServer.call shape. A bare
  :timeout/:killed from a user stream fn is -32603; call-wrapped lifecycle
  reasons are -32000.
  """
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Plug.SSE

  @call {GenServer, :call, [:x, :y, 5000]}

  test "bare :timeout and :killed (user exits) are -32603" do
    assert %{code: -32_603} = SSE.exit_error(:timeout)
    assert %{code: -32_603} = SSE.exit_error(:killed)
  end

  test "call-wrapped timeout is -32000" do
    assert %{code: -32_000} = SSE.exit_error({:timeout, @call})
  end

  test "call-wrapped :normal is -32000" do
    assert %{code: -32_000} = SSE.exit_error({:normal, @call})
  end

  test "call-wrapped :nodedown and nested shutdown are -32000" do
    assert %{code: -32_000} = SSE.exit_error({{:nodedown, :n@h}, @call})
    assert %{code: -32_000} = SSE.exit_error({{:shutdown, :x}, @call})
  end

  test "bare :noproc stays lifecycle, :agent_gone stays internal" do
    assert %{code: -32_000} = SSE.exit_error(:noproc)
    assert %{code: -32_603} = SSE.exit_error(:agent_gone)
  end
end
