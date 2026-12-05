# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc22StoresTest do
  @moduledoc """
  ERRC-22 store courts. Real processes, real files, assertions on final state.

    * ReceiptStore.Memory: actuation commit is fenced by command id, release is
      owner-only, a committed receipt is never overwritten.
    * EffectClaimStore.File: a corrupt file refuses and is never overwritten.
    * Protocol.TaskStore.ETS: concurrent stale-generation writers never regress
      the stored generation.
    * PreparedEffectStore.Journal: completing twice is a typed refusal.
  """
  use ExUnit.Case, async: false

  alias AshA2A.{Actuation, Command, Identity, Receipt}
  alias AshA2A.ConsequenceKernel.Claims.EffectClaim
  alias AshA2A.ConsequenceKernel.EffectClaimStore.File, as: ClaimFile
  alias AshA2A.ConsequenceKernel.KeyCustody.HmacSha256
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Journal
  alias AshA2A.Protocol.Task, as: ProtoTask
  alias AshA2A.Protocol.TaskStore.ETS, as: TaskETS
  alias AshA2A.ReceiptStore.Memory

  # ---------------------------------------------------------------- (a)

  describe "ReceiptStore.Memory actuation fencing" do
    setup do
      name = :"errc22_mem_#{System.unique_integer([:positive])}"
      start_supervised!({Memory, name: name})
      {:ok, name: name}
    end

    defp command(n) do
      Command.new("cap.errc22",
        command_id: "errc22-cmd-#{n}-#{System.unique_integer([:positive])}",
        agent_id: "agent-1",
        principal_id: "principal-1",
        input: %{"n" => n}
      )
    end

    defp actuation do
      u = System.unique_integer([:positive])

      %Actuation{
        actuation_id: Identity.actuation("act-#{u}"),
        idempotency_key: Identity.idempotency("idem-#{u}"),
        effect_digest: "ed-#{u}",
        input_digest: "id-#{u}",
        external_token?: false
      }
    end

    defp receipt_for(%Command{} = cmd, exec_id, tag) do
      %Receipt{
        receipt_id: Identity.runtime("rcpt-#{tag}-#{System.unique_integer([:positive])}"),
        command_id: cmd.command_id,
        execution_id: exec_id,
        agent_id: cmd.agent_id,
        principal_id: cmd.principal_id,
        capability_id: cmd.capability_id,
        fingerprint: cmd.fingerprint,
        consequence: :evidence_only,
        status: :succeeded,
        standing: :admitted,
        recorded_at: DateTime.utc_now()
      }
    end

    test "commit by a non-claimant command is refused and the claim stays open", %{name: name} do
      owner = command(1)
      intruder = command(2)
      act = actuation()

      assert {:execute, owner_exec} = Memory.claim(owner, name: name)
      assert {:execute, intruder_exec} = Memory.claim(intruder, name: name)
      assert :proceed = Memory.claim_actuation(act, owner, name: name)

      assert {:error, _} =
               Memory.commit_actuation(act, receipt_for(intruder, intruder_exec, "bad"),
                 name: name
               )

      # Final state: the effect is still in flight for the owner, not committed.
      assert {:error, :actuation_in_flight} = Memory.claim_actuation(act, intruder, name: name)

      good = receipt_for(owner, owner_exec, "good")
      assert :ok = Memory.commit_actuation(act, good, name: name)

      assert {:duplicate, %{receipt_id: id}} = Memory.claim_actuation(act, intruder, name: name)
      assert id == good.receipt_id
    end

    test "a committed actuation receipt is never overwritten", %{name: name} do
      owner = command(3)
      act = actuation()
      assert {:execute, exec} = Memory.claim(owner, name: name)
      assert :proceed = Memory.claim_actuation(act, owner, name: name)

      first = receipt_for(owner, exec, "first")
      second = receipt_for(owner, exec, "second")
      assert :ok = Memory.commit_actuation(act, first, name: name)

      _ = Memory.commit_actuation(act, second, name: name)

      assert {:duplicate, %{receipt_id: id}} = Memory.claim_actuation(act, owner, name: name)
      assert id == first.receipt_id
    end

    test "release_actuation is owner-only", %{name: name} do
      owner = command(4)
      other = command(5)
      act = actuation()
      assert {:execute, _} = Memory.claim(owner, name: name)
      assert {:execute, _} = Memory.claim(other, name: name)
      assert :proceed = Memory.claim_actuation(act, owner, name: name)

      _ = Memory.release_actuation(act, name: name, command_id: other.command_id)
      assert {:error, :actuation_in_flight} = Memory.claim_actuation(act, other, name: name)

      assert :ok = Memory.release_actuation(act, name: name, command_id: owner.command_id)
      assert :proceed = Memory.claim_actuation(act, other, name: name)
    end
  end

  # ---------------------------------------------------------------- (b)

  describe "EffectClaimStore.File with a corrupt file" do
    test "refuses every operation and leaves the corrupt bytes untouched" do
      dir = Path.join(System.tmp_dir!(), "errc22_claims_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      path = Path.join(dir, "claims.bin")
      corrupt = "not an erlang term \x00\x01garbage"
      File.write!(path, corrupt)

      store = start_supervised!({ClaimFile, path: path})

      claim = %EffectClaim{
        claim_id: "c-1",
        request_id: "r-1",
        effect_id: "e-1",
        prepared_digest: "pd",
        subject_digest: "sd",
        owner: "o",
        state: :claimed,
        issued_at_ms: 1,
        mac: "m"
      }

      assert {:error, :claims_corrupt} = ClaimFile.put(store, claim)
      assert {:error, :claims_corrupt} = ClaimFile.fetch(store, "c-1")
      assert {:error, :claims_corrupt} = ClaimFile.fetch_effect(store, "e-1")
      assert {:error, :claims_corrupt} = ClaimFile.transition(store, "c-1", :claimed, :doing)
      assert {:error, :claims_corrupt} = ClaimFile.append_receipt(store, "c-1", %{"a" => 1})

      assert File.read!(path) == corrupt
      refute File.exists?(path <> ".tmp")
    end
  end

  # ---------------------------------------------------------------- (c)

  describe "TaskStore.ETS generation monotonicity" do
    test "concurrent stale-generation writers never regress the stored generation" do
      table = :"errc22_tasks_#{System.unique_integer([:positive])}"
      start_supervised!({TaskETS, name: table})
      n = 50

      task = fn gen ->
        %ProtoTask{id: "tsk-race", context_id: "ctx", status: nil, generation: gen}
      end

      :ok = TaskETS.put(table, task.(1))
      parent = self()

      pids =
        for gen <- Enum.shuffle(1..n) do
          spawn_link(fn ->
            :ok = TaskETS.put(table, task.(gen))
            send(parent, {:done, self()})
          end)
        end

      for pid <- pids, do: assert_receive({:done, ^pid}, 5_000)

      assert {:ok, %ProtoTask{generation: ^n}} = TaskETS.get(table, "tsk-race")

      # A later stale write is a no-op and the stored generation holds at max.
      assert :ok = TaskETS.put(table, task.(3))
      assert {:ok, %ProtoTask{generation: ^n}} = TaskETS.get(table, "tsk-race")
    end
  end

  # ---------------------------------------------------------------- (d)

  describe "PreparedEffectStore.Journal complete" do
    test "completing twice is a typed refusal and the first outcome stands" do
      dir =
        Path.join([
          Mix.Project.build_path(),
          "durable_courts",
          "errc22_journal_#{System.unique_integer([:positive])}"
        ])

      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, h} = Journal.open(dir, {HmacSha256, [key: String.duplicate("k", 32)]})

      d = "digest-errc22"
      assert :ok = Journal.put(h, %{digest: d, bytes: "b", tag: "t", state: :prepared})
      assert :ok = Journal.transition(h, d, :prepared, :claimed)
      assert :ok = Journal.transition(h, d, :claimed, :applying)
      assert :ok = Journal.transition(h, d, :applying, :completed)

      assert :ok = Journal.complete(h, d, :first_outcome)
      assert {:error, reason} = Journal.complete(h, d, :second_outcome)
      assert is_atom(reason)

      assert {:ok, %{outcome: :first_outcome}} = Journal.fetch(h, d)
    end
  end
end
