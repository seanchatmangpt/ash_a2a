# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.HddlCliPlannerCourtTest do
  @moduledoc """
  Court C10: `AshA2A.Planning.HddlSolver` against the real compiled
  `native/hddl_cli/target/release/hddl_cli` binary. No doubles; a missing
  binary FAILS the court (never skips).
  """

  use ExUnit.Case, async: false

  alias AshA2A.Planning.HddlSolver

  @cli_path Path.expand("../../native/hddl_cli/target/release/hddl_cli", __DIR__)

  @domain """
  (define (domain freedom-gym-meeting)
    (:types phase)
    (:predicates
      (current-phase ?p - phase))
    (:task run-meeting :parameters (?start - phase))
    (:action advance
      :parameters (?from - phase ?to - phase)
      :precondition (current-phase ?from)
      :effect (and (not (current-phase ?from)) (current-phase ?to)))
    (:method m-run-meeting
      :parameters (?start - phase)
      :task (run-meeting ?start)
      :ordered-subtasks (and
        (t1 (advance open trust-god))
        (t2 (advance trust-god clean-house))
        (t3 (advance clean-house help-others))
        (t4 (advance help-others fellowship))
        (t5 (advance fellowship close)))))
  """

  @problem """
  (define (problem freedom-gym-meeting-p1)
    (:domain freedom-gym-meeting)
    (:objects open trust-god clean-house help-others fellowship close - phase)
    (:htn
      :parameters ()
      :ordered-subtasks (and (m1 (run-meeting open))))
    (:init (current-phase open))
    (:goal (and (current-phase close))))
  """

  @unsolvable_domain """
  (define (domain unsolvable-qualification)
    (:types phase)
    (:predicates
      (current-phase ?p - phase)
      (has-permission))
    (:task run-sequence :parameters (?start - phase))
    (:action advance
      :parameters (?from - phase ?to - phase)
      :precondition (and (current-phase ?from) (has-permission))
      :effect (and (not (current-phase ?from)) (current-phase ?to)))
    (:method m-run-sequence
      :parameters (?start - phase)
      :task (run-sequence ?start)
      :ordered-subtasks (and
        (t1 (advance locked unlocked)))))
  """

  @unsolvable_problem """
  (define (problem unsolvable-qualification-p1)
    (:domain unsolvable-qualification)
    (:objects locked unlocked - phase)
    (:htn
      :parameters ()
      :ordered-subtasks (and (m1 (run-sequence locked))))
    (:init (current-phase locked))
    (:goal (and (current-phase unlocked))))
  """

  @malformed_domain """
  (define (domain malformed-syntax
    (:types phase)
    (:predicates (current-phase ?p - phase))
    (:task run-sequence :parameters (?start - phase))
    (:action advance
      :parameters (?from - phase ?to - phase
      :precondition (current-phase ?from)
      :effect (and (not (current-phase ?from)) (current-phase ?to)))
  """

  @malformed_problem """
  (define (problem malformed-syntax-p1)
    (:domain malformed-syntax)
    (:objects a b - phase
    (:init (current-phase a))
    (:goal (and (current-phase b))))
  """

  setup_all do
    unless File.exists?(@cli_path) do
      flunk("""
      hddl_cli binary not built at #{@cli_path}.
      Run: cd #{Path.expand("../../native/hddl_cli", __DIR__)} && cargo build --release --locked
      """)
    end

    :ok
  end

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "c10_hddl_court_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp hddl_inputs(dir), do: dir |> File.ls!() |> Enum.filter(&String.contains?(&1, "hddl"))

  test "solves a real HDDL domain/problem via the real binary and returns a plan", %{dir: dir} do
    assert {:ok, decoded} = HddlSolver.solve(@domain, @problem, cli_path: @cli_path, tmp_dir: dir)
    assert decoded["solved"] == true
    refute Map.has_key?(decoded, "error")
    assert is_list(decoded["policy"]) and decoded["policy"] != []
    assert hddl_inputs(dir) == []
  end

  test "RED WITNESS: unsolvable pair is a typed error, never {:ok, _}", %{dir: dir} do
    result =
      HddlSolver.solve(@unsolvable_domain, @unsolvable_problem,
        cli_path: @cli_path,
        tmp_dir: dir
      )

    # The pinned ferroplan build reports an unsolvable pair as an `{"error": ...}`
    # JSON object (hddl_cli exit 1), which HddlSolver classifies as
    # :hddl_solve_error (same code the B4 bench pins for this fixture family).
    assert {:error, %{"error" => message, code: :hddl_solve_error}} = result
    assert is_binary(message) and message != ""
    assert hddl_inputs(dir) == []
  end

  test "RED WITNESS: malformed domain returns a typed error and cleans up", %{dir: dir} do
    result =
      HddlSolver.solve(@malformed_domain, @malformed_problem, cli_path: @cli_path, tmp_dir: dir)

    # hddl_cli maps every parse failure to `{"error": ...}` on stdout with exit 1
    # (native/hddl_cli/src/main.rs), so the code is exactly :hddl_solve_error.
    assert {:error, %{"error" => message, code: :hddl_solve_error}} = result
    assert is_binary(message) and message != ""
    assert hddl_inputs(dir) == []
  end

  test "RED WITNESS: nonexistent cli_path is a :hddl_cli_not_built refusal", %{dir: dir} do
    missing = Path.join(dir, "no_such_hddl_cli")

    assert {:error, %{code: :hddl_cli_not_built, message: message}} =
             HddlSolver.solve(@domain, @problem, cli_path: missing, tmp_dir: dir)

    assert message =~ "cargo build"
    assert File.ls!(dir) == []
  end

  test "canary mechanism is non-vacuous: a real shell does create the canary", %{dir: dir} do
    canary = Path.join(dir, "witness_canary")
    {_, 0} = System.cmd("sh", ["-c", "echo x; touch #{canary}"])
    assert File.exists?(canary)
  end

  test "shell metacharacters in tmp_dir, cli_path and HDDL text never execute", %{dir: dir} do
    canary = Path.join(System.tmp_dir!(), "c10_canary_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(canary) end)
    refute File.exists?(canary)

    evil_dir = Path.join(dir, "a;touch #{canary};$(touch #{canary}) `touch #{canary}` &|>")
    File.mkdir_p!(evil_dir)

    evil_domain = @domain <> "\n; $(touch #{canary}) `touch #{canary}`; touch #{canary}\n"

    # real binary, metacharacter directory + metacharacter text
    result = HddlSolver.solve(evil_domain, @problem, cli_path: @cli_path, tmp_dir: evil_dir)
    assert match?({:ok, _}, result) or match?({:error, %{code: _}}, result)
    assert hddl_inputs(evil_dir) == []

    # metacharacter cli_path (nonexistent)
    evil_cli = Path.join(dir, "cli;touch #{canary}")

    assert {:error, %{code: :hddl_cli_not_built}} =
             HddlSolver.solve(@domain, @problem, cli_path: evil_cli, tmp_dir: evil_dir)

    refute File.exists?(canary)
    assert hddl_inputs(evil_dir) == []
  end
end
