# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2AClearingGateTest do
  # async: false -- the pass-through court mutates :ash_pplan :extra_adapters app env.
  use ExUnit.Case, async: false

  alias AshA2A.{Actuation, Command, Receipt}
  alias AshA2A.Authority.{ClearingGate, Lease}
  alias AshA2A.ReceiptStore.Memory

  @plan "sha256:plan-under-test"

  setup do
    name = :"clearing_store_#{System.unique_integer([:positive])}"
    start_supervised!({Memory, name: name})
    {:ok, store_opts: [name: name]}
  end

  defp command(id, principal) do
    Command.new("Cap.clear",
      command_id: id,
      agent_id: "agent-a",
      principal_id: principal,
      input: %{amount: 10}
    )
  end

  # Real counterparty flow: claim -> pending anchor -> finalize -> commit.
  defp commit_receipt(store_opts, cp_command, stage \\ :final) do
    {:execute, exec_id} = Memory.claim(cp_command, store_opts)
    pending = Receipt.pending(cp_command, exec_id, :change, plan_digest: @plan)

    receipt =
      if stage == :final, do: Receipt.finalize(pending, {:ok, %{done: true}}), else: pending

    :ok = Memory.commit(receipt, store_opts)
    receipt
  end

  # A committed receipt is never overwritten (:receipt_conflict), so a tampered
  # receipt is bound under its own counterparty identity: claim -> pending ->
  # finalize -> tamper -> commit.
  defp commit_tampered(store_opts, cp_command, tamper) do
    {:execute, exec_id} = Memory.claim(cp_command, store_opts)
    pending = Receipt.pending(cp_command, exec_id, :change, plan_digest: @plan)
    receipt = Receipt.finalize(pending, {:ok, %{done: true}})
    tampered = tamper.(receipt)
    :ok = Memory.commit(tampered, store_opts)
    tampered
  end

  defp gate_opts(store_opts, extra \\ []),
    do: Keyword.merge([store_opts: store_opts, plan_digest: @plan], extra)

  defp run(cmd, cp_command, store_opts, extra \\ []) do
    lease = Lease.for_command(cmd)
    ClearingGate.check(cmd, lease, cp_command.command_id, gate_opts(store_opts, extra))
  end

  test "missing counterparty receipt refuses before dispatch", %{store_opts: so} do
    cmd = command("mine-1", "p-1")

    assert {:error, {:refused_clearing, :counterparty_receipt_missing, _}} =
             run(cmd, command("never-stored", "p-1"), so)
  end

  test "tampered receipt digest refuses as invalid binding", %{store_opts: so} do
    cp = command("cp-tamper", "p-1")
    commit_tampered(so, cp, &%{&1 | plan_digest: "sha256:evil"})

    assert {:error, {:refused_clearing, :counterparty_receipt_invalid, {code, _}}} =
             run(command("mine-2", "p-1"), cp, so)

    assert code in [:receipt_binding_field_mismatch, :receipt_binding_digest_mismatch]
  end

  test "cross-tenant receipt reuse refuses as foreign owner", %{store_opts: so} do
    cp = command("cp-foreign", "p-other")
    commit_receipt(so, cp)

    assert {:error, {:refused_clearing, :foreign_owner, _}} =
             run(command("mine-3", "p-1"), cp, so)
  end

  test "non-final stage refuses", %{store_opts: so} do
    cp = command("cp-prepared", "p-1")
    commit_receipt(so, cp, :prepared)

    assert {:error, {:refused_clearing, :stage_mismatch, %{stage: :prepared}}} =
             run(command("mine-4", "p-1"), cp, so)
  end

  test "plan digest mismatch refuses", %{store_opts: so} do
    cp = command("cp-plan", "p-1")
    commit_receipt(so, cp)

    assert {:error, {:refused_clearing, :plan_digest_mismatch, _}} =
             run(command("mine-5", "p-1"), cp, so, plan_digest: "sha256:other")
  end

  test "idempotency key mismatch refuses", %{store_opts: so} do
    cp = command("cp-idem", "p-1")
    commit_receipt(so, cp)

    differing =
      Command.new("Cap.clear",
        command_id: "mine-6",
        agent_id: "agent-a",
        principal_id: "p-1",
        input: %{amount: 99}
      )

    assert {:error, {:refused_clearing, :idempotency_key_mismatch, _}} = run(differing, cp, so)
  end

  test "scope digest mismatch refuses", %{store_opts: so} do
    cp = command("cp-scope", "p-1")
    commit_receipt(so, cp)
    cmd = command("mine-7", "p-1")
    lease = Lease.for_command(%{cmd | capability_id: "Cap.other"})

    assert {:error, {:refused_clearing, :scope_digest_mismatch, _}} =
             ClearingGate.check(cmd, lease, cp.command_id, gate_opts(so))
  end

  test "valid receipt passes the gate and reaches PPlan dispatch (typed missing store)",
       %{store_opts: so} do
    cp = command("cp-ok", "p-1")
    commit_receipt(so, cp)
    cmd = command("mine-8", "p-1")

    # Reaching dispatch without a durable store is PPlan's typed failure, which
    # proves every clearing conjunct passed.
    result = run(cmd, cp, so)
    assert result in [{:error, {:missing_opt, :store}}, {:error, {:unsupported, :ash_pplan}}]

    # Dispatch failure released the claim: the retry reaches dispatch again,
    # not :actuation_in_flight.
    assert ^result = run(cmd, cp, so)
  end

  # Negative control: each tamper leaves EVERY downstream field-clearing conjunct
  # (owner, stage, idempotency, plan digest, scope) satisfied, so a gate weakened
  # to skip `Binding.check/2` would admit it. Only the binding court refuses.
  test "negative control: tampered receipts pass every field conjunct yet are refused",
       %{store_opts: so} do
    cmd = command("mine-nc", "p-1")
    actuation = Actuation.identity(cmd)

    flip = fn <<c, rest::binary>> -> <<if(c == ?0, do: ?1, else: ?0), rest::binary>> end

    break_link = fn receipt ->
      head = List.last(receipt.binding.links)
      [prefix, hex] = String.split(head.digest, ":", parts: 2)

      links =
        List.replace_at(receipt.binding.links, -1, %{head | digest: prefix <> ":" <> flip.(hex)})

      %{receipt | binding: %{receipt.binding | links: links}}
    end

    tampers = [
      {"cp-nc-link", break_link},
      {"cp-nc-input", &%{&1 | input_digest: "sha256:forged-input"}}
    ]

    for {cp_id, tamper} <- tampers do
      cp = command(cp_id, "p-1")
      tampered = commit_tampered(so, cp, tamper)

      # Weakened-gate witness: the field conjuncts the gate checks after binding hold.
      assert tampered.principal_id == cmd.principal_id
      assert tampered.plan_digest == @plan
      assert tampered.idempotency_key == actuation.idempotency_key

      assert {:error, {:refused_clearing, :counterparty_receipt_invalid, {code, _}}} =
               run(cmd, cp, so)

      assert code in [:receipt_binding_field_mismatch, :receipt_binding_digest_mismatch]
    end

    # Refusal happened before any actuation claim: the effect is still claimable.
    assert :proceed = Memory.claim_actuation(actuation, cmd, so)
  end

  describe "pass-through to a real AshPPlan dispatch" do
    @dets AshPPlan.Reactor.Durable.Store.Dets

    defmodule PassAdapter do
      @moduledoc false
      @behaviour AshPPlan.Reactor.Adapter

      defmodule Step do
        @moduledoc false
        use Reactor.Step
        def run(_args, _ctx, _opts), do: {:ok, :cleared_effect}
      end

      @impl true
      def id, do: :clearing_gate_pass_fx
      @impl true
      def available?, do: true
      @impl true
      def ops, do: [:process_prepare]
      @impl true
      def step(op, options) do
        AshPPlan.Reactor.Adapter.resolve(__MODULE__, %{process_prepare: {Step, []}}, op, options)
      end
    end

    test "cleared command completes a real minimal plan on a durable store", %{store_opts: so} do
      if AshA2A.Providers.PPlan.available?() do
        previous = Application.get_env(:ash_pplan, :extra_adapters, %{})

        Application.put_env(
          :ash_pplan,
          :extra_adapters,
          Map.put(Map.new(previous), :clearing_gate_pass_fx, PassAdapter)
        )

        uniq = System.unique_integer([:positive])
        path = Path.join(System.tmp_dir!(), "a2a-clearing-pass-#{uniq}")
        dets_name = :"clearing_dets_#{uniq}"

        on_exit(fn ->
          Application.put_env(:ash_pplan, :extra_adapters, previous)
          File.rm(path)
          File.rm(path <> ".tmp")
        end)

        {:ok, store} = @dets.start_link(path: path, name: dets_name)
        Process.unlink(store)

        {:ok, model} =
          AshPPlan.Workflow.Model.new(
            name: "clearing_pass",
            goal: "clearing_pass",
            tasks: [[id: :prepare, capability: "Process.Prepare", depends_on: []]]
          )

        bindings = %{
          prepare: %AshPPlan.Realization{
            capability: "Process.Prepare",
            provider: :clearing_gate_pass_fx,
            binding: %{
              adapter: :clearing_gate_pass_fx,
              op: AshPPlan.Realization.op_for("Process.Prepare")
            },
            options: []
          }
        }

        cp = command("cp-pass", "p-1")
        commit_receipt(so, cp)
        cmd = command("mine-pass", "p-1")

        assert {:ok, :completed, _result} =
                 run(cmd, cp, so,
                   model: model,
                   bindings: bindings,
                   dispatch_opts: [store: dets_name, store_module: @dets]
                 )

        # The durable run exists, keyed by the command id (no task id on the command).
        run_id = AshA2A.Identity.external(cmd.task_id || cmd.command_id)

        assert %{} =
                 AshPPlan.Reactor.Durable.Engine.fetch(dets_name, run_id, store_module: @dets)
      else
        assert {:error, {:unsupported, :ash_pplan}} =
                 run(command("mine-pass", "p-1"), command("x", "p-1"), so)
      end
    end
  end

  test "completed effect returns the prior receipt without dispatching", %{store_opts: so} do
    cp = command("cp-dup", "p-1")
    cp_receipt = commit_receipt(so, cp)
    cmd = command("mine-9", "p-1")
    actuation = Actuation.identity(cmd)

    # A prior command already actuated this exact effect.
    prior = command("prior-1", "p-1")
    {:execute, exec} = Memory.claim(prior, so)
    assert :proceed = Memory.claim_actuation(actuation, prior, so)
    done = Receipt.pending(prior, exec, :change) |> Receipt.finalize({:ok, %{done: true}})
    :ok = Memory.commit(done, so)
    assert :ok = Memory.commit_actuation(actuation, done, so)

    assert {:ok, :duplicate, %Receipt{}} = run(cmd, cp, so)
    assert cp_receipt.idempotency_key == actuation.idempotency_key
  end

  test "concurrent in-flight actuation refuses", %{store_opts: so} do
    cp = command("cp-flight", "p-1")
    commit_receipt(so, cp)
    cmd = command("mine-10", "p-1")
    holder = command("holder-1", "p-1")
    {:execute, _} = Memory.claim(holder, so)
    assert :proceed = Memory.claim_actuation(Actuation.identity(cmd), holder, so)

    assert {:error, {:refused_clearing, :actuation_refused, :actuation_in_flight}} =
             run(cmd, cp, so)
  end
end
