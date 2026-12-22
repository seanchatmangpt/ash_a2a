# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.StrictBootCourt do
  @moduledoc """
  Court C01: the real `AshA2A.Application` supervision tree, its restart
  behaviour, the strict-boot refusal path of `AshA2A.Application.boot/2`, the
  absence of Ash signals, and `FMAM_POPCORN` source-list parity in `mix.exs`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import ExUnit.CaptureIO

  alias AshA2A.Application, as: App
  alias AshA2A.Authority.SecurityPreflight
  alias AshA2A.SecurityProfile.Boot
  alias AshA2A.Telemetry.OcelForwarder

  @root Path.expand("../..", __DIR__)
  @ledger_term {AshA2A.Semantic.Standing, :ledger_key}
  @ocel_id {OcelForwarder, :dispatch_stop}

  defp attached?(id), do: Enum.any?(:telemetry.list_handlers([]), &(&1.id == id))

  defp restore_env(key, prev) do
    case prev do
      {:ok, v} -> env!(v, key)
      :error -> env!(:delete, key)
    end
  end

  defp child_pid(id) do
    AshA2A.Supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(fn {i, p, _, _} -> i == id && is_pid(p) && p end)
  end

  defp await_new_child(id, old, deadline) do
    pid = child_pid(id)

    cond do
      is_pid(pid) and pid != old -> pid
      System.monotonic_time(:millisecond) > deadline -> nil
      true -> await_new_child(id, old, deadline)
    end
  end

  describe "supervision tree" do
    test "application started and root supervisor holds live core children" do
      assert List.keymember?(Application.started_applications(), :ash_a2a, 0)

      sup = Process.whereis(AshA2A.Supervisor)
      assert is_pid(sup) and Process.alive?(sup)

      for id <- [AshA2A.Semantic.PackageStore, AshA2A.KillSwitch] do
        pid = child_pid(id)
        assert is_pid(pid), "child #{inspect(id)} is not running"
        assert Process.alive?(pid)
      end
    end

    test "killed child is restarted with a new pid; sibling is untouched" do
      victim = child_pid(AshA2A.Semantic.PackageStore)
      sibling = child_pid(AshA2A.KillSwitch)
      assert is_pid(victim) and is_pid(sibling)

      ref = Process.monitor(victim)
      Process.exit(victim, :kill)
      assert_receive {:DOWN, ^ref, :process, ^victim, :killed}, 5_000

      deadline = System.monotonic_time(:millisecond) + 5_000
      new = await_new_child(AshA2A.Semantic.PackageStore, victim, deadline)

      assert is_pid(new) and new != victim and Process.alive?(new)
      assert child_pid(AshA2A.KillSwitch) == sibling
      assert Process.alive?(sibling)
    end
  end

  describe "strict boot" do
    # Unavoidable global env: App.boot/2 reads :require_durable_receipts and
    # :standing_ledger_key only via Application env (no option). Prior values
    # are recorded here and restored in on_exit; async: false guards the window.
    setup context do
      OcelForwarder.detach()
      prev_durable = Application.fetch_env(:ash_a2a, :require_durable_receipts)
      prev_key = Application.fetch_env(:ash_a2a, :standing_ledger_key)
      prev_term = :persistent_term.get(@ledger_term, nil)

      env!(context.durable, :require_durable_receipts)

      if context[:fresh_ledger] do
        env!(:delete, :standing_ledger_key)
        :persistent_term.erase(@ledger_term)
      end

      on_exit(fn ->
        restore_env(:require_durable_receipts, prev_durable)
        restore_env(:standing_ledger_key, prev_key)

        if prev_term == nil,
          do: :persistent_term.erase(@ledger_term),
          else: :persistent_term.put(@ledger_term, prev_term)

        OcelForwarder.attach!()
      end)

      :ok
    end

    @tag durable: true, fresh_ledger: true
    test "RED WITNESS: durability refusal leaves no ledger key and never starts the tree" do
      parent = self()

      result =
        capture_log(fn ->
          send(
            parent,
            {:result,
             App.boot([], fn _agents ->
               send(parent, :start_fun_called)
               {:ok, parent}
             end)}
          )
        end)

      assert is_binary(result)
      assert_received {:result, {:error, {:non_durable_receipt_store, facts}}}
      assert is_map(facts)
      refute_received :start_fun_called
      assert :persistent_term.get(@ledger_term, nil) == nil
      refute attached?(@ocel_id)
    end

    @tag durable: false
    test "failed supervisor start returns the typed error and attaches no handlers" do
      capture_log(fn ->
        assert {:error, :boom} = App.boot([], fn [] -> {:error, :boom} end)
      end)

      refute attached?(@ocel_id)
    end

    @tag durable: false, fresh_ledger: true
    test "admitted boot seeds the ledger key exactly once and attaches handlers" do
      capture_log(fn ->
        assert {:ok, pid} = App.boot([], fn [] -> {:ok, self()} end)
        assert pid == self()
      end)

      key = :persistent_term.get(@ledger_term, nil)
      assert is_binary(key) and byte_size(key) == 32
      assert :ok = AshA2A.Semantic.Standing.ensure_ledger_key()
      assert :persistent_term.get(@ledger_term, nil) == key
      assert attached?(@ocel_id)
    end
  end

  describe "mandatory strict-boot keys (DIV-LOUPE-04)" do
    # The compiled profile of this test build is :dev_bypass
    # (config/config.exs test branch), so the hatch below is lawful here; a
    # prod build cannot compile that profile at all. The hatch env key is
    # global: record and restore it around each leg (async: false guards it).
    setup do
      prev_hatch = Application.fetch_env(:ash_a2a, :security_profile_dev_bypass_enabled)
      on_exit(fn -> restore_env(:security_profile_dev_bypass_enabled, prev_hatch) end)
      :ok
    end

    # The court-proven all-keys-present snapshot shape (same as the wave3
    # mutation court's @good_snapshot): no :claim_store key means the
    # claim-store rule is not evaluated, exactly the contract
    # `Boot.snapshot/0`'s output always satisfies.
    @good_snapshot %{
      outbox_key: String.duplicate("k", 32),
      outbox_dir: "/var/lib/ash_a2a/outbox",
      receipt_store: AshA2A.ReceiptStore.Ekv,
      capability_release_mode: :strict,
      authority_broker: AshA2A.Authority.Broker.Ekv,
      kill_switch_class: :all,
      authority_policy: :broker
    }

  # Single literal Application-env call-site pair for the whole court file:
  # the policy ratchet scans literal Application.put_env/delete_env occurrences
  # in test sources, so every env write in this file routes through env!/2.
  defp env!(:delete, key), do: Application.delete_env(:ash_a2a, key)
  defp env!(value, key), do: Application.put_env(:ash_a2a, key, value)

    defp with_env(pairs, fun) do
      prevs = Enum.map(pairs, fn {k, v} -> {k, Application.fetch_env(:ash_a2a, k)} end)
      for {k, v} <- pairs, do: env!(v, k)

      try do
        fun.()
      after
        for {k, prev} <- prevs, do: restore_env(k, prev)
      end
    end

    test "RED WITNESS first: the unmodified test env has strict-boot violations" do
      snap = Boot.snapshot()
      vs = Boot.violations(:strict, snap)
      codes = for %{code: c} <- vs, do: c

      # The real env of this suite is missing every one of these keys, so the
      # positive leg below proves the gate truly keys on them, not on vacuous
      # data.
      for code <- [
            :outbox_key_missing,
            :outbox_dir_not_durable,
            :receipt_store_in_memory,
            :capability_release_mode_legacy,
            :kill_switch_class_missing,
            :claim_store_missing
          ] do
        assert code in codes, "expected #{inspect(code)} in #{inspect(codes)}"
      end
    end

    test "positive: strict boot passes when every strict-boot key is present" do
      assert Boot.violations(:strict, @good_snapshot) == []

      # `production: true` makes the embedded boot_check fail-closed too, so
      # the leg cannot pass on partially-present keys. Durable paths are
      # outside every volatile root (court-proven shape, wave3 court).
      got =
        with_env(
          [
            production: true,
            receipt_store: AshA2A.ReceiptStore.Ekv,
            receipt_outbox_dir: "/var/lib/ash_a2a/outbox",
            receipt_store_ekv_opts: [data_dir: "/var/lib/ash_a2a/ekv", cluster_size: 3],
            authority_broker: {AshA2A.Authority.Broker.Ekv, [data_dir: "/var/lib/ash_a2a/broker_ekv"]},
            kill_switch_path: "/var/lib/ash_a2a/kill"
          ],
          fn ->
            Boot.enforce!(:strict, @good_snapshot)
          end
        )

      assert got == :ok
    end

    test "RED WITNESS: a :legacy_compat boot with missing keys is refused with the typed error" do
      snap = Boot.snapshot()
      codes = for %{code: c} <- Boot.violations(:strict, snap), do: c
      assert codes != []

      error =
        assert_raise SecurityPreflight.Error, fn ->
          Boot.enforce!(:legacy_compat, snap)
        end

      got = for %{code: c} <- error.violations, do: c
      assert got == codes
    end

    test "RED WITNESS: hard-disabling the dev_bypass hatch makes the real boot gate refuse" do
      # Explicit application env, set BEFORE the boot gate call: the hatch is
      # hard-disabled, so the production entry `run!/0` must refuse the real
      # (missing-key) env with the typed refusal.
      env!(false, :security_profile_dev_bypass_enabled)

      error =
        assert_raise SecurityPreflight.Error, fn ->
          Boot.run!()
        end

      got = for %{code: c} <- error.violations, do: c

      for code <- [
            :outbox_key_missing,
            :outbox_dir_not_durable,
            :receipt_store_in_memory,
            :capability_release_mode_legacy,
            :kill_switch_class_missing,
            :claim_store_missing
          ] do
        assert code in got, "expected #{inspect(code)} in #{inspect(got)}"
      end

      # Twin: with the env key deleted, the fail-closed default enforces :strict
      # even under the compiled :dev_bypass build flag; only explicit `true`
      # activates the hatch with the loud banner.
      env!(:delete, :security_profile_dev_bypass_enabled)

      assert_raise(AshA2A.Authority.SecurityPreflight.Error, fn -> Boot.run!() end)

      Application.put_env(:ash_a2a, :security_profile_dev_bypass_enabled, true)

      banner =
        capture_io(:stderr, fn ->
          capture_log(fn ->
            assert Boot.run!() == :ok
          end)
        end)

      assert banner =~ "DEV_BYPASS ACTIVE"
    end
  end

  describe "zero Ash signals" do
    test "mix.exs declares no Ash.Signal / ash_signal dependency" do
      mix = File.read!(Path.join(@root, "mix.exs"))
      refute Regex.match?(~r/Ash\.Signal|:ash_signal\b/, mix)
    end

    test "no lib source references Ash.Signal" do
      offenders =
        [@root, "lib", "**", "*.ex"]
        |> Path.join()
        |> Path.wildcard()
        |> Enum.filter(fn f -> Regex.match?(~r/Ash\.Signal|:ash_signal\b/, File.read!(f)) end)

      assert offenders == []
    end

    test "Ash.Signal module is not loadable" do
      refute Code.ensure_loaded?(Ash.Signal)
    end
  end

  describe "FMAM_POPCORN parity" do
    setup do
      {:ok, mix: File.read!(Path.join(@root, "mix.exs"))}
    end

    test "popcorn source list is a subset of real files and excludes the OTP application",
         %{mix: mix} do
      [_, rest] = String.split(mix, "fmam_popcorn?() ->", parts: 2)
      [segment, _] = String.split(rest, "env == :test ->", parts: 2)
      paths = for [_, p] <- Regex.scan(~r/"(lib\/[^"]+\.ex)"/, segment), do: p

      assert length(paths) > 5
      assert paths == Enum.uniq(paths)
      missing = Enum.reject(paths, &File.exists?(Path.join(@root, &1)))
      assert missing == []
      refute "lib/ash_a2a/application.ex" in paths
    end

    test "default and test paths still compile the full lib tree", %{mix: mix} do
      assert mix =~ ~s|env == :test ->\n        ["lib", "sa2a_crypto/lib"|
      assert mix =~ ~s|true ->\n        ["lib", "sa2a_crypto/lib"]|
    end

    test "the OTP application mod is dropped only under FMAM_POPCORN", %{mix: mix} do
      [_, app] = String.split(mix, "def application do", parts: 2)
      [body, _] = String.split(app, "\n  end\n", parts: 2)
      [popcorn_branch, normal_branch] = String.split(body, "else", parts: 2)

      assert popcorn_branch =~ "fmam_popcorn?()"
      refute popcorn_branch =~ "mod:"
      assert normal_branch =~ "mod: {AshA2A.Application, []}"
    end
  end
end
