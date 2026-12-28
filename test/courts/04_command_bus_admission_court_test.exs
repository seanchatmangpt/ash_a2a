# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.CommandBusAdmissionCourtTest do
  @moduledoc """
  Court C04: real `AshA2A.CommandBus.run/4` admission, real `KillSwitch`
  GenServer, real ML-DSA-87 leases, real `ReceiptStore.Memory`, real ETS-backed
  `Item` resource. Every refusal is paired with an admitted control over the
  same command shape (RED WITNESS: the gate discriminates, it does not just
  refuse everything), and every refusal asserts that no state changed (no
  Item row, no receipt).

  The `:pplan` path (`AshA2A.Execution.PPlan`) is asserted against the contract
  "an unadmitted command is refused with a typed error tuple and the engine is
  never reached": the refusal is `{:admission_refused, code, detail}`, whereas
  the admitted control falls through to the provider and fails with a
  different (engine-side) reason.
  """

  use ExUnit.Case, async: false

  import AshA2A.Test.MessageHelpers

  alias AshA2A.Authority.Broker.InMemory
  alias AshA2A.Authority.Lease
  alias AshA2A.{Authority, Command, CommandBus, Identity, KillSwitch, ReceiptStore}
  alias AshA2A.Execution.PPlan
  alias AshA2A.Test.Fixture.{Item, ItemDomain}

  @capability "AshA2A.Test.Fixture.Item.create"
  @court_graph_digest "sha512:" <> String.duplicate("01", 64)
  @court_subject %AshA2A.SemanticSubject{
    graph_digest: @court_graph_digest,
    projection_digest: @court_graph_digest,
    manufacturer_digest: @court_graph_digest
  }

  setup do
    # No app-env mutation: this court never forces a receipt-commit failure, so
    # the retry-delay env (read only, no option) is never consulted.
    name = Module.concat(__MODULE__, "Store#{System.unique_integer([:positive])}")
    start_supervised!({ReceiptStore.Memory, name: name})
    %{store_opts: [name: name]}
  end

  # --- real collaborators ----------------------------------------------------

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp command(label, opts \\ []) do
    principal = Identity.principal(unique("subject"))

    authority =
      Keyword.get_lazy(opts, :authority, fn ->
        {:ok, issued} = InMemory.issue(principal, @capability, token_id: unique("tok"))
        issued
      end)

    Command.new(@capability,
      command_id: Keyword.get(opts, :command_id, unique("cmd")),
      agent_id: "court-agent",
      principal_id: principal,
      authority: authority,
      input: %{label: label}
    )
  end

  defp message(label), do: data_message(%{"label" => label})

  defp labels do
    {:ok, items} = Ash.read(Item, domain: ItemDomain)
    Enum.map(items, & &1.label)
  end

  defp count(label), do: Enum.count(labels(), &(&1 == label))

  defp keypair, do: :crypto.generate_key(:mldsa87, [])

  defp lease_command(label) do
    Command.new(@capability,
      command_id: unique("lease-cmd"),
      agent_id: "court-agent",
      principal_id: "lease-principal",
      task_id: unique("task"),
      semantic_subject: @court_subject,
      input: %{label: label}
    )
  end

  defp lease_command_with_authority(label) do
    base = lease_command(label)

    {:ok, authority} =
      InMemory.issue(Identity.principal("lease-principal"), @capability, token_id: unique("tok"))

    %{base | authority: authority}
  end

  # --- kill switch -------------------------------------------------------------

  describe "kill switch" do
    test "RED WITNESS: tripped class refuses with typed error, no receipt, no Item row; reset admits",
         %{store_opts: store_opts} do
      class = unique("court-ks")
      label = unique("ks-item")
      cmd = command(label)

      # RED WITNESS control: same command, class not tripped, is admitted.
      control_label = unique("ks-control")
      control = command(control_label)

      assert {:ok, receipt} =
               CommandBus.run(control, message(control_label), Item,
                 store_opts: store_opts,
                 kill_switch_class: class
               )

      assert receipt.status == :completed
      assert count(control_label) == 1

      assert :ok = KillSwitch.trip(class, :court_incident)

      assert {:error, %{code: :kill_switch_tripped, detail: :court_incident}} =
               CommandBus.run(cmd, message(label), Item,
                 store_opts: store_opts,
                 kill_switch_class: class
               )

      assert :error = ReceiptStore.Memory.fetch(cmd.command_id, store_opts)
      assert count(label) == 0

      operator = Identity.principal(unique("operator"))
      reset_authority = Authority.new(operator, KillSwitch.reset_capability_id(class))
      assert :ok = KillSwitch.reset(class, reset_authority, operator)

      assert {:ok, _receipt} =
               CommandBus.run(cmd, message(label), Item,
                 store_opts: store_opts,
                 kill_switch_class: class
               )

      assert count(label) == 1
    end
  end

  # --- authority / lease --------------------------------------------------------

  describe "authority and lease" do
    test "missing authority on a :change command is refused authority_required",
         %{store_opts: store_opts} do
      label = unique("no-auth")
      cmd = %{command(label) | authority: nil}

      assert {:error, %{code: :authority_required}} =
               CommandBus.run(cmd, message(label), Item, store_opts: store_opts)

      assert :error = ReceiptStore.Memory.fetch(cmd.command_id, store_opts)
      assert count(label) == 0
    end

    test "valid signed lease admits; expired lease, missing key, and tampered scope are refused",
         %{store_opts: store_opts} do
      {pub, priv} = keypair()

      # RED WITNESS control: valid lease admits and mutates state.
      ok_label = unique("lease-ok")
      ok_cmd = lease_command_with_authority(ok_label)
      {:ok, valid} = ok_cmd |> Lease.for_command() |> Lease.sign(priv)

      assert {:ok, receipt} =
               CommandBus.run(ok_cmd, message(ok_label), Item,
                 store_opts: store_opts,
                 lease: valid,
                 lease_public_key: pub
               )

      assert receipt.status == :completed
      assert count(ok_label) == 1

      # Expired (cross-VM wall window in the past): mask 0x4.
      exp_label = unique("lease-expired")
      exp_cmd = lease_command_with_authority(exp_label)

      expired =
        exp_cmd
        |> Lease.for_command(issued_monotonic_ms: nil)
        |> struct(not_before: ~U[2020-01-01 00:00:00Z], expires_at: ~U[2020-01-02 00:00:00Z])

      {:ok, expired} = Lease.sign(expired, priv)

      assert {:error, %{code: :refused_lease, mask: 0x4, codes: [:lease_expired]}} =
               CommandBus.run(exp_cmd, message(exp_label), Item,
                 store_opts: store_opts,
                 lease: expired,
                 lease_public_key: pub
               )

      assert :error = ReceiptStore.Memory.fetch(exp_cmd.command_id, store_opts)
      assert count(exp_label) == 0

      # Missing verification key fails closed: mask 0x8.
      key_label = unique("lease-nokey")
      key_cmd = lease_command_with_authority(key_label)
      {:ok, signed} = key_cmd |> Lease.for_command() |> Lease.sign(priv)

      assert {:error, %{code: :refused_lease, mask: 0x8}} =
               CommandBus.run(key_cmd, message(key_label), Item,
                 store_opts: store_opts,
                 lease: signed
               )

      assert :error = ReceiptStore.Memory.fetch(key_cmd.command_id, store_opts)
      assert count(key_label) == 0

      # A lease minted for a different task scope is refused: mask 0x1.
      scope_label = unique("lease-scope")
      scope_cmd = lease_command_with_authority(scope_label)
      other = lease_command_with_authority(scope_label)
      {:ok, foreign} = other |> Lease.for_command() |> Lease.sign(priv)

      assert {:error, %{code: :refused_lease, mask: 0x1}} =
               CommandBus.run(scope_cmd, message(scope_label), Item,
                 store_opts: store_opts,
                 lease: foreign,
                 lease_public_key: pub
               )

      assert count(scope_label) == 0
    end

    test "a non-lease value in :lease is refused invalid_command_input",
         %{store_opts: store_opts} do
      label = unique("bad-lease")
      cmd = command(label)

      assert {:error, %{code: :invalid_command_input}} =
               CommandBus.run(cmd, message(label), Item,
                 store_opts: store_opts,
                 lease: :not_a_lease
               )

      assert :error = ReceiptStore.Memory.fetch(cmd.command_id, store_opts)
      assert count(label) == 0
    end
  end

  # --- replay ------------------------------------------------------------------

  describe "replay" do
    test "same command re-submitted is answered from the stored receipt; no second effect",
         %{store_opts: store_opts} do
      label = unique("replay")
      cmd = command(label)

      assert {:ok, first} = CommandBus.run(cmd, message(label), Item, store_opts: store_opts)
      refute first.replayed?
      assert count(label) == 1

      assert {:ok, again} = CommandBus.run(cmd, message(label), Item, store_opts: store_opts)
      assert again.replayed?
      assert again.receipt_id == first.receipt_id
      assert count(label) == 1

      assert {:ok, stored} = ReceiptStore.Memory.fetch(cmd.command_id, store_opts)
      assert stored.receipt_id == first.receipt_id
    end

    test "RED WITNESS: admit_gates refuses a command whose receipt is already stored",
         %{store_opts: store_opts} do
      label = unique("replay-gate")
      cmd = command(label)

      # control: before the command ran, the replay fence admits it
      assert :ok =
               CommandBus.admit_gates(cmd,
                 refuse_replay: true,
                 store: ReceiptStore.Memory,
                 store_opts: store_opts
               )

      assert {:ok, _receipt} = CommandBus.run(cmd, message(label), Item, store_opts: store_opts)

      # witness: the stored receipt makes a second admission a typed refusal
      assert {:error, %{code: :command_replayed}} =
               CommandBus.admit_gates(cmd,
                 refuse_replay: true,
                 store: ReceiptStore.Memory,
                 store_opts: store_opts
               )

      # the fence is opt-in: without it the gates alone still pass
      assert :ok = CommandBus.admit_gates(cmd, [])
      assert count(label) == 1
    end

    test "fresh command_id for the same effect does not cross DO twice",
         %{store_opts: store_opts} do
      label = unique("effect-dedup")
      principal = Identity.principal(unique("subject"))
      {:ok, authority} = InMemory.issue(principal, @capability, token_id: unique("tok"))

      build = fn id ->
        Command.new(@capability,
          command_id: id,
          agent_id: "court-agent",
          principal_id: principal,
          authority: authority,
          input: %{label: label}
        )
      end

      assert {:ok, first} =
               CommandBus.run(build.(unique("a")), message(label), Item, store_opts: store_opts)

      assert count(label) == 1

      result = CommandBus.run(build.(unique("b")), message(label), Item, store_opts: store_opts)

      case result do
        {:ok, second} -> assert second.replayed? or second.receipt_id == first.receipt_id
        {:error, %{code: code}} -> assert is_atom(code)
      end

      assert count(label) == 1
    end
  end

  # --- :pplan execution path ----------------------------------------------------

  describe "AshA2A.Execution.PPlan admission" do
    test "pplan backend is present (no silent skip)" do
      assert PPlan.available?()
    end

    test "RED WITNESS: tripped kill switch is refused with a typed tuple before the engine; control reaches engine",
         %{} do
      assert PPlan.available?()
      class = unique("court-pplan-ks")
      task_id = unique("pplan-task")
      config = [pplan: [kill_switch_class: class]]

      # RED WITNESS control: untripped, admission passes and the call falls
      # through to the provider, which fails engine-side (no :store/:model).
      assert :ok = PPlan.admit(task_id, data_message(%{}), kill_switch_class: class)

      assert {:error, %{reason: engine_reason}} = PPlan.run(task_id, data_message(%{}), config)
      refute match?({:admission_refused, _, _}, engine_reason)

      assert :ok = KillSwitch.trip(class, :court_pplan_incident)

      assert {:error, {:admission_refused, :kill_switch_tripped, :court_pplan_incident}} =
               PPlan.admit(task_id, data_message(%{}), kill_switch_class: class)

      assert {:error, %{reason: {:admission_refused, :kill_switch_tripped, :court_pplan_incident}}} =
               PPlan.run(task_id, data_message(%{}), config)
    end

    test "expired lease is refused with a typed tuple; valid lease is admitted" do
      assert PPlan.available?()
      {pub, priv} = keypair()
      task_id = unique("pplan-lease-task")

      base_opts = [
        capability_id: @capability,
        agent_id: "court-agent",
        principal_id: "lease-principal",
        semantic_subject: @court_subject,
        lease_public_key: pub
      ]

      cmd =
        Command.new(@capability,
          agent_id: "court-agent",
          principal_id: "lease-principal",
          task_id: task_id,
          semantic_subject: @court_subject
        )

      {:ok, valid} = cmd |> Lease.for_command() |> Lease.sign(priv)

      assert :ok = PPlan.admit(task_id, data_message(%{}), [lease: valid] ++ base_opts)

      expired =
        cmd
        |> Lease.for_command(issued_monotonic_ms: nil)
        |> struct(not_before: ~U[2020-01-01 00:00:00Z], expires_at: ~U[2020-01-02 00:00:00Z])

      {:ok, expired} = Lease.sign(expired, priv)

      assert {:error, {:admission_refused, :refused_lease, %{mask: 0x4}}} =
               PPlan.admit(task_id, data_message(%{}), [lease: expired] ++ base_opts)

      assert {:error, %{reason: {:admission_refused, :refused_lease, %{mask: 0x4}}}} =
               PPlan.run(task_id, data_message(%{}), pplan: [lease: expired] ++ base_opts)
    end

    test "a lease with no command identity or a non-lease value is refused invalid_command_input" do
      task_id = unique("pplan-badlease")

      assert {:error, {:admission_refused, :invalid_command_input, :lease}} =
               PPlan.admit(task_id, data_message(%{}), lease: :nope)

      {_pub, priv} = keypair()
      cmd = Command.new(@capability, agent_id: "a", principal_id: "p", task_id: task_id)
      {:ok, signed} = cmd |> Lease.for_command() |> Lease.sign(priv)

      assert {:error, {:admission_refused, :invalid_command_input, :command_identity_missing}} =
               PPlan.admit(task_id, data_message(%{}), lease: signed)
    end
  end

  # --- ifGenerationMatch: optimistic concurrency through the real agent ------------

  describe "concurrent blocking continues with the same ifGenerationMatch" do
    alias AshA2A.Protocol.Plug, as: ProtocolPlug

    defp rpc(plug, body) do
      conn =
        Plug.Test.conn(:post, "/", Jason.encode!(body))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("a2a-version", "1.1")
        |> ProtocolPlug.call(plug)

      Jason.decode!(conn.resp_body)
    end

    defp send_text(text, task \\ nil, configuration \\ %{}) do
      {:ok, encoded} = AshA2A.Protocol.JSON.encode(AshA2A.Protocol.Message.new_user(text))

      encoded =
        if task,
          do: encoded |> Map.put("taskId", task["id"]) |> Map.put("contextId", task["contextId"]),
          else: encoded

      %{
        "jsonrpc" => "2.0",
        "id" => unique("rpc"),
        "method" => "message/send",
        "params" => %{"message" => encoded, "configuration" => configuration}
      }
    end

    defp get_task(plug, task_id) do
      request = %{
        "jsonrpc" => "2.0",
        "id" => unique("get"),
        "method" => "tasks/get",
        "params" => %{"id" => task_id}
      }

      assert %{"result" => task} = rpc(plug, request)
      task
    end

    defp generation(task) do
      case task["generation"] do
        n when is_integer(n) -> n
        s when is_binary(s) -> String.to_integer(s)
      end
    end

    test "exactly one wins; the other is task_generation_mismatch (-32010) and appends nothing" do
      agent = start_supervised!({AshA2A.Test.EventJournalFixture.Agent, name: nil})

      plug =
        ProtocolPlug.init(
          agent: agent,
          base_url: "http://x/a2a",
          authorize_task: :allow_all,
          allow_anonymous: true
        )

      assert %{"result" => created} = rpc(plug, send_text("hello"))
      task = created["task"] || created
      assert task["id"]

      start = get_task(plug, task["id"])
      guard = generation(start)

      request = send_text("more", task, %{"ifGenerationMatch" => guard})

      responses =
        1..2
        |> Enum.map(fn _ -> Elixir.Task.async(fn -> rpc(plug, request) end) end)
        |> Enum.map(&Elixir.Task.await(&1, 10_000))

      winners = Enum.filter(responses, &Map.has_key?(&1, "result"))

      losers =
        Enum.filter(responses, fn
          %{"error" => %{"code" => -32_010}} -> true
          _ -> false
        end)

      assert length(winners) == 1, inspect(responses)
      assert length(losers) == 1, inspect(responses)
      assert [%{"error" => %{"message" => "Task generation mismatch"}}] = losers

      final = get_task(plug, task["id"])
      assert generation(final) > guard

      follow_ups =
        for %{"parts" => parts} <- final["history"] || [],
            %{"text" => "more"} <- parts,
            do: :sent

      assert follow_ups == [:sent]
    end
  end
end
