# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2AArchitectureVerifierTest do
  @moduledoc """
  Direct ExUnit coverage of `AshA2A.ArchitectureVerifier`'s ten real
  architecture checks -- the same production code `mix
  ash_a2a.verify_architecture` (`lib/mix/tasks/ash_a2a.verify_architecture.ex`)
  runs from a shell, called here directly so each check's real return value
  is asserted on individually rather than only trusting its own self-reported
  `:pass`/`:fail` summary. No Mock/mox/patch/monkeypatch anywhere in this
  file: every assertion below is against the real, unmodified
  `AshA2A.Info`/`AshA2A.Command`/`AshA2A.CommandBus`/`AshA2A.Authority`/
  `AshA2A.Dispatcher`/`AshA2A.BrceAnchor` API and the real compiled
  `AshA2A.ArchitectureVerifier.Fixture.{Resource, SemanticResource}`
  (`lib/ash_a2a/architecture_verifier.ex`).

  Checks 5-7 (added by Squad J / agent 47) real-substituted the two checks
  that unit's own task brief originally named (`semantic_requests` DSL
  opt-in compiling, and unopted-in dispatch real-falling-through past a
  `:semantic_request` gate) because those named real production symbols
  that did not yet exist on that unit's worktree branch (introduced by
  commit `95ce672`, which landed on the shared `v26.9.14/release-closure`
  branch after that worktree was branched from it). Checks 8-9 below are
  those originally-briefed checks, added once this branch's merge brought
  both commits together -- see `AshA2A.ArchitectureVerifier`'s moduledoc
  for the full account.

  Check 7b (`check_sole_do_fence_refuses_unanchored_dispatch/0`) is a later,
  narrow, additive extension: this module's own check list previously had
  no direct exercise of the RFC-SA2A-002 Gate 7 sole-DO fence
  (`AshA2A.BrceAnchor`) -- that property was proven only inside the
  `CHI-BRCE` Chicago court (`test/ash_a2a/chicago/brce_gate7_test.exs`), a
  separate, slower verification surface. This check gives the faster
  `mix ash_a2a.verify_architecture` surface the same property directly.

  `checks/0` additively appends a seven-court Chicago rollup after these
  ten (`AshA2A.ArchitectureVerifier.ChicagoRollup.checks/0`, ARD §23's
  single-entry-point gap); this file still exercises the original ten
  individually below. The rollup itself is tested in isolation, in its own
  dedicated file, `test/ash_a2a_architecture_verifier_chicago_rollup_test.exs`.
  """

  use ExUnit.Case, async: true

  alias AshA2A.ArchitectureVerifier
  alias AshA2A.ArchitectureVerifier.Fixture.{Resource, SemanticResource}
  alias AshA2A.{Authority, BrceAnchor, Command, CommandBus, Dispatcher, Identity, Info, Receipt}

  # Runs the seven real Chicago courts (OfflineReplayTest alone carries
  # timeout: 1_200_000 under host load): ExUnit's default 60s timeout is a load
  # artifact, not a verdict.
  @tag timeout: 1_200_000
  test "checks/0 reports all ten original architecture invariants as passing, plus the Chicago rollup" do
    results = ArchitectureVerifier.checks()

    # The original ten checks this file's other tests below exercise
    # individually, by position -- untouched by the additive Chicago
    # rollup appended after them.
    original_ten = Enum.take(results, 10)
    assert length(original_ten) == 10
    assert Enum.all?(original_ten, &(&1.status == :pass)), inspect(original_ten)
    assert Enum.all?(original_ten, &(&1.detail != ""))

    # `checks/0` additively rolls up seven real Chicago court checks
    # (`AshA2A.ArchitectureVerifier.ChicagoRollup.checks/0`, ARD §23's
    # single-entry-point gap) after the original ten -- see that module
    # and `test/ash_a2a_architecture_verifier_chicago_rollup_test.exs` for
    # their own dedicated coverage; asserted here only so this file's own
    # "how many checks does the one CI-gate entry point report" claim
    # stays true rather than silently going stale.
    assert length(results) == 17
  end

  test "check 1: AshA2A.Info.capability_index/1 returns a real, non-nil list for the fixture resource" do
    result = ArchitectureVerifier.check_capability_index_derivable()
    assert result.status == :pass

    # Re-derive the same real call directly and assert on its actual state,
    # not just the wrapped summary above.
    index = Info.capability_index(Resource)
    assert is_list(index)
    refute index == []
    assert Enum.any?(index, &(&1.action == :create))
    assert Enum.any?(index, &(&1.action == :probe))
  end

  test "check 2: a real :unknown-consequence skill is refused by CommandBus.admit before dispatch" do
    result = ArchitectureVerifier.check_unknown_consequence_refused()
    assert result.status == :pass

    {:ok, probe_skill} =
      Resource
      |> Info.capability_index()
      |> Enum.find(&(&1.action == :probe))
      |> then(&{:ok, &1})

    assert probe_skill.consequence == :unknown

    command =
      Command.new(probe_skill.id,
        command_id: "test-unknown-#{System.unique_integer([:positive])}",
        agent_id: "test-agent",
        principal_id: "test-principal",
        input: %{}
      )

    message = AshA2A.Protocol.Message.new_user([AshA2A.Protocol.Part.Data.new(%{})])

    assert {:error, %{code: :consequence_unclassified}} =
             CommandBus.run(command, message, Resource)
  end

  test "check 3: a real :change-consequence skill with no Authority is refused with :authority_required" do
    result = ArchitectureVerifier.check_change_requires_authority()
    assert result.status == :pass

    {:ok, create_skill} =
      Resource
      |> Info.capability_index()
      |> Enum.find(&(&1.action == :create))
      |> then(&{:ok, &1})

    assert create_skill.consequence == :change

    command =
      Command.new(create_skill.id,
        command_id: "test-change-#{System.unique_integer([:positive])}",
        agent_id: "test-agent",
        principal_id: "test-principal",
        input: %{}
      )

    message = AshA2A.Protocol.Message.new_user([AshA2A.Protocol.Part.Data.new(%{})])

    assert {:error, %{code: :authority_required}} = CommandBus.run(command, message, Resource)
  end

  test "check 4: Command.fingerprint/1 is stable for identical content and diverges for changed input" do
    result = ArchitectureVerifier.check_fingerprint_invariants()
    assert result.status == :pass

    shared_opts = [
      command_id: "same-command-id",
      agent_id: "test-agent",
      principal_id: "test-principal"
    ]

    same_a = Command.new("test.capability", Keyword.put(shared_opts, :input, %{n: 1}))
    same_b = Command.new("test.capability", Keyword.put(shared_opts, :input, %{n: 1}))
    different = Command.new("test.capability", Keyword.put(shared_opts, :input, %{n: 2}))

    assert same_a.command_id == same_b.command_id
    assert same_a.command_id == different.command_id

    assert same_a.fingerprint == same_b.fingerprint
    assert same_a.fingerprint == Command.fingerprint(same_a)

    refute same_a.fingerprint == different.fingerprint
  end

  test "check 5: Command.fingerprint/1 is real-stable across a real, explicit submitted_at gap" do
    result = ArchitectureVerifier.check_fingerprint_excludes_transport_timestamp()
    assert result.status == :pass

    shared_opts = [
      command_id: "test-timestamp-gap",
      agent_id: "test-agent",
      principal_id: "test-principal",
      input: %{n: 1}
    ]

    early = DateTime.add(DateTime.utc_now(), -7200, :second)
    late = DateTime.add(DateTime.utc_now(), 7200, :second)

    retry_1 = Command.new("test.capability", Keyword.put(shared_opts, :submitted_at, early))
    retry_2 = Command.new("test.capability", Keyword.put(shared_opts, :submitted_at, late))

    assert retry_1.command_id == retry_2.command_id
    refute DateTime.compare(retry_1.submitted_at, retry_2.submitted_at) == :eq
    assert retry_1.fingerprint == retry_2.fingerprint
  end

  test "check 6: a real :change-consequence skill with matching Authority real-succeeds via CommandBus" do
    result = ArchitectureVerifier.check_change_consequence_succeeds_with_matching_authority()
    assert result.status == :pass

    {:ok, create_skill} =
      Resource
      |> Info.capability_index()
      |> Enum.find(&(&1.action == :create))
      |> then(&{:ok, &1})

    assert create_skill.consequence == :change

    principal = Identity.principal("test-principal")
    authority = Authority.new(principal, create_skill.id, source: :test)

    command =
      Command.new(create_skill.id,
        command_id: "test-authorized-#{System.unique_integer([:positive])}",
        agent_id: "test-agent",
        principal_id: "test-principal",
        authority: authority,
        input: %{}
      )

    message = AshA2A.Protocol.Message.new_user([AshA2A.Protocol.Part.Data.new(%{})])

    assert {:ok, %Receipt{status: :completed} = receipt} =
             CommandBus.run(command, message, Resource)

    assert receipt.command_id == command.command_id
    assert receipt.fingerprint == command.fingerprint
    assert receipt.replayed? == false
  end

  test "check 7: CommandBus.run/4 real-refuses a reused command_id carrying different content" do
    result = ArchitectureVerifier.check_command_bus_conflict_refused_on_reused_command_id()
    assert result.status == :pass

    {:ok, create_skill} =
      Resource
      |> Info.capability_index()
      |> Enum.find(&(&1.action == :create))
      |> then(&{:ok, &1})

    principal = Identity.principal("test-principal")
    authority = Authority.new(principal, create_skill.id, source: :test)
    shared_command_id = "test-conflict-#{System.unique_integer([:positive])}"
    message = AshA2A.Protocol.Message.new_user([AshA2A.Protocol.Part.Data.new(%{})])

    first =
      Command.new(create_skill.id,
        command_id: shared_command_id,
        agent_id: "test-agent",
        principal_id: "test-principal",
        authority: authority,
        input: %{attempt: 1}
      )

    second =
      Command.new(create_skill.id,
        command_id: shared_command_id,
        agent_id: "test-agent",
        principal_id: "test-principal",
        authority: authority,
        input: %{attempt: 2}
      )

    refute first.fingerprint == second.fingerprint

    assert {:ok, %Receipt{status: :completed}} = CommandBus.run(first, message, Resource)
    assert {:error, %{code: :command_conflict}} = CommandBus.run(second, message, Resource)
  end

  test "check 7b: the sole-DO fence real-refuses a direct dispatch with no BrceAnchor" do
    result = ArchitectureVerifier.check_sole_do_fence_refuses_unanchored_dispatch()
    assert result.status == :pass

    {:ok, create_skill} =
      Resource
      |> Info.capability_index()
      |> Enum.find(&(&1.action == :create))
      |> then(&{:ok, &1})

    assert create_skill.consequence == :change

    :ok = BrceAnchor.clear()
    message = AshA2A.Protocol.Message.new_user([AshA2A.Protocol.Part.Data.new(%{})])

    assert {:error, {:brce_gate, %{code: :brce_prepared_receipt_required}}} =
             Dispatcher.dispatch(create_skill.name, message, Resource)
  end

  test "check 8: the semantic_requests DSL gate real-compiles as real capability truth" do
    result = ArchitectureVerifier.check_semantic_requests_gate_compiles()
    assert result.status == :pass

    assert Info.semantic_requests_enabled?(SemanticResource)
    refute Info.semantic_requests_enabled?(Resource)
  end

  test "check 9: an unopted-in resource's :semantic_request-flagged dispatch real-falls-through" do
    result = ArchitectureVerifier.check_unopted_semantic_request_falls_through()
    assert result.status == :pass

    message =
      %{
        AshA2A.Protocol.Message.new_user([AshA2A.Protocol.Part.Data.new(%{})])
        | metadata: %{semantic_request: true, skill: "probe"}
      }

    assert {:error, %{code: :consequence_unclassified}} =
             AshA2A.Agent.__dispatch__(Resource, message, %{})
  end
end
