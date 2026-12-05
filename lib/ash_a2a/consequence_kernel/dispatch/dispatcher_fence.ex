# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Dispatch.DispatcherFence do
  @moduledoc """
  Process-local admission token for the Dispatcher.

  The token lives in the calling process's dictionary: it is NOT inherited by spawned
  processes or `Task`s. `enter/1` restores the prior state in `after`, so a raising function
  never leaves the token set. To carry admission into a Task, capture it explicitly and
  re-enter with `with_fence/2`:

      admitted = DispatcherFence.admitted?()
      Task.async(fn -> DispatcherFence.with_fence(admitted, fn -> work() end) end)
  """
  @token_key {__MODULE__, :token}

  @doc "Runs `fun` with the fence token set; the prior state is restored in `after`."
  @spec enter((-> result)) :: result when result: var
  def enter(fun) when is_function(fun, 0) do
    prior = Process.get(@token_key)
    Process.put(@token_key, true)

    try do
      fun.()
    after
      if prior, do: Process.put(@token_key, prior), else: Process.delete(@token_key)
    end
  end

  @doc """
  Runs `fun` inside the fence when `admitted` is `true` (an explicitly propagated value from
  `admitted?/0` in the parent process); otherwise runs it unfenced.
  """
  @spec with_fence(boolean(), (-> result)) :: result when result: var
  def with_fence(true, fun) when is_function(fun, 0), do: enter(fun)
  def with_fence(false, fun) when is_function(fun, 0), do: fun.()

  @doc "True when the calling process is inside `enter/1`."
  @spec admitted?() :: boolean()
  def admitted?, do: Process.get(@token_key) == true
end
