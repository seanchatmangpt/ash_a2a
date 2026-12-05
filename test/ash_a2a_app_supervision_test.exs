# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AppSupervisionTest do
  use ExUnit.Case, async: false

  alias AshA2A.Cluster.DrainManager
  alias AshA2A.Protocol.Plug.SecurityValidators.JwksCacheOwner

  test "JwksCacheOwner is a supervised child of the application tree" do
    children = Supervisor.which_children(AshA2A.Supervisor)

    assert {_id, pid, :worker, _} =
             Enum.find(children, fn {id, _pid, _type, _mods} -> id == JwksCacheOwner end)

    assert is_pid(pid)
    assert Process.whereis(JwksCacheOwner) == pid
    assert :ets.whereis(:a2a_jwks_cache) != :undefined
    # Lazy unlinked start is a no-op: the supervised instance stays the owner.
    assert :ok = JwksCacheOwner.ensure_started()
    assert Process.whereis(JwksCacheOwner) == pid
  end

  test "DrainManager keeps one persistent_term key and erases it on terminate" do
    name = :app_supervision_drain_manager
    key = {DrainManager, :cordoned, name}

    pid =
      start_supervised!(%{
        id: :app_supervision_drain_manager,
        start: {DrainManager, :start_link, [[name: name, install_signal_handler: false]]},
        restart: :temporary
      })

    assert :persistent_term.get(key, :undefined) == false
    assert :persistent_term.get({DrainManager, :cordoned, pid}, :undefined) == :undefined
    assert {:ok, false} = DrainManager.cordoned?(name)

    # Supervisor shutdown delivers an exit signal (:shutdown); only the
    # trapped-exit path runs terminate/2 and erases the key.
    ref = Process.monitor(pid)
    :ok = stop_supervised(:app_supervision_drain_manager)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

    assert :persistent_term.get(key, :undefined) == :undefined
  end
end
